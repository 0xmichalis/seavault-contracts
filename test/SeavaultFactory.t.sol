// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Test} from "forge-std/Test.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {SeavaultYieldOfferModule} from "../src/SeavaultYieldOfferModule.sol";
import {IAavePool} from "../src/interfaces/IAavePool.sol";
import {IV3SwapRouter} from "../src/interfaces/IV3SwapRouter.sol";
import {MockSeaport} from "./mocks/MockSeaport.sol";

/// @notice What the factory carries besides its registry. Creating a vault needs CreateX, so that
///         is covered on a fork.
contract SeavaultFactoryTest is Test {
    function test_deploysSharedImplementationWithFactoryWiring() public {
        address seaport = address(new MockSeaport());
        address conduit = makeAddr("conduit");
        address wNative = makeAddr("wNative");
        address usdc = makeAddr("usdc");
        SeavaultFactory factory =
            new SeavaultFactory(seaport, conduit, makeAddr("owner"), wNative, usdc);

        Seavault implementation = factory.vaultImplementation();
        assertEq(address(implementation.seaport()), seaport);
        assertEq(implementation.conduit(), conduit);
        assertEq(address(implementation.factory()), address(factory));
        assertEq(implementation.owner(), address(implementation));
        assertEq(implementation.hookModule(), address(0));
        assertTrue(implementation.paymentTokenAllowed(wNative));
        assertTrue(implementation.paymentTokenAllowed(usdc));
        assertLe(address(implementation).code.length, 24_576);
    }

    function test_rejectsInvalidPaymentTokens() public {
        address seaport = makeAddr("seaport");
        address conduit = makeAddr("conduit");
        address owner = makeAddr("owner");
        address usdc = makeAddr("usdc");

        vm.expectRevert(SeavaultFactory.ZeroAddress.selector);
        new SeavaultFactory(seaport, conduit, owner, address(0), usdc);

        vm.expectRevert(
            abi.encodeWithSelector(SeavaultFactory.DuplicatePaymentToken.selector, usdc)
        );
        new SeavaultFactory(seaport, conduit, owner, usdc, usdc);
    }

    function test_onlyFactoryOwnerManagesCompatibleModules() public {
        address seaport = address(new MockSeaport());
        address owner = makeAddr("owner");
        address wNative = makeAddr("wNative");
        SeavaultFactory factory =
            new SeavaultFactory(seaport, makeAddr("conduit"), owner, wNative, address(0));
        address module = address(
            new SeavaultYieldOfferModule(
                seaport,
                wNative,
                makeAddr("reserve"),
                IV3SwapRouter(makeAddr("router")),
                address(0),
                IAavePool(address(0))
            )
        );

        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this))
        );
        factory.setModuleAllowed(module, true);

        vm.startPrank(owner);
        vm.expectRevert(SeavaultFactory.ZeroAddress.selector);
        factory.setModuleAllowed(address(0), true);
        vm.expectRevert(abi.encodeWithSelector(SeavaultFactory.InvalidModule.selector, owner));
        factory.setModuleAllowed(owner, true);
        vm.expectRevert(abi.encodeWithSelector(SeavaultFactory.InvalidModule.selector, seaport));
        factory.setModuleAllowed(seaport, true);

        vm.expectEmit(true, false, false, true, address(factory));
        emit SeavaultFactory.ModuleAllowanceUpdated(module, module.codehash);
        factory.setModuleAllowed(module, true);
        vm.stopPrank();
        assertEq(factory.allowedModuleCodeHash(module), module.codehash);

        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this))
        );
        factory.setModuleAllowed(module, false);
        assertEq(factory.allowedModuleCodeHash(module), module.codehash);

        vm.expectEmit(true, false, false, true, address(factory));
        emit SeavaultFactory.ModuleAllowanceUpdated(module, bytes32(0));
        vm.prank(owner);
        factory.setModuleAllowed(module, false);
        assertEq(factory.allowedModuleCodeHash(module), bytes32(0));
    }
}
