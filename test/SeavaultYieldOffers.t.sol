// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ContractOffererInterface} from "seaport-types/src/interfaces/ContractOffererInterface.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {ReceivedItem, SpentItem} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultYieldOfferModule} from "../src/SeavaultYieldOfferModule.sol";
import {IAavePool} from "../src/interfaces/IAavePool.sol";
import {ISeavaultYieldOffers} from "../src/interfaces/ISeavaultYieldOffers.sol";
import {IV3SwapRouter} from "../src/interfaces/IV3SwapRouter.sol";
import {YieldOfferModuleDeployment} from "../src/libraries/YieldOfferModuleDeployment.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";
import {VaultTest} from "./helpers/VaultTest.sol";
import {MockERC20, MockERC721} from "./mocks/TokenMocks.sol";

contract MockYieldSwapRouter is IV3SwapRouter {
    using SafeERC20 for IERC20;

    uint256 public input;

    error SwapLimitExceeded(uint256 cap, uint256 input);

    function setInput(uint256 amount) external {
        input = amount;
    }

    function exactOutputSingle(ExactOutputSingleParams calldata params)
        external
        payable
        returns (uint256)
    {
        uint256 amountIn = input;
        if (amountIn > params.amountInMaximum) {
            revert SwapLimitExceeded(params.amountInMaximum, amountIn);
        }
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(params.tokenOut).safeTransfer(params.recipient, params.amountOut);
        return amountIn;
    }
}

