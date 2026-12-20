// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

/// @notice The part of Aave v3's Pool the fork tests use to give a vault a deposit.
interface IAaveSupply {
    error NotEnoughAvailableUserBalance();

    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
}
