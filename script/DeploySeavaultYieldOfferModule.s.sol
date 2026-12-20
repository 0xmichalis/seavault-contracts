// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {YieldOfferModuleDeployment} from "../src/libraries/YieldOfferModuleDeployment.sol";

/// @notice Deploys the yield offer module using the factory's Seaport, wrapped native token and
///         USDC.
contract DeploySeavaultYieldOfferModule is Script {
    error UnsupportedYieldOfferRoute();

    function run() external returns (address module) {
        SeavaultFactory factory = SeavaultFactory(vm.envAddress("FACTORY"));
        address seaport = factory.seaport();
        address wNative = factory.wNative();
        address usdc = factory.usdc();

        vm.broadcast();
        module = YieldOfferModuleDeployment.deploy(seaport, wNative, usdc);
        if (module == address(0)) revert UnsupportedYieldOfferRoute();

        console2.log("yield offer module", module);
    }
}
