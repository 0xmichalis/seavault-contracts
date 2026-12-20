// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

/// @notice Creation code for a fixed-target Seavault clone.
library SeavaultClone {
    uint8 private constant RUNTIME_LENGTH = 52;
    uint8 private constant MODULE_LENGTH = 20;

    function initCode(address implementation, address module)
        internal
        pure
        returns (bytes memory code)
    {
        bool hasModule = module != address(0);
        uint8 runtimeLength = hasModule ? RUNTIME_LENGTH + MODULE_LENGTH : RUNTIME_LENGTH;
        // The first 10 bytes copy and return the runtime, including any module address after STOP.
        // Empty calldata jumps to 0x32 and stops, preserving the 2,300-gas ETH receive path even
        // with a cold target. Other calls use the ERC-1167 runtime with its success jump at 0x30.
        // It delegates in the vault's context and returns or reverts with the implementation output.
        code = abi.encodePacked(
            hex"3d60",
            runtimeLength,
            hex"80600a3d3981f3",
            hex"3615603257",
            hex"363d3d373d3d3d363d73",
            implementation,
            hex"5af43d82803e903d91603057fd5bf3",
            hex"5b00"
        );
        if (hasModule) return abi.encodePacked(code, module);
    }

    /// @dev Implementation calls run in the clone's context and can read its immutable code suffix.
    function moduleAddress() internal view returns (address module) {
        if (address(this).code.length != RUNTIME_LENGTH + MODULE_LENGTH) return address(0);
        assembly ("memory-safe") {
            extcodecopy(address(), 0, RUNTIME_LENGTH, MODULE_LENGTH)
            module := shr(96, mload(0))
        }
    }
}
