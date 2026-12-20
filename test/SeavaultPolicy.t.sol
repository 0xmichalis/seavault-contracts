// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {OfferItem, OrderComponents} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../src/Seavault.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";
import {VaultTest} from "./helpers/VaultTest.sol";

contract SeavaultPolicyTest is VaultTest {
    uint256 private constant USDC_FLOOR = 100e6;
    uint256 private constant USDC_CEILING = 110e6;

    function test_rootChangeIsAtomicWithCounterBump() public {
        bytes32 previous = vault.policyRoot();
        bytes32 next = bytes32(uint256(1));
        uint256 counterBefore = seaport.getCounter(address(vault));

        vm.expectEmit(true, false, false, false, address(vault));
        emit Seavault.PolicyRootUpdated(next);
        vm.prank(owner);
        vault.setPolicyRoot(previous, next);

        assertEq(vault.policyRoot(), next);
        assertEq(seaport.getCounter(address(vault)), counterBefore + 1);
    }

    function test_staleRootUpdateLeavesPolicyAndCounterUntouched() public {
        bytes32 active = vault.policyRoot();
        uint256 counterBefore = seaport.getCounter(address(vault));

        vm.expectRevert(
            abi.encodeWithSelector(Seavault.PolicyRootMismatch.selector, bytes32(0), active)
        );
        vm.prank(owner);
        vault.setPolicyRoot(bytes32(0), bytes32(uint256(1)));

        assertEq(vault.policyRoot(), active);
        assertEq(seaport.getCounter(address(vault)), counterBefore);
    }

    function test_sameRootDoesNotRetireOrders() public {
        bytes32 active = vault.policyRoot();
        uint256 counterBefore = seaport.getCounter(address(vault));
        vm.prank(owner);
        vault.setPolicyRoot(active, active);
        assertEq(seaport.getCounter(address(vault)), counterBefore);
    }

    function test_oldWitnessFailsAfterRootChange() public {
        OrderComponents memory order = listing(FLOOR);
        bytes32 digest = digestOf(order);
        bytes memory stale = payloadFor(order, keeperPk);
        setNftPolicy(FLOOR / 2, CEILING);

        vm.expectRevert(Seavault.InvalidCollectionWitness.selector);
        vault.isValidSignature(digest, stale);
        assertEq(validate(order), IERC1271.isValidSignature.selector);
    }

    function test_zeroRootDisablesOrdersAndLeavesCancellationAvailable() public {
        bytes32 active = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(active, bytes32(0));

        expectRevertOn(
            abi.encodeWithSelector(Seavault.InvalidCollectionWitness.selector), listing(FLOOR)
        );
        bytes32 orderHash = keccak256("order to cancel");
        bytes32 digest = vault.cancellationDigest(orderHash);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(keeperPk, digest);
        assertEq(
            vault.isValidSignature(digest, abi.encode(orderHash, abi.encodePacked(r, s, v))),
            IERC1271.isValidSignature.selector
        );
    }

    function test_witnessCannotBeUsedForAnotherCollection() public {
        Seavault.CollectionWitness[] memory witnesses = policyWitnesses(listing(FLOOR));
        OrderComponents memory order = listing(FLOOR);
        order.offer[0].token = address(edition);
        _expectWitnessRejection(order, witnesses);
    }

    function test_usdcAndNativeProofsAreCurrencySpecific() public {
        (
            Seavault.CollectionWitness[] memory nativeWitnesses,
            Seavault.CollectionWitness[] memory usdcWitnesses
        ) = _activateBothCurrencies();

        OrderComponents memory nativeOrder = listing(FLOOR);
        OrderComponents memory usdcOrder = listing(USDC_CEILING);
        usdcOrder.consideration[0] = payment(usdc, USDC_CEILING, address(vault));

        _assertValid(nativeOrder, nativeWitnesses);
        _assertValid(usdcOrder, usdcWitnesses);
        _expectWitnessRejection(nativeOrder, usdcWitnesses);
        _expectWitnessRejection(usdcOrder, nativeWitnesses);
    }

    function test_enforcesUsdcCeilingForListingsAndBids() public {
        (, Seavault.CollectionWitness[] memory witnesses) = _activateBothCurrencies();

        OrderComponents memory sale = listing(USDC_CEILING - 1);
        sale.consideration[0] = payment(usdc, USDC_CEILING - 1, address(vault));
        _expectValidationRejection(
            abi.encodeWithSelector(
                Seavault.PriceBelowFloor.selector, USDC_CEILING, USDC_CEILING - 1
            ),
            sale,
            witnesses
        );

        OrderComponents memory bid = offer(USDC_CEILING + 1);
        bid.offer[0].token = usdc;
        _expectValidationRejection(
            abi.encodeWithSelector(
                Seavault.PriceAboveCeiling.selector, USDC_CEILING, USDC_CEILING + 1
            ),
            bid,
            witnesses
        );
    }

    /// @dev A token floor is priced in its row's currency, so the USDC row carries its own.
    function test_usdcTokenFloorBindsUsdcListings() public {
        (, Seavault.CollectionWitness[] memory witnesses) =
            _activateBothCurrencies(PolicyFixture.tokenFloor(TOKEN_ID, 10 * USDC_CEILING));

        _expectValidationRejection(
            abi.encodeWithSelector(
                Seavault.PriceBelowFloor.selector, 10 * USDC_CEILING, USDC_CEILING
            ),
            _usdcListing(TOKEN_ID),
            witnesses
        );
        OrderComponents memory sale = _usdcListing(TOKEN_ID);
        sale.consideration[0] = payment(usdc, 10 * USDC_CEILING, address(vault));
        _assertValid(sale, witnesses);
        _assertValid(_usdcListing(TOKEN_ID + 1), witnesses);
    }

    /// @dev A token priced on its own in the native row needs an entry in the USDC row as well. Zero
    ///      keeps it out of USDC listings, where the collection's USDC floor would undercut it.
    function test_zeroUsdcTokenFloorKeepsTokenOutOfUsdcListings() public {
        setNftTokenFloor(TOKEN_ID, 100 * FLOOR);
        (
            Seavault.CollectionWitness[] memory nativeWitnesses,
            Seavault.CollectionWitness[] memory witnesses
        ) = _activateBothCurrencies(PolicyFixture.tokenFloor(TOKEN_ID, 0));

        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.CollectionNotListable.selector, address(nft)),
            _usdcListing(TOKEN_ID),
            witnesses
        );
        _assertValid(_usdcListing(TOKEN_ID + 1), witnesses);
        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.PriceBelowFloor.selector, 100 * FLOOR, FLOOR),
            listing(FLOOR),
            nativeWitnesses
        );
    }

    /// @dev Each row prices its own currency: a native token floor says nothing about USDC, so a
    ///      token missing from the USDC row sells there at the collection's USDC bounds.
    function test_tokenFloorBindsOnlyInItsRowsCurrency() public {
        setNftTokenFloor(TOKEN_ID, 100 * FLOOR);
        (, Seavault.CollectionWitness[] memory witnesses) = _activateBothCurrencies();

        _assertValid(_usdcListing(TOKEN_ID), witnesses);
    }

    function test_usdcBundleRejectsAnyTokenWithheldFromUsdc() public {
        (, Seavault.CollectionWitness[] memory witnesses) =
            _activateBothCurrencies(PolicyFixture.tokenFloor(TOKEN_ID + 1, 0));
        _assertValid(_usdcListing(TOKEN_ID), witnesses);

        OrderComponents memory bundle = _usdcListing(TOKEN_ID);
        OfferItem memory first = bundle.offer[0];
        bundle.offer = new OfferItem[](2);
        bundle.offer[0] = first;
        bundle.offer[1] = OfferItem(ItemType.ERC721, address(nft), TOKEN_ID + 1, 1, 1);
        bundle.consideration[0] = payment(usdc, 2 * USDC_CEILING, address(vault));
        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.CollectionNotListable.selector, address(nft)),
            bundle,
            witnesses
        );
    }

    function test_rejectsNativeAndWrappedFeesOnUsdcOrders() public {
        (, Seavault.CollectionWitness[] memory witnesses) = _activateBothCurrencies();
        OrderComponents memory sale = listing(USDC_CEILING);
        sale.consideration[0] = payment(usdc, USDC_CEILING, address(vault));
        sale.consideration = withFee(sale.consideration, address(0), 1);
        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.PaymentTokenNotAllowed.selector, address(0)),
            sale,
            witnesses
        );

        OrderComponents memory bid = offer(USDC_CEILING);
        bid.offer[0].token = usdc;
        bid.consideration = withFee(bid.consideration, address(weth), 1);
        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.PaymentTokenNotAllowed.selector, address(weth)),
            bid,
            witnesses
        );
    }

    function test_rejectsTamperedFloorSaltAndProof() public {
        OrderComponents memory order = listing(FLOOR);
        Seavault.CollectionWitness[] memory witnesses = policyWitnesses(order);
        witnesses[0].floor -= 1;
        _expectWitnessRejection(order, witnesses);

        witnesses[0].floor = FLOOR;
        bytes32 salt = witnesses[0].salt;
        witnesses[0].salt = bytes32(0);
        _expectWitnessRejection(order, witnesses);

        witnesses[0].salt = salt;
        witnesses[0].siblings[0] = bytes32(0);
        _expectWitnessRejection(order, witnesses);
    }

    /// @dev The leaf commits to the whole list of token floors, so the keeper can neither leave a
    ///      token's floor out of the witness nor change it.
    function test_rejectsWitnessWithAlteredTokenFloors() public {
        setNftTokenFloor(TOKEN_ID, 10 * FLOOR);
        setNftTokenFloor(TOKEN_ID + 1, 20 * FLOOR);
        OrderComponents memory order = listing(FLOOR);
        Seavault.CollectionWitness[] memory witnesses = policyWitnesses(order);

        witnesses[0].tokenFloors = new Seavault.TokenFloor[](0);
        _expectWitnessRejection(order, witnesses);

        witnesses[0].tokenFloors = PolicyFixture.tokenFloor(TOKEN_ID + 1, 20 * FLOOR);
        _expectWitnessRejection(order, witnesses);

        Seavault.TokenFloor[] memory tokenFloors = new Seavault.TokenFloor[](2);
        tokenFloors[0] = Seavault.TokenFloor(TOKEN_ID, FLOOR);
        tokenFloors[1] = Seavault.TokenFloor(TOKEN_ID + 1, 20 * FLOOR);
        witnesses[0].tokenFloors = tokenFloors;
        _expectWitnessRejection(order, witnesses);

        tokenFloors[0] = Seavault.TokenFloor(TOKEN_ID + 1, 20 * FLOOR);
        tokenFloors[1] = Seavault.TokenFloor(TOKEN_ID, 10 * FLOOR);
        _expectWitnessRejection(order, witnesses);

        tokenFloors[0] = Seavault.TokenFloor(TOKEN_ID, 10 * FLOOR);
        tokenFloors[1] = Seavault.TokenFloor(TOKEN_ID + 1, 20 * FLOOR);
        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.PriceBelowFloor.selector, 10 * FLOOR, FLOOR),
            order,
            witnesses
        );
    }

    /// @dev Bids and buys ignore token floors, but their row cannot be proven without them.
    function test_bidProvesItsRowWithTheTokenFloors() public {
        setNftTokenFloor(TOKEN_ID, 10 * FLOOR);
        OrderComponents memory bid = offer(CEILING);
        Seavault.CollectionWitness[] memory witnesses = policyWitnesses(bid);
        _assertValid(bid, witnesses);

        witnesses[0].tokenFloors = new Seavault.TokenFloor[](0);
        _expectWitnessRejection(bid, witnesses);
    }

    /// @dev The owner's snapshot lists a token once. If it does not, the first entry binds.
    function test_firstTokenFloorEntryWins() public {
        nftPolicy.tokenFloors.push(Seavault.TokenFloor(TOKEN_ID, 10 * FLOOR));
        nftPolicy.tokenFloors.push(Seavault.TokenFloor(TOKEN_ID, FLOOR));
        setNftPolicy(FLOOR, CEILING);

        expectRevertOn(
            abi.encodeWithSelector(Seavault.PriceBelowFloor.selector, 10 * FLOOR, FLOOR),
            listing(FLOOR)
        );
        assertEq(validate(listing(10 * FLOOR)), IERC1271.isValidSignature.selector);
    }

    /// @dev Every order of a collection carries its row's token floors, so their number is capped.
    function test_rejectsMoreTokenFloorsThanTheCap() public {
        for (uint256 i; i < 64; ++i) {
            nftPolicy.tokenFloors.push(Seavault.TokenFloor(1000 + i, FLOOR));
        }
        setNftPolicy(FLOOR, CEILING);
        assertEq(validate(listing(FLOOR)), IERC1271.isValidSignature.selector);

        nftPolicy.tokenFloors.push(Seavault.TokenFloor(2000, FLOOR));
        setNftPolicy(FLOOR, CEILING);
        expectRevertOn(
            abi.encodeWithSelector(Seavault.InvalidCollectionWitness.selector), listing(FLOOR)
        );
    }

    function test_requiresSortedDistinctWitnesses() public {
        OrderComponents memory order = listing(2 * FLOOR);
        OfferItem memory first = order.offer[0];
        order.offer = new OfferItem[](2);
        order.offer[0] = first;
        order.offer[1] = OfferItem(ItemType.ERC1155, address(edition), EDITION_ID, 1, 1);

        Seavault.CollectionWitness[] memory witnesses = policyWitnesses(order);
        _assertValid(order, witnesses);

        Seavault.CollectionWitness memory earlier = witnesses[0];
        witnesses[0] = witnesses[1];
        witnesses[1] = earlier;
        _expectWitnessRejection(order, witnesses);

        witnesses[0] = earlier;
        _expectWitnessRejection(order, witnesses);
    }

    function test_acceptsDepthTenAndRejectsDepthEleven() public {
        OrderComponents memory order = listing(FLOOR);
        Seavault.CollectionWitness[] memory witnesses = PolicyFixture.single(nftPolicy);
        witnesses[0].siblings = new bytes32[](10);
        _activateWitness(witnesses[0]);
        _assertValid(order, witnesses);

        witnesses[0].siblings = new bytes32[](11);
        _activateWitness(witnesses[0]);
        _expectWitnessRejection(order, witnesses);
    }

    /// @dev Rows of `(collection, floor, ceiling, token floors)`, each salted with its collection:
    ///      `(0x1111, 2 ether, 1 ether, [(1, 3 ether), (2, 0)])`, `(0x2222, 0, 4 ether, [])` and
    ///      `(0x3333, 7 ether, 6 ether, [(42, 9 ether)])`. The third leaf advances one level without
    ///      a sibling.
    function test_verifiesPortableSnapshotVector() public {
        bytes32 active = vault.policyRoot();
        bytes32 root = 0xaf0bf797c89de891306794d290e3bcfa62358fb665f9a04a13a68eec198b38be;
        vm.prank(owner);
        vault.setPolicyRoot(active, root);

        PolicyFixture.Rule memory third = PolicyFixture.bounds(address(0x3333), 7 ether, 6 ether);
        third.tokenFloors = PolicyFixture.tokenFloor(TOKEN_ID, 9 ether);
        Seavault.CollectionWitness[] memory witnesses = PolicyFixture.single(third);
        witnesses[0].siblings = new bytes32[](1);
        witnesses[0].siblings[0] =
        0x93228f0ce47ee138ff73b3f3fb4ead67dfb93ae6acd2bf27e68c1e891f4fff70;

        OrderComponents memory order = listing(9 ether);
        order.offer[0].token = address(0x3333);
        _assertValid(order, witnesses);

        OrderComponents memory otherToken = listing(7 ether);
        otherToken.offer[0].token = address(0x3333);
        otherToken.offer[0].identifierOrCriteria = TOKEN_ID + 1;
        _assertValid(otherToken, witnesses);
    }

    function _activateWitness(Seavault.CollectionWitness memory witness) private {
        bytes32 root = PolicyFixture.leaf(nftPolicy);
        for (uint256 i; i < witness.siblings.length; ++i) {
            root = Hashes.commutativeKeccak256(root, witness.siblings[i]);
        }
        bytes32 active = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(active, root);
    }

    function _activateBothCurrencies()
        private
        returns (
            Seavault.CollectionWitness[] memory nativeWitnesses,
            Seavault.CollectionWitness[] memory usdcWitnesses
        )
    {
        return _activateBothCurrencies(new Seavault.TokenFloor[](0));
    }

    function _activateBothCurrencies(Seavault.TokenFloor[] memory usdcTokenFloors)
        private
        returns (
            Seavault.CollectionWitness[] memory nativeWitnesses,
            Seavault.CollectionWitness[] memory usdcWitnesses
        )
    {
        PolicyFixture.Rule memory usdcRule =
            PolicyFixture.bounds(address(nft), USDC_FLOOR, USDC_CEILING);
        usdcRule.tokenFloors = usdcTokenFloors;
        bytes32 nativeLeaf = PolicyFixture.leaf(nftPolicy);
        bytes32 usdcLeaf = PolicyFixture.usdcLeaf(usdcRule);
        bytes32 previous = vault.policyRoot();
        vm.prank(owner);
        vault.setPolicyRoot(previous, Hashes.commutativeKeccak256(nativeLeaf, usdcLeaf));
        return (
            PolicyFixture.withSibling(nftPolicy, usdcLeaf),
            PolicyFixture.withSibling(usdcRule, nativeLeaf)
        );
    }

    function _usdcListing(uint256 tokenId) private view returns (OrderComponents memory order) {
        order = listing(USDC_CEILING);
        order.offer[0].identifierOrCriteria = tokenId;
        order.consideration[0] = payment(usdc, USDC_CEILING, address(vault));
    }

    function _assertValid(
        OrderComponents memory order,
        Seavault.CollectionWitness[] memory witnesses
    ) private view {
        assertEq(
            vault.isValidSignature(
                digestOf(order), abi.encode(order, signatureFor(order, keeperPk), witnesses)
            ),
            IERC1271.isValidSignature.selector
        );
    }

    function _expectWitnessRejection(
        OrderComponents memory order,
        Seavault.CollectionWitness[] memory witnesses
    ) private {
        _expectValidationRejection(
            abi.encodeWithSelector(Seavault.InvalidCollectionWitness.selector), order, witnesses
        );
    }

    function _expectValidationRejection(
        bytes memory reason,
        OrderComponents memory order,
        Seavault.CollectionWitness[] memory witnesses
    ) private {
        bytes32 digest = digestOf(order);
        bytes memory payload = abi.encode(order, signatureFor(order, keeperPk), witnesses);
        vm.expectRevert(reason);
        vault.isValidSignature(digest, payload);
    }
}
