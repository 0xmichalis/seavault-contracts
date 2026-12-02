// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ContractOffererInterface} from "seaport-types/src/interfaces/ContractOffererInterface.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {ReceivedItem, SpentItem} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultYieldOfferModule} from "../src/SeavaultYieldOfferModule.sol";
import {ISeavaultYieldOffers} from "../src/interfaces/ISeavaultYieldOffers.sol";
import {IV3SwapRouter} from "../src/interfaces/IV3SwapRouter.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";
import {VaultTest} from "./helpers/VaultTest.sol";
import {MockERC20} from "./mocks/TokenMocks.sol";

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

contract SeavaultYieldOffersTest is VaultTest {
    address private constant WETH = 0x4200000000000000000000000000000000000006;
    address private constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    MockYieldSwapRouter private constant ROUTER =
        MockYieldSwapRouter(0x2626664c2603336E57B271c5C0b26F421741e481);
    uint256 private constant PRICE = 0.01 ether;
    uint256 private constant RESERVE = 0.1 ether;
    uint256 private constant SWAP_INPUT = 0.008 ether;
    uint128 private constant RATE = 0.85 ether;

    Seavault private unsupportedVault;
    ISeavaultYieldOffers private yieldOffers;

    function setUp() public override {
        vm.chainId(8453);
        super.setUp();
        unsupportedVault = vault;

        vm.etch(WETH, address(weth).code);
        vm.etch(WSTETH, address(new MockERC20()).code);
        vm.etch(address(ROUTER), address(new MockYieldSwapRouter()).code);
        ROUTER.setInput(SWAP_INPUT);
        MockERC20(WETH).mint(address(ROUTER), 1 ether);

        SeavaultYieldOfferModule module = new SeavaultYieldOfferModule(
            address(seaport), WETH, WSTETH, IV3SwapRouter(address(ROUTER))
        );
        implementation = new Seavault(address(seaport), conduit, address(subscriptions), WETH, usdc);
        vault = newVault(owner, keeper, keccak256("yield vault"), address(module));
        yieldOffers = ISeavaultYieldOffers(address(vault));
        vm.prank(owner);
        vault.setPolicyRoot(bytes32(0), collectionPolicyRoot());
        MockERC20(WSTETH).mint(address(vault), RESERVE);
        _setAllowance(RESERVE);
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

    function test_yieldOfferAllowanceIsOwnerSetAndDrawnDownByFills() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        yieldOffers.setYieldOfferAllowance(RESERVE);

        vm.expectEmit(address(vault));
        emit ISeavaultYieldOffers.YieldOfferAllowanceUpdated(SWAP_INPUT + 1);
        _setAllowance(SWAP_INPUT + 1);
        assertEq(yieldOffers.yieldOfferAllowance(), SWAP_INPUT + 1);
        // The allowance bounds spending without revoking what the keeper signed.
        assertEq(yieldOffers.yieldFundingRevision(), 0);

        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        _generate(bid, _context(bid, keeperPk));
        assertEq(yieldOffers.yieldOfferAllowance(), 1);
    }

    function test_yieldOfferOverAllowanceRollsBackAndFillsAtExactAllowance() public {
        _setRate(RATE);
        _setAllowance(SWAP_INPUT - 1);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context = _context(bid, keeperPk);
        bytes32 digest = yieldOffers.yieldOfferDigest(bid);

        vm.expectRevert(
            abi.encodeWithSelector(
                ISeavaultYieldOffers.YieldOfferAllowanceExceeded.selector,
                SWAP_INPUT - 1,
                SWAP_INPUT
            )
        );
        _generate(bid, context);
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(yieldOffers.yieldOfferAllowance(), SWAP_INPUT - 1);
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE);
        assertEq(IERC20(WSTETH).allowance(address(vault), address(ROUTER)), 0);
        assertEq(IERC20(WETH).allowance(address(vault), address(seaport)), 0);

        _setAllowance(SWAP_INPUT);
        _generate(bid, context);
        assertEq(yieldOffers.yieldOfferAllowance(), 0);
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE - SWAP_INPUT);

        // Stand in for Seaport taking the payment, so the next offer is not refused as unsettled.
        vm.prank(address(seaport));
        assertTrue(IERC20(WETH).transferFrom(address(vault), stranger, PRICE));
        ++bid.salt;
        context = _context(bid, keeperPk);
        vm.expectRevert(
            abi.encodeWithSelector(
                ISeavaultYieldOffers.YieldOfferAllowanceExceeded.selector, 0, SWAP_INPUT
            )
        );
        _generate(bid, context);
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE - SWAP_INPUT);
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
        _preview(bid, TOKEN_ID, new bytes(5217));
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
        assertEq(context.length, 5216);
        _preview(bid, TOKEN_ID, context);
    }

    function test_yieldOfferRejectsMissingProofAndPriceOverCeiling() public {
        _setRate(RATE);
        ISeavaultYieldOffers.YieldOffer memory bid = _bid();
        bytes memory context =
            abi.encode(bid, _signBid(bid, keeperPk), new Seavault.CollectionWitness[](0));
        vm.expectRevert(Seavault.InvalidCollectionWitness.selector);
        _preview(bid, TOKEN_ID, context);

        bid.wethAmount = CEILING + 1;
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
        bid.wethAmount = 2 * CEILING;
        _preview(bid, EDITION_ID, _context(bid, keeperPk));

        bid.wethAmount += 1;
        bytes memory context = _context(bid, keeperPk);
        vm.expectRevert(
            abi.encodeWithSelector(Seavault.PriceAboveCeiling.selector, 2 * CEILING, bid.wethAmount)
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
        assertEq(yieldOffers.yieldOfferAllowance(), 0);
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
        assertEq(otherOffers.yieldOfferAllowance(), 0);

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

    function _setRate(uint128 rate) private {
        vm.prank(owner);
        yieldOffers.setYieldOfferFunding(rate);
    }

    function _setAllowance(uint256 allowance) private {
        vm.prank(owner);
        yieldOffers.setYieldOfferAllowance(allowance);
    }

    function _bid() private view returns (ISeavaultYieldOffers.YieldOffer memory) {
        return ISeavaultYieldOffers.YieldOffer(
            address(nft),
            ItemType.ERC721,
            TOKEN_ID,
            1,
            PRICE,
            block.timestamp,
            block.timestamp + 1 days,
            1,
            false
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
        minimum[0] = SpentItem(ItemType.ERC20, WETH, 0, bid.wethAmount);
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
