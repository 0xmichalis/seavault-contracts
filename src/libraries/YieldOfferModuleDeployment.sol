// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SeavaultYieldOfferModule} from "../SeavaultYieldOfferModule.sol";
import {IV3SwapRouter} from "../interfaces/IV3SwapRouter.sol";

/// @notice Deploys the hook only where the factory has a supported wstETH-to-WETH route.
library YieldOfferModuleDeployment {
    function deploy(address seaport, address wrappedNative) internal returns (address) {
        (address reserve, IV3SwapRouter router) = route(wrappedNative);
        if (reserve == address(0)) return address(0);
        return address(new SeavaultYieldOfferModule(seaport, wrappedNative, reserve, router));
    }

    function route(address wrappedNative) internal view returns (address, IV3SwapRouter) {
        if (block.chainid == 1 && wrappedNative == 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2) {
            return (
                0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0,
                IV3SwapRouter(0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45)
            );
        }
        if (block.chainid == 8453 && wrappedNative == 0x4200000000000000000000000000000000000006) {
            return (
                0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452,
                IV3SwapRouter(0x2626664c2603336E57B271c5C0b26F421741e481)
            );
        }
        return (address(0), IV3SwapRouter(address(0)));
    }
}
