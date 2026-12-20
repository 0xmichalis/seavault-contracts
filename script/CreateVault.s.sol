// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";

/// @notice Creates a vault through the factory, owned by the broadcasting key.
/// @dev The vault lands on the same address on every chain for a given (owner, salt), so run this
///      with the same owner and salt per chain. That owner is the creating wallet: after a vault
///      is transferred, its address on the remaining chains still belongs to the creator.
///
///      Create:
///        FACTORY=0x… KEEPER=0x… VAULT_SALT=primary \
///        forge script script/CreateVault.s.sol --rpc-url base --account cold --broadcast
///
///      Look up an existing vault:
///        forge script script/CreateVault.s.sol --sig "predict(address,address,string)" \
///        0xFACTORY 0xOWNER primary --rpc-url base
contract CreateVault is Script {
    string public constant DEFAULT_SALT = "primary";

    function run() external returns (Seavault vault) {
        SeavaultFactory factory = SeavaultFactory(vm.envAddress("FACTORY"));
        address keeper = vm.envAddress("KEEPER");
        address module = vm.envOr("VAULT_MODULE", address(0));
        bytes32 salt = keccak256(bytes(vm.envOr("VAULT_SALT", string(DEFAULT_SALT))));
        address owner = msg.sender;

        console2.log("chain id       ", block.chainid);
        console2.log("owner          ", owner);
        console2.log("keeper     ", keeper);
        console2.log("hook module    ", module);
        console2.log("predicted vault", factory.predictVault(owner, salt));

        vm.startBroadcast();
        vault = module == address(0)
            ? factory.createVault(salt, keeper)
            : factory.createVault(salt, keeper, module);
        vm.stopBroadcast();

        console2.log("created vault  ", address(vault));
    }

    /// @notice Vault address for an owner and salt, whether or not it exists yet.
    function predict(address factory, address owner, string memory salt)
        public
        view
        returns (address)
    {
        return SeavaultFactory(factory).predictVault(owner, keccak256(bytes(salt)));
    }
}
