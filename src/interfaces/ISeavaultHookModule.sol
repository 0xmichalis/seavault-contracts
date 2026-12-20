// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

/// @notice Lifecycle interface advertised via ERC-165 by a Seavault hook module.
interface ISeavaultHookModule {
    /// @notice Clears owner-specific permissions when the vault changes owner.
    /// @dev Runs in the vault's context with the vault itself as the caller.
    function onVaultOwnershipChanged() external;
}