contract MockAToken is MockERC20 {
    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @dev Pays out one unit of the asset for every aToken it burns, like Aave. The asset is a
///      `MockERC20`, so the pool mints what it pays. It reports the requested amount even when a
///      shortfall makes it pay less.
contract MockAavePool is IAavePool {
    MockAToken public immutable aToken = new MockAToken();
    uint256 public shortfall;

    function setShortfall(uint256 amount) external {
        shortfall = amount;
    }

    function getReserveAToken(address) external view returns (address) {
        return address(aToken);
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        aToken.burn(msg.sender, amount - shortfall);
        MockERC20(asset).mint(to, amount - shortfall);
        return amount;
    }
}

/// @dev Reads the chain id in a call of its own, after a test has changed it.
contract AaveMarketLookup {
    function aavePool(address usdc) external view returns (IAavePool) {
        return YieldOfferModuleDeployment.aavePool(usdc);
    }
}

contract SeavaultYieldOffersTest is VaultTest {
    address private constant WETH = 0x4200000000000000000000000000000000000006;
    address private constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    MockYieldSwapRouter private constant ROUTER =
        MockYieldSwapRouter(0x2626664c2603336E57B271c5C0b26F421741e481);
    uint256 private constant PRICE = 0.01 ether;
    uint256 private constant RESERVE = 0.1 ether;
    uint256 private constant SWAP_INPUT = 0.008 ether;
    uint128 private constant RATE = 0.85 ether;
    uint256 private constant USDC_CEILING = 500e6;
    uint256 private constant USDC_PRICE = 400e6;
    uint256 private constant USDC_RESERVE = 1000e6;

    Seavault private unsupportedVault;
    ISeavaultYieldOffers private yieldOffers;
    MockAavePool private aavePool;
    IERC20 private aUsdc;

    function setUp() public override {
        vm.chainId(8453);
        super.setUp();
        unsupportedVault = vault;

        vm.etch(WETH, address(weth).code);
        vm.etch(WSTETH, address(new MockERC20()).code);
        vm.etch(address(ROUTER), address(new MockYieldSwapRouter()).code);
        ROUTER.setInput(SWAP_INPUT);
        MockERC20(WETH).mint(address(ROUTER), 1 ether);

        vm.etch(usdc, address(new MockERC20()).code);
        aavePool = new MockAavePool();
        aUsdc = IERC20(address(aavePool.aToken()));

        SeavaultYieldOfferModule module = new SeavaultYieldOfferModule(
            address(seaport), WETH, WSTETH, IV3SwapRouter(address(ROUTER)), usdc, aavePool
        );
        implementation = new Seavault(address(seaport), conduit, address(subscriptions), WETH, usdc);
        vault = newVault(owner, keeper, keccak256("yield vault"), address(module));
        yieldOffers = ISeavaultYieldOffers(address(vault));
        vm.prank(owner);
        vault.setPolicyRoot(bytes32(0), collectionPolicyRoot());
        MockERC20(WSTETH).mint(address(vault), RESERVE);
        MockAToken(address(aUsdc)).mint(address(vault), USDC_RESERVE);
    }

    function test_yieldOffersDefaultOffAndOnlyOwnerCanEnable() public {
        assertTrue(yieldOffers.supportsInterface(type(ContractOffererInterface).interfaceId));
        assertEq(yieldOffers.yieldReserveToken(), WSTETH);
        assertEq(yieldOffers.maxWstethPerWeth(), 0);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);

        vm.expectRevert(ISeavaultYieldOffers.YieldOfferFundingDisabled.selector);
        _preview(bid, TOKEN_ID, context);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        yieldOffers.setYieldOfferFunding(RATE);

        _setRate(RATE);
        assertEq(yieldOffers.maxWstethPerWeth(), RATE);
        assertEq(yieldOffers.yieldFundingRevision(), 1);
        _setRate(RATE);
        assertEq(yieldOffers.yieldFundingRevision(), 1);
    }

    function test_vaultWithoutModuleDoesNotExposeYieldOffers() public {
        assertEq(unsupportedVault.hookModule(), address(0));
        vm.prank(owner);
        vm.expectRevert(bytes(""));
        ISeavaultYieldOffers(address(unsupportedVault)).setYieldOfferFunding(RATE);
    }

    function test_yieldOfferCallbacksOnlyAcceptPinnedSeaport() public {
        SpentItem[] memory spent = new SpentItem[](0);
        vm.expectRevert(ISeavaultYieldOffers.NotSeaport.selector);
        yieldOffers.generateOrder(stranger, spent, spent, "");
        vm.expectRevert(ISeavaultYieldOffers.NotSeaport.selector);
        yieldOffers.ratifyOrder(spent, new ReceivedItem[](0), "", new bytes32[](0), 0);
        vm.expectRevert(ISeavaultYieldOffers.NotSeaport.selector);
        yieldOffers.previewOrder(stranger, stranger, spent, spent, "");
        vm.prank(owner);
        vm.expectRevert(ISeavaultYieldOffers.NotVault.selector);
        yieldOffers.onVaultOwnershipChanged();
    }

    function test_yieldOfferApprovesOnlySettlementAndClosesOnFill() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);

        (SpentItem[] memory preview, ReceivedItem[] memory quoted) =
            _preview(bid, TOKEN_ID, context);
        assertEq(preview[0].token, WETH);
        assertEq(preview[0].amount, PRICE);
        assertEq(quoted[0].recipient, address(vault));
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE);

        vm.expectEmit(address(vault));
        emit ISeavaultYieldOffers.YieldOfferFilled(digest, WETH, PRICE, SWAP_INPUT);
        (SpentItem[] memory offerItems, ReceivedItem[] memory consideration) =
            _generate(bid, context);
        assertEq(offerItems[0].amount, PRICE);
        assertEq(consideration[0].identifier, TOKEN_ID);
        assertEq(consideration[0].recipient, address(vault));
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE - SWAP_INPUT);
        assertEq(IERC20(WSTETH).allowance(address(vault), address(ROUTER)), 0);
        assertEq(IERC20(WETH).allowance(address(vault), address(seaport)), PRICE);

        vm.prank(address(seaport));
        vm.expectRevert(ISeavaultYieldOffers.UnsettledYieldOffer.selector);
        yieldOffers.ratifyOrder(offerItems, consideration, context, new bytes32[](0), 0);

        vm.startPrank(address(seaport));
        assertTrue(IERC20(WETH).transferFrom(address(vault), stranger, PRICE));
        assertEq(
            yieldOffers.ratifyOrder(offerItems, consideration, context, new bytes32[](0), 0),
            ContractOffererInterface.ratifyOrder.selector
        );
        vm.stopPrank();
        assertEq(IERC20(WETH).balanceOf(address(vault)), 0);
        assertEq(IERC20(WETH).balanceOf(stranger), PRICE);
        assertTrue(yieldOffers.closedYieldOffers(digest));

        vm.expectRevert(ISeavaultYieldOffers.YieldOfferClosed.selector);
        _preview(bid, TOKEN_ID, context);
    }

    function test_yieldOfferInputCapFailureRollsBackAndSameOfferCanRetry() public {
        _setRate(RATE);
        uint256 maxInput = PRICE * RATE / 1 ether;
        ROUTER.setInput(maxInput + 1);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);

        vm.expectRevert(
            abi.encodeWithSelector(
                MockYieldSwapRouter.SwapLimitExceeded.selector, maxInput, maxInput + 1
            )
        );
        _generate(bid, context);
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE);
        assertEq(IERC20(WSTETH).allowance(address(vault), address(ROUTER)), 0);
        assertEq(IERC20(WETH).allowance(address(vault), address(seaport)), 0);

        ROUTER.setInput(maxInput);
        _generate(bid, context);
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE - maxInput);
    }

    function test_yieldOfferSpendsNoMoreThanTheWstethBalance() public {
        _setRate(RATE);
        // The owner leaves one wei less than the fill swaps.
        vm.prank(owner);
        vault.withdrawERC20(WSTETH, owner, RESERVE - SWAP_INPUT + 1);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);

        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector,
                address(vault),
                SWAP_INPUT - 1,
                SWAP_INPUT
            )
        );
        _generate(bid, context);
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), SWAP_INPUT - 1);
        assertEq(IERC20(WSTETH).allowance(address(vault), address(ROUTER)), 0);
        assertEq(IERC20(WETH).allowance(address(vault), address(seaport)), 0);

        MockERC20(WSTETH).mint(address(vault), 1);
        _generate(bid, context);
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), 0);
    }

    function test_yieldOfferMatchesExactItemOrAnyIdInCollection() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);

        vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferItems.selector);
        _preview(bid, TOKEN_ID + 1, context);

        bid.collectionWide = true;
        context = _context(bid, keeperPk);
        (, ReceivedItem[] memory consideration) = _preview(bid, TOKEN_ID + 1, context);
        assertEq(consideration[0].token, address(nft));
        assertEq(consideration[0].identifier, TOKEN_ID + 1);
    }

    function test_yieldOfferRejectsExtraItemsAndUnboundedContext() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        (, SpentItem[] memory maximum) = _items(bid, TOKEN_ID);
        bytes memory context = _context(bid, keeperPk);

        vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferItems.selector);
        yieldOffers.previewOrder(address(seaport), stranger, new SpentItem[](2), maximum, context);
        vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferContext.selector);
        _preview(bid, TOKEN_ID, new bytes(5249));
    }

    function test_yieldOfferAcceptsLargestWitness() public {
        _setRate(RATE);
        PolicyFixture.Rule memory rule = nftPolicy;
        rule.tokenFloors = new Seavault.TokenFloor[](64);
        for (uint256 i; i < 64; ++i) {
            rule.tokenFloors[i] = Seavault.TokenFloor(i, CEILING);
        }
        Seavault.CollectionWitness[] memory witnesses = PolicyFixture.single(rule);
        bytes32 root = PolicyFixture.leaf(rule);
        witnesses[0].siblings = new bytes32[](10);
        for (uint256 i; i < 10; ++i) {
            bytes32 sibling = keccak256(abi.encode(i));
            witnesses[0].siblings[i] = sibling;
            root = Hashes.commutativeKeccak256(root, sibling);
        }
        bytes32 previousRoot = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(previousRoot, root);

        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = abi.encode(bid, _signBid(bid, keeperPk), witnesses);
        assertEq(context.length, 5248);
        _preview(bid, TOKEN_ID, context);
    }

    function test_yieldOfferRejectsMissingProofAndPriceOverCeiling() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context =
            abi.encode(bid, _signBid(bid, keeperPk), new Seavault.CollectionWitness[](0));
        vm.expectRevert(Seavault.InvalidCollectionWitness.selector);
        _preview(bid, TOKEN_ID, context);

        bid.amount = CEILING + 1;
        context = _context(bid, keeperPk);
        vm.expectRevert(
            abi.encodeWithSelector(Seavault.PriceAboveCeiling.selector, CEILING, CEILING + 1)
        );
        _preview(bid, TOKEN_ID, context);
    }

    function test_yieldOfferUsesQuantityWhenChecking1155Ceiling() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bid.collection = address(edition);
        bid.identifier = EDITION_ID;
        bid.itemType = ItemType.ERC1155;
        bid.quantity = 2;
        bid.amount = 2 * CEILING;
        _preview(bid, EDITION_ID, _context(bid, keeperPk));

        bid.amount += 1;
        bytes memory context = _context(bid, keeperPk);
        vm.expectRevert(
            abi.encodeWithSelector(Seavault.PriceAboveCeiling.selector, 2 * CEILING, bid.amount)
        );
        _preview(bid, EDITION_ID, context);
    }

    function test_yieldOfferRejectsWrongSignerAndExpiredTerms() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, 1);
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        _preview(bid, TOKEN_ID, context);

        context = _context(bid, keeperPk);
        vm.warp(bid.endTime);
        vm.expectRevert(Seavault.InvalidTimeRange.selector);
        _preview(bid, TOKEN_ID, context);
    }

    function test_usdcYieldOfferRedeemsExactPaymentFromAaveWithoutASwitch() public {
        _activateUsdcPolicy();
        uint256 idle = 7e6;
        MockERC20(usdc).mint(address(vault), idle);
        ISeavaultYieldOffers.YieldOffer memory bid = _usdcBid();
        bytes memory context = _usdcContext(bid);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);
        assertEq(yieldOffers.usdcYieldReserveToken(), address(aUsdc));
        // The wstETH rate gates WETH bids only.
        assertEq(yieldOffers.maxWstethPerWeth(), 0);

        (SpentItem[] memory preview,) = _preview(bid, TOKEN_ID, context);
        assertEq(preview[0].token, usdc);
        assertEq(preview[0].amount, USDC_PRICE);

        vm.expectEmit(address(vault));
        emit ISeavaultYieldOffers.YieldOfferFilled(digest, usdc, USDC_PRICE, USDC_PRICE);
        (SpentItem[] memory offerItems, ReceivedItem[] memory consideration) =
            _generate(bid, context);
        assertEq(consideration[0].recipient, address(vault));
        assertEq(aUsdc.balanceOf(address(vault)), USDC_RESERVE - USDC_PRICE);
        assertEq(IERC20(usdc).balanceOf(address(vault)), idle + USDC_PRICE);
        assertEq(IERC20(usdc).allowance(address(vault), address(seaport)), USDC_PRICE);
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE);

        vm.prank(address(seaport));
        vm.expectRevert(ISeavaultYieldOffers.UnsettledYieldOffer.selector);
        yieldOffers.ratifyOrder(offerItems, consideration, context, new bytes32[](0), 0);

        vm.startPrank(address(seaport));
        assertTrue(IERC20(usdc).transferFrom(address(vault), stranger, USDC_PRICE));
        assertEq(
            yieldOffers.ratifyOrder(offerItems, consideration, context, new bytes32[](0), 0),
            ContractOffererInterface.ratifyOrder.selector
        );
        vm.stopPrank();
        // The bid spent the Aave deposit and left the vault's own USDC alone.
        assertEq(IERC20(usdc).balanceOf(address(vault)), idle);
        assertTrue(yieldOffers.closedYieldOffers(digest));

        vm.expectRevert(ISeavaultYieldOffers.YieldOfferClosed.selector);
        _preview(bid, TOKEN_ID, context);
    }

    function test_usdcYieldOfferIsHeldToTheUsdcPolicyRow() public {
        _activateUsdcPolicy();
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _usdcBid();

        // The collection's native row, with its ceiling in wei, does not authorize a USDC bid.
        bytes memory context = abi.encode(
            bid,
            _signBid(bid, keeperPk),
            PolicyFixture.withSibling(nftPolicy, PolicyFixture.usdcLeaf(_usdcPolicy()))
        );
        vm.expectRevert(Seavault.InvalidCollectionWitness.selector);
        _preview(bid, TOKEN_ID, context);

        bid.amount = USDC_CEILING + 1;
        context = _usdcContext(bid);
        vm.expectRevert(
            abi.encodeWithSelector(
                Seavault.PriceAboveCeiling.selector, USDC_CEILING, USDC_CEILING + 1
            )
        );
        _preview(bid, TOKEN_ID, context);

        // Terms signed for one payment token do not settle in the other.
        bid = _usdcBid();
        context = _usdcContext(bid);
        (SpentItem[] memory minimum, SpentItem[] memory maximum) = _items(bid, TOKEN_ID);
        minimum[0].token = WETH;
        vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferItems.selector);
        yieldOffers.previewOrder(address(seaport), stranger, minimum, maximum, context);
    }

    function test_usdcYieldOfferSpendsNoMoreThanTheAaveDeposit() public {
        _activateUsdcPolicy();
        // The owner leaves one unit less than the bid pays.
        vm.prank(owner);
        vault.withdrawERC20(address(aUsdc), owner, USDC_RESERVE - USDC_PRICE + 1);
        ISeavaultYieldOffers.YieldOffer memory bid = _usdcBid();
        bytes memory context = _usdcContext(bid);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);

        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector,
                address(vault),
                USDC_PRICE - 1,
                USDC_PRICE
            )
        );
        _generate(bid, context);
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(aUsdc.balanceOf(address(vault)), USDC_PRICE - 1);
        assertEq(IERC20(usdc).allowance(address(vault), address(seaport)), 0);

        // A withdrawal that pays out less than the bid never settles it, whatever the pool
        // reports and whatever USDC the vault holds besides.
        MockAToken(address(aUsdc)).mint(address(vault), 1);
        MockERC20(usdc).mint(address(vault), 7e6);
        aavePool.setShortfall(1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ISeavaultYieldOffers.YieldReserveShortfall.selector, USDC_PRICE, USDC_PRICE - 1
            )
        );
        _generate(bid, context);
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(aUsdc.balanceOf(address(vault)), USDC_PRICE);

        aavePool.setShortfall(0);
        _generate(bid, context);
        assertEq(aUsdc.balanceOf(address(vault)), 0);
        assertEq(IERC20(usdc).balanceOf(address(vault)), 7e6 + USDC_PRICE);
    }

    function test_usdcYieldOffersFollowRateAndOwnershipChanges() public {
        _activateUsdcPolicy();
        ISeavaultYieldOffers.YieldOffer memory bid = _usdcBid();
        bytes memory context = _usdcContext(bid);
        _preview(bid, TOKEN_ID, context);

        // The wstETH rate shares its revision with USDC offers.
        _setRate(RATE);
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        _preview(bid, TOKEN_ID, context);

        context = _usdcContext(bid);
        _preview(bid, TOKEN_ID, context);
        vm.prank(owner);
        vault.transferOwnership(stranger);
        vm.prank(stranger);
        vault.acceptOwnership();
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        _preview(bid, TOKEN_ID, context);

        // Nothing switches USDC bids off for the new owner: the keeper and policy carry over, and
        // the aUSDC in the vault funds what that keeper signs next.
        context = _usdcContext(bid);
        _generate(bid, context);
        assertEq(aUsdc.balanceOf(address(vault)), USDC_RESERVE - USDC_PRICE);
    }

    function test_aaveMarketIsPinnedToTheChainAndItsCanonicalUsdc() public {
        AaveMarketLookup lookup = new AaveMarketLookup();
        address ethereumUsdc = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        address baseUsdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

        vm.chainId(1);
        assertEq(address(lookup.aavePool(ethereumUsdc)), 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
        assertEq(address(lookup.aavePool(baseUsdc)), address(0));

        vm.chainId(8453);
        assertEq(address(lookup.aavePool(baseUsdc)), 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5);
        assertEq(address(lookup.aavePool(ethereumUsdc)), address(0));
        assertEq(address(lookup.aavePool(address(0))), address(0));

        vm.chainId(10);
        assertEq(address(lookup.aavePool(baseUsdc)), address(0));
    }

    function test_yieldOfferRejectsPaymentTokensWithoutAReserve() public {
        _activateUsdcPolicy();
        ISeavaultYieldOffers.YieldOffer memory bid = _usdcBid();
        bid.paymentToken = WSTETH;
        bytes memory context = _usdcContext(bid);
        vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferItems.selector);
        _preview(bid, TOKEN_ID, context);

        // A module deployed without an Aave market settles no USDC bids.
        SeavaultYieldOfferModule wethOnly = new SeavaultYieldOfferModule(
            address(seaport),
            WETH,
            WSTETH,
            IV3SwapRouter(address(ROUTER)),
            usdc,
            IAavePool(address(0))
        );
        Seavault otherVault =
            newVault(stranger, keeper, keccak256("weth only vault"), address(wethOnly));
        ISeavaultYieldOffers otherOffers = ISeavaultYieldOffers(address(otherVault));
        assertEq(otherOffers.usdcYieldReserveToken(), address(0));
        bytes32 root = vault.policyRoot();
        vm.prank(stranger);
        otherVault.setPolicyRoot(bytes32(0), root);

        bid = _usdcBid();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(keeperPk, otherOffers.yieldOfferDigest(bid));
        context = abi.encode(
            bid,
            abi.encodePacked(r, s, v),
            PolicyFixture.withSibling(_usdcPolicy(), PolicyFixture.leaf(nftPolicy))
        );
        (SpentItem[] memory minimum, SpentItem[] memory maximum) = _items(bid, TOKEN_ID);
        vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferItems.selector);
        otherOffers.previewOrder(address(seaport), stranger, minimum, maximum, context);
    }

    function test_wethAndUsdcYieldOffersShareASettlementButNotAPaymentToken() public {
        _activateUsdcPolicy();
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory wethBid = _bid();
        _generate(
            wethBid,
            abi.encode(
                wethBid,
                _signBid(wethBid, keeperPk),
                PolicyFixture.withSibling(nftPolicy, PolicyFixture.usdcLeaf(_usdcPolicy()))
            )
        );
        ISeavaultYieldOffers.YieldOffer memory usdcBid = _usdcBid();
        (SpentItem[] memory offerItems, ReceivedItem[] memory consideration) =
            _generate(usdcBid, _usdcContext(usdcBid));

        // A second USDC offer would share the first one's allowance.
        ++usdcBid.salt;
        bytes memory second = _usdcContext(usdcBid);
        vm.expectRevert(ISeavaultYieldOffers.UnsettledYieldOffer.selector);
        _generate(usdcBid, second);

        // Neither order is ratified while either payment is outstanding.
        vm.startPrank(address(seaport));
        assertTrue(IERC20(usdc).transferFrom(address(vault), stranger, USDC_PRICE));
        vm.expectRevert(ISeavaultYieldOffers.UnsettledYieldOffer.selector);
        yieldOffers.ratifyOrder(offerItems, consideration, "", new bytes32[](0), 0);
        assertTrue(IERC20(WETH).transferFrom(address(vault), stranger, PRICE));
        assertEq(
            yieldOffers.ratifyOrder(offerItems, consideration, "", new bytes32[](0), 0),
            ContractOffererInterface.ratifyOrder.selector
        );
        vm.stopPrank();
    }

    function test_ownerOptOutAndReenableDoesNotReviveYieldOffer() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        _setRate(0);
        vm.expectRevert(ISeavaultYieldOffers.YieldOfferFundingDisabled.selector);
        _preview(bid, TOKEN_ID, context);

        _setRate(RATE);
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        _preview(bid, TOKEN_ID, context);
    }

    function test_yieldOfferCounterAndSingleCancellation() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Seavault.NotOwnerOrKeeper.selector, stranger));
        yieldOffers.cancelYieldOffer(digest);
        vm.prank(keeper);
        yieldOffers.cancelYieldOffer(digest);
        vm.expectRevert(ISeavaultYieldOffers.YieldOfferClosed.selector);
        _preview(bid, TOKEN_ID, context);

        ++bid.salt;
        context = _context(bid, keeperPk);
        vm.prank(owner);
        vault.incrementCounter();
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        _preview(bid, TOKEN_ID, context);
    }

    function test_ownershipTransferClearsYieldFunding() public {
        _setRate(RATE);
        vm.prank(owner);
        vault.transferOwnership(stranger);
        vm.prank(stranger);
        vault.acceptOwnership();
        assertEq(yieldOffers.maxWstethPerWeth(), 0);
        assertEq(yieldOffers.yieldFundingRevision(), 2);
    }

    function test_ownershipTransferAdvancesRevisionWhenAlreadyDisabled() public {
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        vm.prank(owner);
        vault.transferOwnership(stranger);
        vm.prank(stranger);
        vault.acceptOwnership();
        assertEq(yieldOffers.maxWstethPerWeth(), 0);
        assertEq(yieldOffers.yieldFundingRevision(), 1);

        vm.prank(stranger);
        yieldOffers.setYieldOfferFunding(RATE);
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        _preview(bid, TOKEN_ID, context);
    }

    function test_sharedModuleKeepsVaultSettingsAndSignaturesIndependent() public {
        _setRate(RATE);
        Seavault otherVault =
            newVault(stranger, keeper, keccak256("second yield vault"), vault.hookModule());
        ISeavaultYieldOffers otherOffers = ISeavaultYieldOffers(address(otherVault));
        assertEq(otherVault.hookModule(), vault.hookModule());
        assertEq(otherOffers.maxWstethPerWeth(), 0);

        vm.startPrank(stranger);
        otherVault.setPolicyRoot(bytes32(0), collectionPolicyRoot());
        otherOffers.setYieldOfferFunding(RATE);
        vm.stopPrank();
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        (SpentItem[] memory minimum, SpentItem[] memory maximum) = _items(bid, TOKEN_ID);
        vm.expectRevert(Seavault.UnauthorizedSigner.selector);
        otherOffers.previewOrder(address(seaport), stranger, minimum, maximum, context);

        bytes32 digest = yieldOffers.yieldOfferDigest(bid);
        vm.prank(owner);
        yieldOffers.cancelYieldOffer(digest);
        assertTrue(yieldOffers.closedYieldOffers(digest));
        assertFalse(otherOffers.closedYieldOffers(digest));
    }

    /// A keeper must not pay for an unlisted collection by showing a listed one's row.
    function test_refusesWitnessOfAnotherCollection() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bid.collection = address(new MockERC721());
        bytes memory context = abi.encode(
            bid,
            _signBid(bid, keeperPk),
            PolicyFixture.withSibling(nftPolicy, PolicyFixture.leaf(editionPolicy))
        );
        _refuses(Seavault.InvalidCollectionWitness.selector, bid, context);
    }

    function test_refusesMoreThanOneWitness() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        Seavault.CollectionWitness[] memory two = new Seavault.CollectionWitness[](2);
        two[0] = PolicyFixture.withSibling(nftPolicy, PolicyFixture.leaf(editionPolicy))[0];
        two[1] = two[0];
        _refuses(
            Seavault.InvalidCollectionWitness.selector,
            bid,
            abi.encode(bid, _signBid(bid, keeperPk), two)
        );
    }

    /// The filler quotes the items. Each field has to be the one the keeper signed.
    function test_refusesItemsTheKeeperDidNotSign() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bid.collection = address(edition);
        bid.identifier = EDITION_ID;
        bid.itemType = ItemType.ERC1155;
        bid.quantity = 2;
        bid.amount = 2 * CEILING;
        bytes memory context = _context(bid, keeperPk);
        _preview(bid, EDITION_ID, context); // as signed

        for (uint256 field; field < 6; ++field) {
            (SpentItem[] memory pay, SpentItem[] memory want) = _items(bid, EDITION_ID);
            if (field == 0) want[0].token = address(new MockERC721());
            if (field == 1) want[0].amount = 1;
            if (field == 2) want[0].itemType = ItemType.ERC721;
            if (field == 3) pay[0].amount += 1;
            if (field == 4) pay[0].identifier = 1;
            if (field == 5) pay[0].itemType = ItemType.ERC1155;
            vm.expectRevert(ISeavaultYieldOffers.InvalidYieldOfferItems.selector);
            yieldOffers.previewOrder(address(seaport), stranger, pay, want, context);
        }
    }

    /// Terms a keeper can sign but the module must not honour.
    function test_refusesTermsNoOfferMayCarry() public {
        _setRate(RATE);
        for (uint256 term; term < 5; ++term) {
            ISeavaultYieldOffers.YieldOffer memory bid = _bid();
            bytes4 why = ISeavaultYieldOffers.InvalidYieldOfferItems.selector;
            if (term == 0) bid.amount = 0;
            if (term == 1) (bid.quantity, bid.amount) = (2, 2 * CEILING);
            if (term == 2) bid.itemType = ItemType.ERC721_WITH_CRITERIA;
            if (term == 3) {
                bid.startTime = block.timestamp + 1;
                why = Seavault.InvalidTimeRange.selector;
            }
            if (term == 4) {
                bid.endTime = block.timestamp + vault.maxOrderDuration() + 1;
                why = Seavault.OrderDurationTooLong.selector;
            }
            _refuses(why, bid, _context(bid, keeperPk));
        }
    }

    /// The router is approved for the capped input, not for the reserve.
    function test_routerIsApprovedForTheCappedInputOnly() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        vm.expectCall(
            yieldOffers.yieldReserveToken(),
            abi.encodeWithSignature(
                "approve(address,uint256)", address(ROUTER), bid.amount * RATE / 1 ether
            )
        );
        _generate(bid, context);
    }

    function _refuses(bytes4 why, ISeavaultYieldOffers.YieldOffer memory bid, bytes memory context)
        private
    {
        (SpentItem[] memory pay, SpentItem[] memory want) = _items(bid, bid.identifier);
        vm.expectPartialRevert(why);
        yieldOffers.previewOrder(address(seaport), stranger, pay, want, context);
    }

    function _setRate(uint128 rate) private {
        vm.prank(owner);
        yieldOffers.setYieldOfferFunding(rate);
    }

    function _bid() private view returns (ISeavaultYieldOffers.YieldOffer memory) {
        return ISeavaultYieldOffers.YieldOffer(
            address(nft),
            ItemType.ERC721,
            TOKEN_ID,
            1,
            WETH,
            PRICE,
            block.timestamp,
            block.timestamp + 1 days,
            1,
            false
        );
    }

    function _usdcPolicy() private view returns (PolicyFixture.Rule memory) {
        return PolicyFixture.bounds(address(nft), USDC_CEILING, USDC_CEILING);
    }

    /// @dev Replaces the edition's row with a USDC row for the NFT collection, next to its native
    ///      row.
    function _activateUsdcPolicy() private {
        bytes32 previous = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(
            previous,
            Hashes.commutativeKeccak256(
                PolicyFixture.leaf(nftPolicy), PolicyFixture.usdcLeaf(_usdcPolicy())
            )
        );
    }

    function _usdcBid() private view returns (ISeavaultYieldOffers.YieldOffer memory bid) {
        bid = _bid();
        bid.paymentToken = usdc;
        bid.amount = USDC_PRICE;
    }

    function _usdcContext(ISeavaultYieldOffers.YieldOffer memory bid)
        private
        view
        returns (bytes memory)
    {
        return abi.encode(
            bid,
            _signBid(bid, keeperPk),
            PolicyFixture.withSibling(_usdcPolicy(), PolicyFixture.leaf(nftPolicy))
        );
    }

    function _context(ISeavaultYieldOffers.YieldOffer memory bid, uint256 key)
        private
        view
        returns (bytes memory)
    {
        Seavault.CollectionWitness[] memory witnesses = bid.collection == address(nft)
            ? PolicyFixture.withSibling(nftPolicy, PolicyFixture.leaf(editionPolicy))
            : PolicyFixture.withSibling(editionPolicy, PolicyFixture.leaf(nftPolicy));
        return abi.encode(bid, _signBid(bid, key), witnesses);
    }

    function _signBid(ISeavaultYieldOffers.YieldOffer memory bid, uint256 key)
        private
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, yieldOffers.yieldOfferDigest(bid));
        return abi.encodePacked(r, s, v);
    }

    function _items(ISeavaultYieldOffers.YieldOffer memory bid, uint256 tokenId)
        private
        pure
        returns (SpentItem[] memory minimum, SpentItem[] memory maximum)
    {
        minimum = new SpentItem[](1);
        minimum[0] = SpentItem(ItemType.ERC20, bid.paymentToken, 0, bid.amount);
        maximum = new SpentItem[](1);
        maximum[0] = SpentItem(bid.itemType, bid.collection, tokenId, bid.quantity);
    }

    function _preview(
        ISeavaultYieldOffers.YieldOffer memory bid,
        uint256 tokenId,
        bytes memory context
    ) private view returns (SpentItem[] memory, ReceivedItem[] memory) {
        (SpentItem[] memory minimum, SpentItem[] memory maximum) = _items(bid, tokenId);
        return yieldOffers.previewOrder(address(seaport), stranger, minimum, maximum, context);
    }

    function _generate(ISeavaultYieldOffers.YieldOffer memory bid, bytes memory context)
        private
        returns (SpentItem[] memory, ReceivedItem[] memory)
    {
        (SpentItem[] memory minimum, SpentItem[] memory maximum) = _items(bid, TOKEN_ID);
        vm.prank(address(seaport));
        return yieldOffers.generateOrder(stranger, minimum, maximum, context);
    }
}
