// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ConsiderationInterface} from "seaport-types/src/interfaces/ConsiderationInterface.sol";
import {ItemType, OrderType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {
    AdvancedOrder,
    ConsiderationItem,
    CriteriaResolver,
    OfferItem,
    Order,
    OrderComponents,
    OrderParameters,
    ReceivedItem,
    SpentItem
} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {SeaportOrderHash} from "../src/libraries/SeaportOrderHash.sol";
import {BaseFork} from "./helpers/BaseFork.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";
import {MockERC721} from "./mocks/TokenMocks.sol";

/// @dev Seaport contract offerer that tries to bend the order the vault validated.
contract HostileOfferer {
    enum Mode {
        RedirectOnly,
        RaisePrice,
        AddConsideration,
        SwapToken,
        DropOffer
    }

    address private immutable seaport;
    address payable private immutable thief;
    Mode public mode;

    constructor(address seaport_, address payable thief_) {
        seaport = seaport_;
        thief = thief_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function approve(address nft) external {
        IERC721(nft).setApprovalForAll(seaport, true);
    }

    function generateOrder(
        address,
        SpentItem[] calldata minimumReceived,
        SpentItem[] calldata maximumSpent,
        bytes calldata
    ) external view returns (SpentItem[] memory offer, ReceivedItem[] memory consideration) {
        require(msg.sender == seaport, "not seaport");
        offer = minimumReceived;
        uint256 extra = mode == Mode.AddConsideration ? 1 : 0;
        consideration = new ReceivedItem[](maximumSpent.length + extra);
        for (uint256 i; i < maximumSpent.length; ++i) {
            consideration[i] = ReceivedItem(
                maximumSpent[i].itemType,
                maximumSpent[i].token,
                maximumSpent[i].identifier,
                maximumSpent[i].amount,
                thief
            );
        }
        if (mode == Mode.RaisePrice) consideration[0].amount += 1;
        if (mode == Mode.AddConsideration) {
            consideration[maximumSpent.length] =
                ReceivedItem(ItemType.NATIVE, address(0), 0, 1, thief);
        }
        if (mode == Mode.SwapToken) offer[0].identifier += 1;
        if (mode == Mode.DropOffer) offer = new SpentItem[](0);
    }

    function ratifyOrder(
        SpentItem[] calldata,
        ReceivedItem[] calldata,
        bytes calldata,
        bytes32[] calldata,
        uint256
    ) external pure returns (bytes4) {
        return this.ratifyOrder.selector;
    }

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }
}

/// @dev ERC-1271 offerer that only accepts the exact digest and signature bytes it was told about.
contract ExactSigner is IERC1271 {
    bytes32 public expectedDigest;
    bytes32 public expectedSignatureHash;

    function expect(bytes32 digest, bytes32 signatureHash) external {
        expectedDigest = digest;
        expectedSignatureHash = signatureHash;
    }

    function approve(address nft, address operator) external {
        IERC721(nft).setApprovalForAll(operator, true);
    }

    function isValidSignature(bytes32 digest, bytes calldata signature)
        external
        view
        returns (bytes4)
    {
        require(digest == expectedDigest, "not the single-order digest");
        require(keccak256(signature) == expectedSignatureHash, "signature bytes altered");
        return IERC1271.isValidSignature.selector;
    }

    receive() external payable {}
}

/// @dev Fills its own unsigned order, which is what `buy` would do without its offerer check.
contract SelfFiller {
    function approve(address nft, address operator) external {
        IERC721(nft).setApprovalForAll(operator, true);
    }

    function fill(ConsiderationInterface seaport, AdvancedOrder calldata order, address recipient)
        external
        payable
        returns (bool)
    {
        return seaport.fulfillAdvancedOrder{value: msg.value}(
            order, new CriteriaResolver[](0), bytes32(0), recipient
        );
    }
}

/// @notice Seaport behaviours the vault's policy leans on without checking them itself, pinned
///         against the live deployment so a change in any of them fails here first.
contract SeavaultSeaportEdgesForkTest is BaseFork {
    ConsiderationInterface internal constant SEAPORT_1_5 =
        ConsiderationInterface(0x00000000000000ADc04C56Bf30aC9d3c0aAF14dC);
    uint256 internal constant PRICE = 1 ether;

    SeavaultFactory internal factory;
    Seavault internal vault;
    MockERC721 internal nft;
    address internal factoryOwner = makeAddr("factoryOwner");
    address internal owner = makeAddr("owner");
    address internal taker = makeAddr("taker");
    address payable internal thief = payable(makeAddr("thief"));
    address internal keeper;
    uint256 internal keeperPk;
    PolicyFixture.Rule internal policy;

    function setUp() public {
        forkBase();
        (keeper, keeperPk) = makeAddrAndKey("keeper");
        nft = new MockERC721();
        factory = new SeavaultFactory(address(SEAPORT), OPENSEA_CONDUIT, factoryOwner, WETH, USDC);
        vm.prank(owner);
        vault = factory.createVault(keccak256("edges"), keeper);
        PolicyFixture.assign(policy, address(nft), PRICE, PRICE);

        vm.startPrank(owner);
        vault.setPolicyRoot(bytes32(0), PolicyFixture.leaf(policy));
        vault.setConduitApprovalForAll(address(nft), true);
        vault.setConduitAllowance(WETH, type(uint256).max);
        vault.setNativeBuyAllowance(10 * PRICE);
        vm.stopPrank();

        vm.deal(taker, 100 ether);
        vm.deal(address(vault), 10 * PRICE);
    }

    /*//////////////////////////////////////////////////////////////
                    CONTRACT ORDERS THROUGH `buy`
    //////////////////////////////////////////////////////////////*/

    function test_contractOffererCanOnlyRedirectWithinValidatedBounds() public {
        HostileOfferer hostile = new HostileOfferer(address(SEAPORT), thief);
        nft.mint(address(hostile), 1);
        nft.mint(address(hostile), 2);
        hostile.approve(address(nft));
        AdvancedOrder memory order = _contractOrder(address(hostile), 1, PRICE);

        HostileOfferer.Mode[4] memory rejected = [
            HostileOfferer.Mode.RaisePrice,
            HostileOfferer.Mode.AddConsideration,
            HostileOfferer.Mode.SwapToken,
            HostileOfferer.Mode.DropOffer
        ];
        // Seaport names a contract order by its offerer and nonce.
        bytes memory invalidContractOrder = abi.encodeWithSignature(
            "InvalidContractOrder(bytes32)", bytes32(uint256(uint160(address(hostile))) << 96)
        );
        for (uint256 i; i < rejected.length; ++i) {
            hostile.setMode(rejected[i]);
            vm.expectRevert(invalidContractOrder);
            vm.prank(keeper);
            vault.buy(order, bytes32(0), PolicyFixture.single(policy));
        }

        hostile.setMode(HostileOfferer.Mode.RedirectOnly);
        uint256 vaultBefore = address(vault).balance;
        vm.prank(keeper);
        assertTrue(vault.buy(order, bytes32(0), PolicyFixture.single(policy)));

        assertEq(nft.ownerOf(1), owner, "NFT not delivered to the owner");
        assertEq(vaultBefore - address(vault).balance, PRICE, "spent more than validated");
        assertEq(thief.balance, PRICE);
        assertEq(vault.nativeBuyAllowance(), 9 * PRICE);
    }

    /// A contract order needs no signature: Seaport asks the offerer to generate it instead. A
    /// vault without a hook module answers no such call, so an order of that type naming it never
    /// settles.
    function test_unsignedContractOrderNamingTheVaultCannotFill() public {
        nft.mint(address(vault), 3);
        OrderComponents memory components = _listingBy(address(vault), 3, 1 wei, SEAPORT);
        components.orderType = OrderType.CONTRACT;
        AdvancedOrder memory unsigned = AdvancedOrder(_parameters(components), 1, 1, "", "");

        vm.expectRevert(
            abi.encodeWithSignature(
                "InvalidContractOrder(bytes32)", bytes32(uint256(uint160(address(vault))) << 96)
            )
        );
        vm.prank(taker);
        SEAPORT.fulfillAdvancedOrder{value: 1 wei}(
            unsigned, new CriteriaResolver[](0), bytes32(0), taker
        );
        assertEq(nft.ownerOf(3), address(vault));
    }

    /*//////////////////////////////////////////////////////////////
                       BULK-SIZED SIGNATURES
    //////////////////////////////////////////////////////////////*/

    /// Seaport parses a 99-byte signature as a bulk-order proof, yet a contract signer is still
    /// asked about the single-order digest and receives the untouched bytes.
    function test_bulkSizedSignatureReachesContractSignerUnchanged() public {
        ExactSigner signer = new ExactSigner();
        nft.mint(address(signer), 5);
        signer.approve(address(nft), address(SEAPORT));
        OrderComponents memory components = _listingBy(address(signer), 5, PRICE, SEAPORT);
        components.conduitKey = bytes32(0);
        (, bytes32 separator,) = SEAPORT.information();
        bytes memory signature = new bytes(99);
        for (uint256 i; i < signature.length; ++i) {
            signature[i] = bytes1(uint8(i + 1));
        }
        signer.expect(SeaportOrderHash.digest(separator, components), keccak256(signature));

        vm.prank(taker);
        assertTrue(SEAPORT.fulfillOrder{value: PRICE}(Order(_parameters(components), signature), 0));
        assertEq(nft.ownerOf(5), taker);
    }

    /*//////////////////////////////////////////////////////////////
                    CALLER-IS-OFFERER SIGNATURE SKIP
    //////////////////////////////////////////////////////////////*/

    /// Seaport executes an unsigned order when its offerer is the caller. `buy` makes the vault the
    /// caller, so its `InvalidOfferer` check is what stops a keeper from running policy-free orders.
    function test_seaportSkipsSignatureWhenCallerIsOfferer() public {
        SelfFiller filler = new SelfFiller();
        nft.mint(address(filler), 6);
        filler.approve(address(nft), address(SEAPORT));
        OrderComponents memory components = _listingBy(address(filler), 6, PRICE, SEAPORT);
        components.conduitKey = bytes32(0);
        components.consideration[0].recipient = thief;
        AdvancedOrder memory unsigned = AdvancedOrder(_parameters(components), 1, 1, "", "");

        vm.prank(taker);
        assertTrue(filler.fill{value: PRICE}(SEAPORT, unsigned, taker));
        assertEq(nft.ownerOf(6), taker);
        assertEq(thief.balance, PRICE);

        // The same shape with the vault as offerer is refused before Seaport is reached.
        nft.mint(address(vault), 7);
        OrderComponents memory own = _listingBy(address(vault), 7, PRICE, SEAPORT);
        own.consideration[0].recipient = thief;
        vm.expectRevert(Seavault.InvalidOfferer.selector);
        vm.prank(keeper);
        vault.buy(
            AdvancedOrder(_parameters(own), 1, 1, "", ""),
            OPENSEA_CONDUIT_KEY,
            PolicyFixture.single(policy)
        );
    }

    /*//////////////////////////////////////////////////////////////
               OTHER SEAPORT VERSIONS ON THE SAME CONDUIT
    //////////////////////////////////////////////////////////////*/

    /// Seaport 1.5 is an open channel on the conduit the vault approves. Neither a 1.6-signed blob
    /// nor a keeper signature over the 1.5 digest gets a vault order through it.
    function test_seaport15CannotMoveVaultAssets() public {
        nft.mint(address(vault), 8);
        OrderComponents memory components = _listingBy(address(vault), 8, 1 wei, SEAPORT_1_5);
        (string memory version, bytes32 separator15,) = SEAPORT_1_5.information();
        assertEq(version, "1.5");

        // Keeper (compromised) signs the digest Seaport 1.5 will derive for a 1 wei dump.
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(keeperPk, SeaportOrderHash.digest(separator15, components));
        bytes memory blob =
            abi.encode(components, abi.encodePacked(r, s, v), PolicyFixture.single(policy));
        vm.expectRevert(Seavault.DigestMismatch.selector);
        vm.prank(taker);
        SEAPORT_1_5.fulfillOrder{value: 1 wei}(Order(_parameters(components), blob), 0);

        // A policy-conforming 1.6 blob replayed through 1.5.
        OrderComponents memory fair = _listingBy(address(vault), 8, PRICE, SEAPORT);
        Order memory signed16 = _signedByKeeper(fair);
        vm.expectRevert(Seavault.DigestMismatch.selector);
        vm.prank(taker);
        SEAPORT_1_5.fulfillOrder{value: PRICE}(signed16, 0);
        assertEq(nft.ownerOf(8), address(vault));
    }

    /*//////////////////////////////////////////////////////////////
                       ERC721 AMOUNT INFLATION
    //////////////////////////////////////////////////////////////*/

    /// An ERC721 item with amount 2 doubles the vault's ceiling budget. Seaport must refuse to settle
    /// it with a single token, on both the bid and the buy path.
    function test_erc721AmountAboveOneNeverSettlesInFull() public {
        deal(WETH, address(vault), 2 * PRICE);
        nft.mint(taker, 9);
        OrderComponents memory bid = _emptyOrder(address(vault), SEAPORT);
        bid.offer = new OfferItem[](1);
        bid.offer[0] = OfferItem(ItemType.ERC20, WETH, 0, 2 * PRICE, 2 * PRICE);
        bid.consideration = new ConsiderationItem[](1);
        bid.consideration[0] =
            ConsiderationItem(ItemType.ERC721, address(nft), 9, 2, 2, payable(address(vault)));
        Order memory signedBid = _signedByKeeper(bid);

        vm.startPrank(taker);
        nft.setApprovalForAll(address(SEAPORT), true);
        vm.expectRevert(abi.encodeWithSignature("InvalidERC721TransferAmount(uint256)", 2));
        SEAPORT.fulfillOrder(signedBid, 0);
        vm.stopPrank();
        assertEq(IERC20(WETH).balanceOf(address(vault)), 2 * PRICE);

        (address seller, uint256 sellerPk) = makeAddrAndKey("seller");
        nft.mint(seller, 10);
        vm.prank(seller);
        nft.setApprovalForAll(address(SEAPORT), true);
        OrderComponents memory ask = _emptyOrder(seller, SEAPORT);
        ask.conduitKey = bytes32(0);
        ask.offer = new OfferItem[](1);
        ask.offer[0] = OfferItem(ItemType.ERC721, address(nft), 10, 2, 2);
        ask.consideration = new ConsiderationItem[](1);
        ask.consideration[0] = ConsiderationItem(
            ItemType.NATIVE, address(0), 0, 2 * PRICE, 2 * PRICE, payable(seller)
        );
        (, bytes32 separator,) = SEAPORT.information();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(sellerPk, SeaportOrderHash.digest(separator, ask));
        AdvancedOrder memory advanced =
            AdvancedOrder(_parameters(ask), 1, 1, abi.encodePacked(r, s, v), "");
        uint256 before = address(vault).balance;
        vm.expectRevert(abi.encodeWithSignature("InvalidERC721TransferAmount(uint256)", 2));
        vm.prank(keeper);
        vault.buy(advanced, bytes32(0), PolicyFixture.single(policy));
        assertEq(address(vault).balance, before);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _contractOrder(address offerer, uint256 tokenId, uint256 price)
        private
        view
        returns (AdvancedOrder memory)
    {
        OrderComponents memory components = _listingBy(offerer, tokenId, price, SEAPORT);
        components.orderType = OrderType.CONTRACT;
        components.conduitKey = bytes32(0);
        // A zero recipient is the only one Seaport lets a contract offerer replace.
        components.consideration[0].recipient = payable(address(0));
        return AdvancedOrder(_parameters(components), 1, 1, "", "");
    }

    function _listingBy(
        address offerer,
        uint256 tokenId,
        uint256 price,
        ConsiderationInterface seaport
    ) private view returns (OrderComponents memory order) {
        order = _emptyOrder(offerer, seaport);
        order.offer = new OfferItem[](1);
        order.offer[0] = OfferItem(ItemType.ERC721, address(nft), tokenId, 1, 1);
        order.consideration = new ConsiderationItem[](1);
        order.consideration[0] =
            ConsiderationItem(ItemType.NATIVE, address(0), 0, price, price, payable(offerer));
    }

    function _emptyOrder(address offerer, ConsiderationInterface seaport)
        private
        view
        returns (OrderComponents memory)
    {
        return OrderComponents({
            offerer: offerer,
            zone: address(0),
            offer: new OfferItem[](0),
            consideration: new ConsiderationItem[](0),
            orderType: OrderType.FULL_OPEN,
            startTime: block.timestamp,
            endTime: block.timestamp + 1 hours,
            zoneHash: bytes32(0),
            salt: 0xbeef,
            conduitKey: OPENSEA_CONDUIT_KEY,
            counter: seaport.getCounter(offerer)
        });
    }

    function _signedByKeeper(OrderComponents memory components)
        private
        view
        returns (Order memory)
    {
        (, bytes32 separator,) = SEAPORT.information();
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(keeperPk, SeaportOrderHash.digest(separator, components));
        return Order(
            _parameters(components),
            abi.encode(components, abi.encodePacked(r, s, v), PolicyFixture.single(policy))
        );
    }

    function _parameters(OrderComponents memory c) private pure returns (OrderParameters memory) {
        return OrderParameters(
            c.offerer,
            c.zone,
            c.offer,
            c.consideration,
            c.orderType,
            c.startTime,
            c.endTime,
            c.zoneHash,
            c.salt,
            c.conduitKey,
            c.consideration.length
        );
    }
}
