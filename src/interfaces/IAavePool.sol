// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

/// @notice The part of Aave v3's Pool that the yield offer module calls.
interface IAavePool {
    /// @dev Burns the caller's aTokens and pays `to` in `asset`. The maximum `amount` withdraws
    ///      the caller's whole balance.
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    /// @dev Zero for an asset the pool does not list.
    function getReserveAToken(address asset) external view returns (address);
}
