// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ItemType, OrderType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {
    AdvancedOrder,
    ConsiderationItem,
    CriteriaResolver,
    OfferItem,
    OrderParameters
} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {ISeavaultYieldOffers} from "../src/interfaces/ISeavaultYieldOffers.sol";
import {YieldOfferModuleDeployment} from "../src/libraries/YieldOfferModuleDeployment.sol";
import {BaseFork} from "./helpers/BaseFork.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";
import {MockERC721} from "./mocks/TokenMocks.sol";

contract SeavaultYieldOffersForkTest is BaseFork {
    address private constant BASE_WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address private constant BASE_ROUTER = 0x2626664c2603336E57B271c5C0b26F421741e481;
    address private constant ETHEREUM_WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address private constant ETHEREUM_WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address private constant ETHEREUM_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    uint256 private constant ETHEREUM_FORK_BLOCK = 26_541_301;
    uint256 private constant PRICE = 0.01 ether;
    uint256 private constant RESERVE = 0.1 ether;
    uint128 private constant RATE = 0.85 ether;
    uint256 private constant TOKEN_ID = 42;

    struct SwapRoute {
        address weth;
        address wsteth;
        address router;
    }

    function test_baseSellerFillsWstethBackedItemOffer() public {
        forkBase();
        _assertSellerFill(SwapRoute(WETH, BASE_WSTETH, BASE_ROUTER), false);
    }

    function test_ethereumSellerFillsWstethBackedCollectionOffer() public {
        string memory rpcUrl = vm.envOr("ETHEREUM_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpcUrl, ETHEREUM_FORK_BLOCK);
        _assertSellerFill(SwapRoute(ETHEREUM_WETH, ETHEREUM_WSTETH, ETHEREUM_ROUTER), true);
    }

    function _assertSellerFill(SwapRoute memory route, bool collectionWide) private {
        address seller = makeAddr("seller");
        MockERC721 nft = new MockERC721();
        nft.mint(seller, TOKEN_ID);
        Seavault vault;
        ISeavaultYieldOffers yieldOffers;
        AdvancedOrder memory order;
        bytes32 digest;
        {
            (address keeper, uint256 keeperPk) = makeAddrAndKey("keeper");
            SeavaultFactory factory = new SeavaultFactory(
                address(SEAPORT), OPENSEA_CONDUIT, address(this), route.weth, address(0)
            );
            address module = YieldOfferModuleDeployment.deploy(address(SEAPORT), route.weth);
            assertNotEq(module, address(0));
            factory.setModuleAllowed(module, true);
            vault = factory.createVault(bytes32(0), keeper, module);
            yieldOffers = ISeavaultYieldOffers(address(vault));
            factory.setModuleAllowed(module, false);
            assertEq(vault.hookModule(), module);

            PolicyFixture.Rule memory rule = PolicyFixture.bounds(address(nft), PRICE, PRICE);
            vault.setPolicyRoot(bytes32(0), PolicyFixture.leaf(rule));
            assertEq(yieldOffers.yieldReserveToken(), route.wsteth);
            deal(route.wsteth, address(vault), RESERVE);
            assertEq(IERC20(route.weth).balanceOf(address(vault)), 0);
            assertEq(IERC20(route.weth).allowance(address(vault), OPENSEA_CONDUIT), 0);

            ISeavaultYieldOffers.YieldOffer memory bid = ISeavaultYieldOffers.YieldOffer({
                collection: address(nft),
                itemType: ItemType.ERC721,
                identifier: collectionWide ? 0 : TOKEN_ID,
                quantity: 1,
                wethAmount: PRICE,
                startTime: block.timestamp,
                endTime: block.timestamp + 1 days,
                salt: 1,
                collectionWide: collectionWide
            });
            order = _order(vault, route.weth, bid);
            order.extraData = _context(vault, bid, keeperPk, rule);

            vm.expectRevert(ISeavaultYieldOffers.YieldOfferFundingDisabled.selector);
            _fill(order, seller);
            assertEq(nft.ownerOf(TOKEN_ID), seller);
            assertEq(IERC20(route.wsteth).balanceOf(address(vault)), RESERVE);

            yieldOffers.setYieldOfferFunding(RATE);
            yieldOffers.setYieldOfferAllowance(RESERVE);
            digest = yieldOffers.yieldOfferDigest(bid);
            order.extraData = _context(vault, bid, keeperPk, rule);
        }

        vm.expectRevert(
            abi.encodeWithSelector(
                IERC721Errors.ERC721InsufficientApproval.selector, address(SEAPORT), TOKEN_ID
            )
        );
        _fill(order, seller);
        assertFalse(yieldOffers.closedYieldOffers(digest));
        assertEq(IERC20(route.wsteth).balanceOf(address(vault)), RESERVE);
        assertEq(IERC20(route.weth).balanceOf(address(vault)), 0);
        assertEq(IERC20(route.weth).balanceOf(seller), 0);

        vm.prank(seller);
        nft.approve(address(SEAPORT), TOKEN_ID);
        assertTrue(_fill(order, seller));

        assertEq(nft.ownerOf(TOKEN_ID), address(vault));
        assertEq(IERC20(route.weth).balanceOf(seller), PRICE);
        assertEq(IERC20(route.weth).balanceOf(address(vault)), 0);
        uint256 spent = RESERVE - IERC20(route.wsteth).balanceOf(address(vault));
        assertGt(spent, 0);
        assertLe(spent, PRICE * RATE / 1 ether);
        assertEq(yieldOffers.yieldOfferAllowance(), RESERVE - spent);
        assertEq(IERC20(route.wsteth).allowance(address(vault), route.router), 0);
        assertEq(IERC20(route.weth).allowance(address(vault), address(SEAPORT)), 0);
        assertTrue(yieldOffers.closedYieldOffers(digest));

        vm.expectRevert(ISeavaultYieldOffers.YieldOfferClosed.selector);
        _fill(order, seller);
    }

    function _fill(AdvancedOrder memory order, address seller) private returns (bool) {
        vm.prank(seller);
        return SEAPORT.fulfillAdvancedOrder(order, new CriteriaResolver[](0), bytes32(0), seller);
    }

    function _context(
        Seavault vault,
        ISeavaultYieldOffers.YieldOffer memory bid,
        uint256 keeperPk,
        PolicyFixture.Rule memory rule
    ) private view returns (bytes memory) {
        bytes32 digest = ISeavaultYieldOffers(address(vault)).yieldOfferDigest(bid);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(keeperPk, digest);
        return abi.encode(bid, abi.encodePacked(r, s, v), PolicyFixture.single(rule));
    }

    function _order(Seavault vault, address weth, ISeavaultYieldOffers.YieldOffer memory bid)
        private
        pure
        returns (AdvancedOrder memory)
    {
        OfferItem[] memory offer = new OfferItem[](1);
        offer[0] = OfferItem(ItemType.ERC20, weth, 0, PRICE, PRICE);
        ConsiderationItem[] memory consideration = new ConsiderationItem[](1);
        consideration[0] = ConsiderationItem(
            ItemType.ERC721, bid.collection, TOKEN_ID, 1, 1, payable(address(vault))
        );
        return AdvancedOrder({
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
            extraData: ""
        });
    }
}
