// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ContractOffererInterface} from "seaport-types/src/interfaces/ContractOffererInterface.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";

import {ISeavaultHookModule} from "./ISeavaultHookModule.sol";

/// @notice Opt-in settlement of WETH bids from the vault's wstETH balance.
interface ISeavaultYieldOffers is ContractOffererInterface, ISeavaultHookModule {
    event YieldOfferFundingUpdated(uint128 maxWstethPerWeth, uint64 revision);
    event YieldOfferAllowanceUpdated(uint256 allowance);
    event YieldOfferCancelled(bytes32 indexed digest);
    event YieldOfferFilled(bytes32 indexed digest, uint256 wethAmount, uint256 wstethSpent);

    error NotVault();
    error NotSeaport();
    error YieldOfferFundingDisabled();
    error InvalidYieldOfferItems();
    error InvalidYieldOfferContext();
    error YieldOfferClosed();
    error UnsettledYieldOffer();
    error YieldOfferAllowanceExceeded(uint256 allowance, uint256 spent);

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
    ///      invalidates outstanding yield offers. The seller chooses the block and the pool price a
    ///      fill swaps at, so budget for every fill to cost the full rate.
    function setYieldOfferFunding(uint128 maxWstethPerWeth) external;

    /// @notice Sets how much wstETH yield offers may still spend. Keep it finite: it is the hard
    ///         cap on what a compromised keeper can spend from the reserve.
    /// @dev Only the owner can change it. Every fill draws it down by the wstETH it swaps, and an
    ///      ownership transfer clears it.
    function setYieldOfferAllowance(uint256 allowance) external;

    /// @notice Canonical wstETH reserve token configured for the module.
    function yieldReserveToken() external view returns (address);

    /// @notice The owner's current wstETH input rate. Zero disables funding.
    function maxWstethPerWeth() external view returns (uint128);

    /// @notice wstETH that yield offers may still spend.
    function yieldOfferAllowance() external view returns (uint256);

    /// @notice Signatures bind to this revision, which advances on funding and ownership changes.
    function yieldFundingRevision() external view returns (uint64);

    /// @notice Whether the offer with this digest has filled or been cancelled.
    function closedYieldOffers(bytes32 digest) external view returns (bool);

    /// @notice Typed data for the keeper's authorization of a single yield offer fill.
    function YIELD_OFFER_TYPEHASH() external view returns (bytes32);

    /// @notice Digest the keeper signs under the vault's Seaport domain.
    /// @dev Binds the bid to this vault, chain, funding revision and Seaport counter.
    function yieldOfferDigest(YieldOffer calldata offer) external view returns (bytes32);

    /// @notice Closes one yield offer. The owner or keeper can close it even while funding is off.
    function cancelYieldOffer(bytes32 digest) external;
}
