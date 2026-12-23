// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ItemType, OrderType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {
    AdvancedOrder,
    ConsiderationItem,
    CriteriaResolver,
    Fulfillment,
    FulfillmentComponent,
    OfferItem,
    OrderComponents,
    OrderParameters
} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {ISeavaultYieldOffers} from "../src/interfaces/ISeavaultYieldOffers.sol";
import {SeaportOrderHash} from "../src/libraries/SeaportOrderHash.sol";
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

    /// Each bid in a batch has to receive an NFT of its own. The first transfer moves the only one to
    /// the vault, so the second fails and takes both fills with it.
    function test_oneNftCannotFillTwoOffersOfOneVault() public {
        (AdvancedOrder[] memory orders, bytes32 wethDigest, bytes32 usdcDigest) = _offersForOneNft();

        vm.expectRevert(
            abi.encodeWithSelector(
                IERC721Errors.ERC721InsufficientApproval.selector, address(SEAPORT), 1
            )
        );
        _fulfillAvailable(orders);

        _assertUntouched(wethDigest);
        _assertUntouched(usdcDigest);
        assertEq(nft.ownerOf(1), seller);
    }

    /// Aggregating the two deliveries into one transfer asks for two of an ERC721, which Seaport
    /// refuses.
    function test_oneNftCannotFillTwoOffersThroughAnAggregatedDelivery() public {
        (AdvancedOrder[] memory orders, bytes32 wethDigest, bytes32 usdcDigest) = _offersForOneNft();
        FulfillmentComponent[][] memory payments = new FulfillmentComponent[][](2);
        payments[0] = _component(0);
        payments[1] = _component(1);
        FulfillmentComponent[][] memory deliveries = new FulfillmentComponent[][](1);
        deliveries[0] = new FulfillmentComponent[](2);
        deliveries[0][0] = FulfillmentComponent(0, 0);
        deliveries[0][1] = FulfillmentComponent(1, 0);

        vm.expectRevert(abi.encodeWithSignature("InvalidERC721TransferAmount(uint256)", 2));
        vm.prank(seller);
        SEAPORT.fulfillAvailableAdvancedOrders(
            orders, new CriteriaResolver[](0), payments, deliveries, bytes32(0), seller, 2
        );

        _assertUntouched(wethDigest);
        _assertUntouched(usdcDigest);
        assertEq(nft.ownerOf(1), seller);
    }

    /// Anyone can match the vault's own listing against its own bid. The vault keeps the NFT and the
    /// WETH, so the fill only converts wstETH, at no worse than the owner's rate.
    function test_vaultListingMatchedWithItsOwnOfferOnlyConvertsTheReserve() public {
        nft.mint(address(vault), 3);
        vault.setConduitApprovalForAll(address(nft), true);
        (AdvancedOrder memory bid, bytes32 digest) = _order(3);
        AdvancedOrder[] memory orders = new AdvancedOrder[](2);
        orders[0] = _wethListing(3);
        orders[1] = bid;
        // Each order's offer pays the other's consideration.
        Fulfillment[] memory fulfillments = new Fulfillment[](2);
        fulfillments[0] = Fulfillment(_component(0), _component(1));
        fulfillments[1] = Fulfillment(_component(1), _component(0));
        address matcher = makeAddr("matcher");

        vm.prank(matcher);
        SEAPORT.matchAdvancedOrders(orders, new CriteriaResolver[](0), fulfillments, matcher);

        assertTrue(yieldOffers.closedYieldOffers(digest));
        assertEq(nft.ownerOf(3), address(vault));
        assertEq(IERC20(WETH).balanceOf(address(vault)), PRICE);
        assertEq(IERC20(WETH).balanceOf(matcher), 0);
        assertEq(IERC20(WETH).allowance(address(vault), address(SEAPORT)), 0);
        uint256 reserve = IERC20(WSTETH).balanceOf(address(vault));
        assertLt(reserve, RESERVE);
        assertGe(reserve, RESERVE - PRICE * RATE / 1 ether);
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

    function _component(uint256 orderIndex) internal pure returns (FulfillmentComponent[] memory) {
        FulfillmentComponent[] memory components = new FulfillmentComponent[](1);
        components[0] = FulfillmentComponent(orderIndex, 0);
        return components;
    }

    /// @dev Bids in different payment tokens, so the shared settlement approval cannot skip either.
    function _offersForOneNft()
        internal
        view
        returns (AdvancedOrder[] memory orders, bytes32 wethDigest, bytes32 usdcDigest)
    {
        orders = new AdvancedOrder[](2);
        (orders[0], wethDigest) = _order(1);
        (orders[1], usdcDigest) = _order(1, USDC, USDC_PRICE);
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

    function _wethListing(uint256 tokenId) internal view returns (AdvancedOrder memory) {
        OrderComponents memory listing;
        listing.offerer = address(vault);
        listing.offer = new OfferItem[](1);
        listing.offer[0] = OfferItem(ItemType.ERC721, address(nft), tokenId, 1, 1);
        listing.consideration = new ConsiderationItem[](1);
        listing.consideration[0] =
            ConsiderationItem(ItemType.ERC20, WETH, 0, PRICE, PRICE, payable(address(vault)));
        listing.startTime = block.timestamp;
        listing.endTime = block.timestamp + 1 days;
        listing.conduitKey = OPENSEA_CONDUIT_KEY;
        listing.counter = SEAPORT.getCounter(address(vault));
        (, bytes32 separator,) = SEAPORT.information();
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(keeperPk, SeaportOrderHash.digest(separator, listing));

        return AdvancedOrder({
            parameters: OrderParameters({
                offerer: listing.offerer,
                zone: listing.zone,
                offer: listing.offer,
                consideration: listing.consideration,
                orderType: listing.orderType,
                startTime: listing.startTime,
                endTime: listing.endTime,
                zoneHash: listing.zoneHash,
                salt: listing.salt,
                conduitKey: listing.conduitKey,
                totalOriginalConsiderationItems: 1
            }),
            numerator: 1,
            denominator: 1,
            signature: abi.encode(
                listing,
                abi.encodePacked(r, s, v),
                PolicyFixture.withSibling(policy, PolicyFixture.usdcLeaf(usdcPolicy))
            ),
            extraData: ""
        });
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
