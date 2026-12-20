// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Test} from "forge-std/Test.sol";
import {ItemType, OrderType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {
    ConsiderationItem,
    OfferItem,
    OrderComponents
} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../../src/Seavault.sol";
import {SeaportOrderHash} from "../../src/libraries/SeaportOrderHash.sol";
import {SeavaultClone} from "../../src/libraries/SeavaultClone.sol";
import {MockSeaport} from "../mocks/MockSeaport.sol";
import {MockSubscriptionRegistry} from "../mocks/MockSubscriptionRegistry.sol";
import {MockERC1155, MockERC721, MockWETH} from "../mocks/TokenMocks.sol";
import {PolicyFixture} from "./PolicyFixture.sol";

/// @notice Vault under a mocked Seaport, with builders for the order shapes OpenSea posts.
/// @dev The subscription starts active, so suites that are not about it are unaffected; the
///      subscription suite flips `subscriptions`.
abstract contract VaultTest is Test {
    uint256 internal constant FLOOR = 1 ether;
    uint256 internal constant CEILING = 0.5 ether;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant TOKEN_ID = 42;
    uint256 internal constant EDITION_ID = 7;

    Seavault internal vault;
    Seavault internal implementation;
    MockSeaport internal seaport;
    MockSubscriptionRegistry internal subscriptions;
    MockERC721 internal nft;
    MockERC1155 internal edition;
    MockWETH internal weth;

    address internal conduit = makeAddr("conduit");
    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal treasury = makeAddr("treasury");
    address internal stranger = makeAddr("stranger");
    address internal usdc = makeAddr("usdc");
    address internal keeper;
    uint256 internal keeperPk;
    PolicyFixture.Rule internal nftPolicy;
    PolicyFixture.Rule internal editionPolicy;

    function setUp() public virtual {
        (keeper, keeperPk) = makeAddrAndKey("keeper");
        seaport = new MockSeaport();
        subscriptions = new MockSubscriptionRegistry();
        nft = new MockERC721();
        edition = new MockERC1155();
        weth = new MockWETH();
        implementation =
            new Seavault(address(seaport), conduit, address(subscriptions), address(weth), usdc);
        vault = newVault(owner, keeper, keccak256("primary"));
        PolicyFixture.assign(nftPolicy, address(nft), FLOOR, CEILING);
        PolicyFixture.assign(editionPolicy, address(edition), FLOOR, CEILING);

        vm.startPrank(owner);
        vault.setPolicyRoot(bytes32(0), collectionPolicyRoot());
        vm.stopPrank();
    }

    function newClone(Seavault target, bytes32 salt) internal returns (Seavault) {
        return newClone(target, salt, address(0));
    }

    function newClone(Seavault target, bytes32 salt, address module) internal returns (Seavault) {
        return
            Seavault(
                payable(Create2.deploy(0, salt, SeavaultClone.initCode(address(target), module)))
            );
    }

    function newVault(address vaultOwner, address vaultKeeper, bytes32 salt)
        internal
        returns (Seavault)
    {
        return newVault(vaultOwner, vaultKeeper, salt, address(0));
    }

    function newVault(address vaultOwner, address vaultKeeper, bytes32 salt, address module)
        internal
        returns (Seavault instance)
    {
        instance = newClone(implementation, salt, module);
        vm.prank(address(subscriptions));
        instance.initialize(vaultOwner, vaultKeeper);
    }

    function collectionPolicyRoot() internal view returns (bytes32) {
        return PolicyFixture.root(nftPolicy, editionPolicy);
    }

    function setNftPolicy(uint256 floor, uint256 ceiling) internal {
        nftPolicy.floor = floor;
        nftPolicy.ceiling = ceiling;
        bytes32 previous = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(previous, collectionPolicyRoot());
    }

    /// @dev Gives an NFT a floor of its own in the native row and activates the new root.
    function setNftTokenFloor(uint256 tokenId, uint256 floorPerUnit) internal {
        PolicyFixture.setTokenFloor(nftPolicy, tokenId, floorPerUnit);
        bytes32 previous = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(previous, collectionPolicyRoot());
    }

    function policyWitnesses(OrderComponents memory order)
        internal
        view
        returns (Seavault.CollectionWitness[] memory)
    {
        return PolicyFixture.forOrder(nftPolicy, editionPolicy, order);
    }

    /*//////////////////////////////////////////////////////////////
                             ORDER BUILDERS
    //////////////////////////////////////////////////////////////*/

    /// @dev ERC721 listing paying `price` in native ETH to the vault.
    function listing(uint256 price) internal view returns (OrderComponents memory order) {
        order = emptyOrder();
        order.offer = new OfferItem[](1);
        order.offer[0] = OfferItem(ItemType.ERC721, address(nft), TOKEN_ID, 1, 1);
        order.consideration = new ConsiderationItem[](1);
        order.consideration[0] = payment(vault.NATIVE_TOKEN(), price, address(vault));
    }

    /// @dev ERC721 listing at `price` total, of which `feeBps` is routed to a fee recipient.
    function listingWithFee(uint256 price, uint256 feeBps)
        internal
        view
        returns (OrderComponents memory order)
    {
        uint256 fee = (price * feeBps) / BPS;
        order = listing(price - fee);
        order.consideration = withFee(order.consideration, vault.NATIVE_TOKEN(), fee);
    }

    /// @dev ERC1155 listing of `units` editions paying `proceeds` in native ETH to the vault.
    function editionListing(uint256 units, uint256 proceeds)
        internal
        view
        returns (OrderComponents memory order)
    {
        order = emptyOrder();
        order.offer = new OfferItem[](1);
        order.offer[0] = OfferItem(ItemType.ERC1155, address(edition), EDITION_ID, units, units);
        order.consideration = new ConsiderationItem[](1);
        order.consideration[0] = payment(vault.NATIVE_TOKEN(), proceeds, address(vault));
    }

    /// @dev WETH offer of `price` for one ERC721, delivered to the vault.
    function offer(uint256 price) internal view returns (OrderComponents memory order) {
        order = emptyOrder();
        order.offer = new OfferItem[](1);
        order.offer[0] = OfferItem(ItemType.ERC20, address(weth), 0, price, price);
        order.consideration = new ConsiderationItem[](1);
        order.consideration[0] = ConsiderationItem(
            ItemType.ERC721, address(nft), TOKEN_ID, 1, 1, payable(address(vault))
        );
    }

    /// @dev WETH offer of `price` total, of which `feeBps` is routed to a fee recipient.
    function offerWithFee(uint256 price, uint256 feeBps)
        internal
        view
        returns (OrderComponents memory order)
    {
        order = offer(price);
        order.consideration = withFee(order.consideration, address(weth), (price * feeBps) / BPS);
    }

    /// @dev WETH collection offer of `price` for `units` editions matching any id in `edition`.
    function criteriaOffer(uint256 price, uint256 units)
        internal
        view
        returns (OrderComponents memory order)
    {
        order = offer(price);
        order.consideration[0] = ConsiderationItem(
            ItemType.ERC1155_WITH_CRITERIA,
            address(edition),
            0,
            units,
            units,
            payable(address(vault))
        );
    }

    function emptyOrder() internal view returns (OrderComponents memory) {
        return OrderComponents({
            offerer: address(vault),
            zone: address(0),
            offer: new OfferItem[](0),
            consideration: new ConsiderationItem[](0),
            orderType: OrderType.PARTIAL_OPEN,
            startTime: block.timestamp,
            endTime: block.timestamp + 1 hours,
            zoneHash: bytes32(0),
            salt: 0xfeed,
            conduitKey: bytes32(0),
            counter: 0
        });
    }

    function payment(address token, uint256 amount, address recipient)
        internal
        pure
        returns (ConsiderationItem memory)
    {
        return ConsiderationItem(
            token == address(0) ? ItemType.NATIVE : ItemType.ERC20,
            token,
            0,
            amount,
            amount,
            payable(recipient)
        );
    }

    function withFee(ConsiderationItem[] memory consideration, address token, uint256 fee)
        internal
        view
        returns (ConsiderationItem[] memory)
    {
        return withPayment(consideration, token, fee, feeRecipient);
    }

    function withPayment(
        ConsiderationItem[] memory consideration,
        address token,
        uint256 amount,
        address to
    ) internal pure returns (ConsiderationItem[] memory extended) {
        extended = new ConsiderationItem[](consideration.length + 1);
        for (uint256 i; i < consideration.length; ++i) {
            extended[i] = consideration[i];
        }
        extended[consideration.length] = payment(token, amount, to);
    }

    /*//////////////////////////////////////////////////////////////
                          SIGNING & VALIDATION
    //////////////////////////////////////////////////////////////*/

    function digestOf(OrderComponents memory order) internal view returns (bytes32) {
        return SeaportOrderHash.digest(
            SeaportOrderHash.domainSeparator(address(seaport), keccak256("1.6")), order
        );
    }

    function validate(OrderComponents memory order) internal view returns (bytes4) {
        return vault.isValidSignature(digestOf(order), payloadFor(order, keeperPk));
    }

    function validateSignedBy(OrderComponents memory order, uint256 signerPk)
        internal
        view
        returns (bytes4)
    {
        return vault.isValidSignature(digestOf(order), payloadFor(order, signerPk));
    }

    /// @dev The keeper publishes the order components, signature and collection witnesses together.
    function payloadFor(OrderComponents memory order, uint256 signerPk)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(order, signatureFor(order, signerPk), policyWitnesses(order));
    }

    function signatureFor(OrderComponents memory order, uint256 signerPk)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digestOf(order));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Digest and payload are prepared before arming the expectation so that it applies to the
    ///      validation call and nothing else.
    function expectRevertOn(bytes memory expectedError, OrderComponents memory order) internal {
        expectRevertOnSignedBy(expectedError, order, keeperPk);
    }

    function expectRevertOnSignedBy(
        bytes memory expectedError,
        OrderComponents memory order,
        uint256 signerPk
    ) internal {
        bytes32 digest = digestOf(order);
        bytes memory signature = payloadFor(order, signerPk);

        vm.expectRevert(expectedError);
        vault.isValidSignature(digest, signature);
    }
}
