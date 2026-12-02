// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ContractOffererInterface} from "seaport-types/src/interfaces/ContractOffererInterface.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";

/// @notice Opt-in settlement of WETH bids from the vault's wstETH balance.
interface ISeavaultYieldOffers is ContractOffererInterface {
    struct YieldOffer {
        address collection;
        ItemType itemType;
        uint256 identifier;
        uint256 quantity;
        uint256 wethAmount;
        uint256 startTime;
        uint256 endTime;
        uint256 salt;
        bool collectionWide;
    }

    /// @notice Sets the maximum wstETH input, in wei per 1 WETH of seller proceeds.
    /// @dev Only the owner can change the rate. Zero disables settlement. Changing the rate
    ///      invalidates outstanding yield offers.
    function setYieldOfferFunding(uint128 maxWstethPerWeth) external;

    /// @notice Digest the keeper signs under the vault's Seaport domain.
    /// @dev Binds the bid to this vault, chain, funding revision and Seaport counter.
    function yieldOfferDigest(YieldOffer calldata offer) external view returns (bytes32);

    /// @notice Closes one yield offer. The owner or keeper can close it even while funding is off.
    function cancelYieldOffer(bytes32 digest) external;
}
