// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {OfferItem, OrderComponents} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {Seavault} from "../../src/Seavault.sol";

/// @notice Builds the roots and witnesses used by fixtures with one or two collections.
library PolicyFixture {
    struct Rule {
        address collection;
        uint256 floor;
        uint256 ceiling;
        Seavault.TokenFloor[] tokenFloors;
    }

    /// @dev A rule with collection bounds and no token floors.
    function bounds(address collection, uint256 floor, uint256 ceiling)
        internal
        pure
        returns (Rule memory made)
    {
        made.collection = collection;
        made.floor = floor;
        made.ceiling = ceiling;
    }

    /// @dev Stored rules are filled field by field: the compiler cannot copy token floors from
    ///      memory to storage.
    function assign(Rule storage stored, address collection, uint256 floor, uint256 ceiling)
        internal
    {
        stored.collection = collection;
        stored.floor = floor;
        stored.ceiling = ceiling;
    }

    /// @dev Replaces the token's entry, or appends one.
    function setTokenFloor(Rule storage stored, uint256 tokenId, uint256 floorPerUnit) internal {
        Seavault.TokenFloor[] storage tokenFloors = stored.tokenFloors;
        for (uint256 i; i < tokenFloors.length; ++i) {
            if (tokenFloors[i].tokenId == tokenId) {
                tokenFloors[i].floorPerUnit = floorPerUnit;
                return;
            }
        }
        tokenFloors.push(Seavault.TokenFloor(tokenId, floorPerUnit));
    }

    /// @dev The one-entry list for a memory rule.
    function tokenFloor(uint256 tokenId, uint256 floorPerUnit)
        internal
        pure
        returns (Seavault.TokenFloor[] memory tokenFloors)
    {
        tokenFloors = new Seavault.TokenFloor[](1);
        tokenFloors[0] = Seavault.TokenFloor(tokenId, floorPerUnit);
    }

    /// @dev Deterministic for test vectors. A real keeper generates unpredictable salts.
    function _salt(Rule memory rule) private pure returns (bytes32) {
        return bytes32(uint256(uint160(rule.collection)));
    }

    function leaf(Rule memory rule) internal pure returns (bytes32) {
        return keccak256(abi.encode(_leafPreimage(rule)));
    }

    function usdcLeaf(Rule memory rule) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(_leafPreimage(rule), hex"01"));
    }

    function _leafPreimage(Rule memory rule) private pure returns (bytes32) {
        return keccak256(
            abi.encode(rule.collection, rule.floor, rule.ceiling, _salt(rule), rule.tokenFloors)
        );
    }

    function root(Rule memory first, Rule memory second) internal pure returns (bytes32) {
        return second.collection == address(0)
            ? leaf(first)
            : Hashes.commutativeKeccak256(leaf(first), leaf(second));
    }

    function single(Rule memory rule) internal pure returns (Seavault.CollectionWitness[] memory) {
        Rule memory absent;
        return _witnesses(rule, absent, true, false);
    }

    function withSibling(Rule memory rule, bytes32 sibling)
        internal
        pure
        returns (Seavault.CollectionWitness[] memory witnesses)
    {
        witnesses = single(rule);
        witnesses[0].siblings = new bytes32[](1);
        witnesses[0].siblings[0] = sibling;
    }

    function forOrder(Rule memory first, Rule memory second, OrderComponents memory order)
        internal
        pure
        returns (Seavault.CollectionWitness[] memory)
    {
        if (order.offer.length == 0 || order.offer[0].itemType != ItemType.ERC20) {
            return forOfferItems(first, second, order.offer);
        }

        bool usesFirst;
        bool usesSecond;
        for (uint256 i; i < order.consideration.length; ++i) {
            if (order.consideration[i].itemType < ItemType.ERC721) continue;
            address collection = order.consideration[i].token;
            if (collection == first.collection) usesFirst = true;
            if (collection == second.collection) usesSecond = true;
        }
        return _witnesses(first, second, usesFirst, usesSecond);
    }

    function forOfferItems(Rule memory first, Rule memory second, OfferItem[] memory items)
        internal
        pure
        returns (Seavault.CollectionWitness[] memory)
    {
        bool usesFirst;
        bool usesSecond;
        for (uint256 i; i < items.length; ++i) {
            if (items[i].token == first.collection) usesFirst = true;
            if (items[i].token == second.collection && second.collection != address(0)) {
                usesSecond = true;
            }
        }
        return _witnesses(first, second, usesFirst, usesSecond);
    }

    function _witnesses(Rule memory first, Rule memory second, bool usesFirst, bool usesSecond)
        private
        pure
        returns (Seavault.CollectionWitness[] memory witnesses)
    {
        witnesses = new Seavault.CollectionWitness[]((usesFirst ? 1 : 0) + (usesSecond ? 1 : 0));
        if (usesFirst) witnesses[0] = _witness(first, second);
        if (usesSecond) {
            if (usesFirst && first.collection > second.collection) {
                witnesses[1] = witnesses[0];
                witnesses[0] = _witness(second, first);
            } else {
                witnesses[usesFirst ? 1 : 0] = _witness(second, first);
            }
        }
    }

    function _witness(Rule memory rule, Rule memory other)
        private
        pure
        returns (Seavault.CollectionWitness memory)
    {
        bytes32[] memory siblings = new bytes32[](other.collection == address(0) ? 0 : 1);
        if (siblings.length != 0) siblings[0] = leaf(other);
        return Seavault.CollectionWitness(
            rule.collection, rule.floor, rule.ceiling, _salt(rule), rule.tokenFloors, siblings
        );
    }
}
