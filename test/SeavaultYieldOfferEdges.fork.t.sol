// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ItemType, OrderType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {
    AdvancedOrder,
    ConsiderationItem,
    CriteriaResolver,
    FulfillmentComponent,
    OfferItem,
    OrderParameters
} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {ISeavaultYieldOffers} from "../src/interfaces/ISeavaultYieldOffers.sol";
import {YieldOfferModuleDeployment} from "../src/libraries/YieldOfferModuleDeployment.sol";
import {BaseFork} from "./helpers/BaseFork.sol";
import {IAaveSupply} from "./helpers/IAaveSupply.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";
import {MockERC721} from "./mocks/TokenMocks.sol";

/// @notice Seaport behaviours the yield offer module leans on without checking them itself, pinned
///         against the live deployment so a change in any of them fails here first.
/// @dev `generateOrder` swaps the reserve and approves Seaport before Seaport has moved anything, so
///      every fill that does not settle in full has to revert as a whole.
contract SeavaultYieldOfferEdgesForkTest is BaseFork {
    address internal constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    uint256 internal constant PRICE = 0.01 ether;
    uint256 internal constant RESERVE = 0.1 ether;
    uint128 internal constant RATE = 0.85 ether;
    address internal constant AAVE_POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    uint256 internal constant USDC_PRICE = 400e6;
    uint256 internal constant USDC_RESERVE = 1000e6;

    Seavault internal vault;
    ISeavaultYieldOffers internal yieldOffers;
    MockERC721 internal nft;
    address internal seller = makeAddr("seller");
    uint256 internal keeperPk;
    PolicyFixture.Rule internal policy;
    PolicyFixture.Rule internal usdcPolicy;
    IERC20 internal aUsdc;
    uint256 internal usdcDeposit;

    function setUp() public {
        forkBase();
        address keeper;
        (keeper, keeperPk) = makeAddrAndKey("keeper");
        nft = new MockERC721();
        nft.mint(seller, 1);
        nft.mint(seller, 2);
        vm.prank(seller);
        nft.setApprovalForAll(address(SEAPORT), true);

        SeavaultFactory factory =
            new SeavaultFactory(address(SEAPORT), OPENSEA_CONDUIT, address(this), WETH, USDC);
        address module = YieldOfferModuleDeployment.deploy(address(SEAPORT), WETH, factory.usdc());
        factory.setModuleAllowed(module, true);
        vault = factory.createVault(bytes32(0), keeper, module);
        yieldOffers = ISeavaultYieldOffers(address(vault));

        PolicyFixture.assign(policy, address(nft), PRICE, PRICE);
        PolicyFixture.assign(usdcPolicy, address(nft), USDC_PRICE, USDC_PRICE);
        vault.setPolicyRoot(
            bytes32(0),
            Hashes.commutativeKeccak256(
                PolicyFixture.leaf(policy), PolicyFixture.usdcLeaf(usdcPolicy)
            )
        );
        deal(WSTETH, address(vault), RESERVE);
        yieldOffers.setYieldOfferFunding(RATE);

        deal(USDC, address(this), USDC_RESERVE);
        IERC20(USDC).approve(AAVE_POOL, USDC_RESERVE);
        IAaveSupply(AAVE_POOL).supply(USDC, USDC_RESERVE, address(vault), 0);
        aUsdc = IERC20(yieldOffers.usdcYieldReserveToken());
        usdcDeposit = aUsdc.balanceOf(address(vault));
    }

    /// Seaport rejects a generated order whose recipient differs from the one the filler named.
    /// The module has swapped and approved by then, so Seaport skipping the order instead of
    /// reverting would keep the swap, close the offer and strand the approval.
    function test_rejectedGeneratedOrderRevertsInsteadOfBeingSkipped() public {
        (AdvancedOrder memory order, bytes32 digest) = _order(1);
        order.parameters.consideration[0].recipient = payable(makeAddr("thief"));

        // Seaport names a contract order by its offerer and nonce.
        vm.expectRevert(
            abi.encodeWithSignature(
                "InvalidContractOrder(bytes32)", bytes32(uint256(uint160(address(vault))) << 96)
            )
        );
        _fulfillAvailable(_batch(order));

        _assertUntouched(digest);
        assertEq(nft.ownerOf(1), seller);
    }

    /// Paying through the conduit would spend the owner's allowance for ordinary bids and leave the
    /// settlement approval behind. `ratifyOrder` refuses the fill.
    function test_conduitSettledFillIsRefused() public {
        deal(WETH, address(vault), PRICE);
        vault.setConduitAllowance(WETH, PRICE);
        (AdvancedOrder memory order, bytes32 digest) = _order(1);
        order.parameters.conduitKey = OPENSEA_CONDUIT_KEY;

        vm.expectRevert(ISeavaultYieldOffers.UnsettledYieldOffer.selector);
        vm.prank(seller);
        SEAPORT.fulfillAdvancedOrder(order, new CriteriaResolver[](0), bytes32(0), seller);

        _assertUntouched(digest);
        assertEq(IERC20(WETH).balanceOf(address(vault)), PRICE);
        assertEq(IERC20(WETH).allowance(address(vault), OPENSEA_CONDUIT), PRICE);
        assertEq(nft.ownerOf(1), seller);
    }

    /// A batch asks every order to generate before it moves anything, so the second offer of one
    /// vault meets the first one's approval. Seaport skips it and leaves it open.
    function test_secondOfferOfOneVaultInABatchIsSkippedAndStaysOpen() public {
        (AdvancedOrder memory first, bytes32 firstDigest) = _order(1);
        (AdvancedOrder memory second, bytes32 secondDigest) = _order(2);
        AdvancedOrder[] memory orders = new AdvancedOrder[](2);
        orders[0] = first;
        orders[1] = second;

        bool[] memory available = _fulfillAvailable(orders);

        assertTrue(available[0]);
        assertFalse(available[1]);
        assertTrue(yieldOffers.closedYieldOffers(firstDigest));
        assertFalse(yieldOffers.closedYieldOffers(secondDigest));
        assertEq(nft.ownerOf(1), address(vault));
        assertEq(nft.ownerOf(2), seller);
        assertEq(IERC20(WETH).balanceOf(seller), PRICE);
        assertEq(IERC20(WETH).allowance(address(vault), address(SEAPORT)), 0);
        assertGe(IERC20(WSTETH).balanceOf(address(vault)), RESERVE - PRICE * RATE / 1 ether);
    }

    /// A conduit-settled USDC fill would pay out of the USDC the vault holds for ordinary bids and
    /// keep the Aave withdrawal next to it. `ratifyOrder` refuses it like the WETH one.
    function test_conduitSettledUsdcFillLeavesTheVaultsOwnUsdcAlone() public {
        deal(USDC, address(vault), USDC_PRICE);
        vault.setConduitAllowance(USDC, USDC_PRICE);
        (AdvancedOrder memory order, bytes32 digest) = _order(1, USDC, USDC_PRICE);
        order.parameters.conduitKey = OPENSEA_CONDUIT_KEY;

        vm.expectRevert(ISeavaultYieldOffers.UnsettledYieldOffer.selector);
        vm.prank(seller);
        SEAPORT.fulfillAdvancedOrder(order, new CriteriaResolver[](0), bytes32(0), seller);

        _assertUntouched(digest);
        assertEq(IERC20(USDC).balanceOf(address(vault)), USDC_PRICE);
        assertEq(IERC20(USDC).allowance(address(vault), OPENSEA_CONDUIT), USDC_PRICE);
        assertEq(nft.ownerOf(1), seller);
    }

    /// Each payment token has its own settlement approval, so one vault can fill a WETH and a USDC
    /// offer in the same batch. `ratifyOrder` checks both approvals: it relies on Seaport ratifying
    /// only after every order in the batch has moved its items.
    function test_wethAndUsdcOffersOfOneVaultFillInOneBatch() public {
        (AdvancedOrder memory wethOrder, bytes32 wethDigest) = _order(1);
        (AdvancedOrder memory usdcOrder, bytes32 usdcDigest) = _order(2, USDC, USDC_PRICE);
        AdvancedOrder[] memory orders = new AdvancedOrder[](2);
        orders[0] = wethOrder;
        orders[1] = usdcOrder;

        bool[] memory available = _fulfillAvailable(orders);

        assertTrue(available[0]);
        assertTrue(available[1]);
        assertTrue(yieldOffers.closedYieldOffers(wethDigest));
        assertTrue(yieldOffers.closedYieldOffers(usdcDigest));
        assertEq(nft.ownerOf(1), address(vault));
        assertEq(nft.ownerOf(2), address(vault));
        assertEq(IERC20(WETH).balanceOf(seller), PRICE);
        assertEq(IERC20(USDC).balanceOf(seller), USDC_PRICE);
        assertEq(IERC20(WETH).allowance(address(vault), address(SEAPORT)), 0);
        assertEq(IERC20(USDC).allowance(address(vault), address(SEAPORT)), 0);
        assertApproxEqAbs(aUsdc.balanceOf(address(vault)), usdcDeposit - USDC_PRICE, 2);
    }

    function _assertUntouched(bytes32 digest) internal view {
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(IERC20(WSTETH).balanceOf(address(vault)), RESERVE);
        assertEq(IERC20(WSTETH).allowance(address(vault), address(SEAPORT)), 0);
        assertEq(IERC20(WETH).allowance(address(vault), address(SEAPORT)), 0);
        assertEq(IERC20(WETH).balanceOf(seller), 0);
        assertEq(aUsdc.balanceOf(address(vault)), usdcDeposit);
        assertEq(IERC20(USDC).allowance(address(vault), address(SEAPORT)), 0);
        assertEq(IERC20(USDC).balanceOf(seller), 0);
    }

    function _batch(AdvancedOrder memory order) internal pure returns (AdvancedOrder[] memory) {
        AdvancedOrder[] memory orders = new AdvancedOrder[](1);
        orders[0] = order;
        return orders;
    }

    /// @dev Every order pays for one NFT, so each has one offer and one consideration component.
    function _fulfillAvailable(AdvancedOrder[] memory orders)
        internal
        returns (bool[] memory available)
    {
        FulfillmentComponent[][] memory components = new FulfillmentComponent[][](orders.length);
        for (uint256 i; i < orders.length; ++i) {
            components[i] = new FulfillmentComponent[](1);
            components[i][0] = FulfillmentComponent(i, 0);
        }
        vm.prank(seller);
        (available,) = SEAPORT.fulfillAvailableAdvancedOrders(
            orders,
            new CriteriaResolver[](0),
            components,
            components,
            bytes32(0),
            seller,
            orders.length
        );
    }

    function _order(uint256 tokenId)
        internal
        view
        returns (AdvancedOrder memory order, bytes32 digest)
    {
        return _order(tokenId, WETH, PRICE);
    }

    function _order(uint256 tokenId, address paymentToken, uint256 amount)
        internal
        view
        returns (AdvancedOrder memory order, bytes32 digest)
    {
        ISeavaultYieldOffers.YieldOffer memory bid = ISeavaultYieldOffers.YieldOffer({
            collection: address(nft),
            itemType: ItemType.ERC721,
            identifier: tokenId,
            quantity: 1,
            paymentToken: paymentToken,
            amount: amount,
            startTime: block.timestamp,
            endTime: block.timestamp + 1 days,
            salt: tokenId,
            collectionWide: false
        });
        digest = yieldOffers.yieldOfferDigest(bid);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(keeperPk, digest);

        OfferItem[] memory offer = new OfferItem[](1);
        offer[0] = OfferItem(ItemType.ERC20, paymentToken, 0, amount, amount);
        ConsiderationItem[] memory consideration = new ConsiderationItem[](1);
        consideration[0] = ConsiderationItem(
            ItemType.ERC721, address(nft), tokenId, 1, 1, payable(address(vault))
        );
        order = AdvancedOrder({
            parameters: OrderParameters({
                offerer: address(vault),
                zone: address(0),
                offer: offer,
                consideration: consideration,
                orderType: OrderType.CONTRACT,
                startTime: bid.startTime,
                endTime: bid.endTime,
                zoneHash: bytes32(0),
                salt: bid.salt,
                conduitKey: bytes32(0),
                totalOriginalConsiderationItems: 1
            }),
            numerator: 1,
            denominator: 1,
            signature: "",
            extraData: abi.encode(
                bid,
                abi.encodePacked(r, s, v),
                paymentToken == WETH
                    ? PolicyFixture.withSibling(policy, PolicyFixture.usdcLeaf(usdcPolicy))
                    : PolicyFixture.withSibling(usdcPolicy, PolicyFixture.leaf(policy))
            )
        });
    }
}
