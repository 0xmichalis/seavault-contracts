// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {SeavaultYieldOfferModule} from "../SeavaultYieldOfferModule.sol";
import {IAavePool} from "../interfaces/IAavePool.sol";
import {IV3SwapRouter} from "../interfaces/IV3SwapRouter.sol";

/// @notice Deploys the hook only where the factory has a supported wstETH-to-WETH route. USDC bids
///         settle where Aave v3 also lists the factory's USDC.
library YieldOfferModuleDeployment {
    function deploy(address seaport, address wrappedNative, address usdc)
        internal
        returns (address)
    {
        (address reserve, IV3SwapRouter router) = route(wrappedNative);
        if (reserve == address(0)) return address(0);
        return address(
            new SeavaultYieldOfferModule(
                seaport, wrappedNative, reserve, router, usdc, aavePool(usdc)
            )
        );
    }

    function aavePool(address usdc) internal view returns (IAavePool) {
        if (block.chainid == 1 && usdc == 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48) {
            return IAavePool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);
        }
        if (block.chainid == 8453 && usdc == 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913) {
            return IAavePool(0xA238Dd80C259a72e81d7e4664a9801593F98d1c5);
        }
        return IAavePool(address(0));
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
