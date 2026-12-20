// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

/// @notice Keeps current and incoming vault ownership discoverable by wallet address.
/// @custom:security-contact security@kazani.ch
interface IVaultOwnershipRegistry {
    /// @notice Called by a registered vault after its owner or pending owner changes.
    function syncVaultOwnership(address previousOwner, address previousPendingOwner) external;
}
