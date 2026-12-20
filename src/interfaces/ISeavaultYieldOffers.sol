// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {ContractOffererInterface} from "seaport-types/src/interfaces/ContractOffererInterface.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";

import {ISeavaultHookModule} from "./ISeavaultHookModule.sol";

/// @notice Settlement of WETH bids from the vault's wstETH balance and of USDC bids from its Aave
///         deposit.
interface ISeavaultYieldOffers is ContractOffererInterface, ISeavaultHookModule {
    event YieldOfferFundingUpdated(uint128 maxWstethPerWeth, uint64 revision);
    event YieldOfferCancelled(bytes32 indexed digest);
    event YieldOfferFilled(
        bytes32 indexed digest, address indexed paymentToken, uint256 amount, uint256 reserveSpent
    );

    error NotVault();
    error NotSeaport();
    error YieldOfferFundingDisabled();
    error InvalidYieldOfferItems();
    error InvalidYieldOfferContext();
    error YieldOfferClosed();
    error UnsettledYieldOffer();
    error YieldReserveShortfall(uint256 requested, uint256 withdrawn);

    struct YieldOffer {
        address collection;
        ItemType itemType;
        uint256 identifier;
        uint256 quantity;
        address paymentToken;
        uint256 amount;
        uint256 startTime;
        uint256 endTime;
        uint256 salt;
        bool collectionWide;
    }

    /// @notice Sets the maximum wstETH input, in wei per 1 WETH of seller proceeds.
    /// @dev Only the owner can change the rate. Zero disables settlement of WETH bids. Changing the
    ///      rate invalidates outstanding yield offers in either payment token. The seller chooses
    ///      the block and the pool price a fill swaps at, so budget for every fill to cost the full
    ///      rate. While a rate is set, the vault's whole wstETH balance is the budget of the offers
    ///      its keeper signs.
    function setYieldOfferFunding(uint128 maxWstethPerWeth) external;

    /// @notice Canonical wstETH reserve token configured for the module.
    function yieldReserveToken() external view returns (address);

    /// @notice Aave's aToken for the factory's USDC, or zero where the module settles no USDC bids.
    /// @dev USDC bids have no switch. The vault's balance of this token is their budget: holding
    ///      it funds the offers its keeper signs, and withdrawing it stops them.
    function usdcYieldReserveToken() external view returns (address);

    /// @notice The owner's current wstETH input rate. Zero disables funding of WETH bids.
    function maxWstethPerWeth() external view returns (uint128);

    /// @notice Signatures bind to this revision, which advances on funding and ownership changes.
    function yieldFundingRevision() external view returns (uint64);

    /// @notice Whether the offer with this digest has filled or been cancelled.
    function closedYieldOffers(bytes32 digest) external view returns (bool);

    /// @notice Typed data for the keeper's authorization of a single yield offer fill.
    function YIELD_OFFER_TYPEHASH() external view returns (bytes32);

    /// @notice Digest the keeper signs under the vault's Seaport domain.
    /// @dev Binds the bid to this vault, chain, payment token, funding revision and Seaport
    ///      counter.
    function yieldOfferDigest(YieldOffer calldata offer) external view returns (bytes32);

    /// @notice Closes one yield offer. The owner or keeper can close it even while funding is off.
    function cancelYieldOffer(bytes32 digest) external;
}
