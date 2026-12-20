// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {Seavault} from "../src/Seavault.sol";
import {SeavaultFactory} from "../src/SeavaultFactory.sol";
import {SeavaultYieldOfferModule} from "../src/SeavaultYieldOfferModule.sol";
import {IAavePool} from "../src/interfaces/IAavePool.sol";
import {ISeavaultYieldOffers} from "../src/interfaces/ISeavaultYieldOffers.sol";
import {IV3SwapRouter} from "../src/interfaces/IV3SwapRouter.sol";
import {BaseFork} from "./helpers/BaseFork.sol";
import {PolicyFixture} from "./helpers/PolicyFixture.sol";

/// @notice Self-service deployment and the owner registry. Runs against the real CreateX factory,
///         which is what gives every vault the same address on every chain.
contract SeavaultFactoryForkTest is BaseFork {
    bytes32 internal constant SALT = keccak256("primary");

    SeavaultFactory internal factory;
    address internal factoryOwner = makeAddr("factoryOwner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal aliceKeeper = makeAddr("aliceKeeper");
    address internal bobKeeper = makeAddr("bobKeeper");

    function setUp() public {
        forkBase();
        factory = new SeavaultFactory(address(SEAPORT), OPENSEA_CONDUIT, factoryOwner, WETH, USDC);
    }

    function test_createsVaultOwnedByCaller() public {
        address predicted = factory.predictVault(alice, SALT);

        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);

        assertEq(address(vault), predicted);
        assertEq(vault.owner(), alice);
        assertEq(vault.keeper(), aliceKeeper);
        assertEq(address(vault.seaport()), address(SEAPORT));
        assertEq(vault.conduit(), OPENSEA_CONDUIT);
        assertEq(address(vault.factory()), address(factory));
        assertEq(vault.hookModule(), address(0));
        assertEq(factory.wNative(), WETH);
        assertEq(factory.usdc(), USDC);
        assertTrue(vault.paymentTokenAllowed(WETH));
        assertTrue(vault.paymentTokenAllowed(USDC));
    }

    function test_registersVaultForLookup() public {
        vm.expectEmit(true, true, true, true);
        emit SeavaultFactory.VaultCreated(
            alice, factory.predictVault(alice, SALT), SALT, aliceKeeper
        );
        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);

        assertEq(factory.vaultOf(alice, SALT), address(vault));
        assertTrue(factory.isVault(address(vault)));
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(vault)));
    }

    function test_ownerCanCreateSeveralVaults() public {
        bytes32 secondSalt = keccak256("secondary");
        vm.startPrank(alice);
        Seavault first = factory.createVault(SALT, aliceKeeper);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        Seavault second = factory.createVault(secondSalt, bobKeeper);
        vm.stopPrank();

        vm.prank(bob);
        Seavault bobsVault = factory.createVault(SALT, bobKeeper);

        assertEq(address(second), factory.predictVault(alice, secondSalt));
        assertEq(factory.vaultOf(alice, secondSalt), address(second));
        assertTrue(factory.isVault(address(second)));
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _two(address(first), address(second)));
        assertEq(factory.ownedVaultsOf(bob, 0, 100), _one(address(bobsVault)));
        assertEq(second.owner(), alice);
        // Each vault keeps its own keeper and its own paid time.
        assertEq(first.keeper(), aliceKeeper);
        assertEq(second.keeper(), bobKeeper);
        assertEq(factory.paidThrough(address(second)), factory.paidThrough(address(first)) + 1 days);
    }

    function test_firstNativeDepositCreatesAndFundsVaultInOneTransaction() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        Seavault vault = factory.createVault{value: 1 ether}(SALT, aliceKeeper);

        assertEq(address(vault).balance, 1 ether);
        assertEq(address(factory).balance, 0);
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(vault)));
    }

    function test_clonesShareCodeAndKeepIndependentState() public {
        vm.prank(alice);
        Seavault alicesVault = factory.createVault(SALT, aliceKeeper);
        vm.prank(bob);
        Seavault bobsVault = factory.createVault(SALT, bobKeeper);

        assertEq(address(alicesVault).code.length, 52);
        assertEq(address(alicesVault).codehash, address(bobsVault).codehash);
        vm.prank(alice);
        alicesVault.setKeeper(makeAddr("replacementKeeper"));
        assertEq(bobsVault.owner(), bob);
        assertEq(bobsVault.keeper(), bobKeeper);
        assertEq(factory.vaultImplementation().keeper(), address(0));
    }

    function test_vaultCreatorsChooseIndependentModulesAtPredictedAddresses() public {
        address aliceReserve = makeAddr("aliceReserve");
        address bobReserve = makeAddr("bobReserve");
        address aliceModule = _newHookModule(aliceReserve);
        address bobModule = _newHookModule(bobReserve);
        vm.startPrank(factoryOwner);
        factory.setModuleAllowed(aliceModule, true);
        factory.setModuleAllowed(bobModule, true);
        vm.stopPrank();

        vm.prank(alice);
        Seavault alicesVault = factory.createVault(SALT, aliceKeeper, aliceModule);
        vm.prank(bob);
        Seavault bobsVault = factory.createVault(SALT, bobKeeper, bobModule);

        assertEq(address(alicesVault), factory.predictVault(alice, SALT));
        assertEq(address(bobsVault), factory.predictVault(bob, SALT));
        assertEq(alicesVault.hookModule(), aliceModule);
        assertEq(bobsVault.hookModule(), bobModule);
        assertEq(ISeavaultYieldOffers(address(alicesVault)).yieldReserveToken(), aliceReserve);
        assertEq(ISeavaultYieldOffers(address(bobsVault)).yieldReserveToken(), bobReserve);

        vm.prank(factoryOwner);
        factory.setModuleAllowed(aliceModule, false);
        assertEq(alicesVault.hookModule(), aliceModule);
        assertEq(ISeavaultYieldOffers(address(alicesVault)).yieldReserveToken(), aliceReserve);
    }

    function test_rejectsUnapprovedChangedAndRemovedModulesBeforeDeploying() public {
        address module = _newHookModule(makeAddr("reserve"));
        bytes memory originalCode = module.code;
        address predicted = factory.predictVault(alice, SALT);
        bytes memory errorData =
            abi.encodeWithSelector(SeavaultFactory.ModuleNotAllowed.selector, module);

        vm.prank(alice);
        vm.expectRevert(errorData);
        factory.createVault(SALT, aliceKeeper, module);
        vm.prank(factoryOwner);
        factory.setModuleAllowed(module, true);

        vm.etch(module, hex"00");
        vm.prank(alice);
        vm.expectRevert(errorData);
        factory.createVault(SALT, aliceKeeper, module);
        vm.etch(module, originalCode);
        vm.prank(factoryOwner);
        factory.setModuleAllowed(module, false);

        vm.prank(alice);
        vm.expectRevert(errorData);
        factory.createVault(SALT, aliceKeeper, module);
        assertEq(predicted.code.length, 0);
        assertEq(factory.vaultOf(alice, SALT), address(0));

        vm.prank(factoryOwner);
        factory.setModuleAllowed(module, true);
        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper, module);
        assertEq(address(vault), predicted);
        assertEq(vault.hookModule(), module);
    }

    function _newHookModule(address reserve) private returns (address) {
        return address(
            new SeavaultYieldOfferModule(
                address(SEAPORT),
                WETH,
                reserve,
                IV3SwapRouter(makeAddr("router")),
                address(0),
                IAavePool(address(0))
            )
        );
    }

    function test_discoversCurrentAndPendingOwnersAfterTransfers() public {
        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);

        vm.prank(alice);
        vault.transferOwnership(bob);
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(vault)));
        assertEq(factory.ownedVaultsOf(bob, 0, 100).length, 0);
        assertEq(factory.pendingVaultsOf(bob, 0, 100), _one(address(vault)));

        vm.prank(bob);
        vault.acceptOwnership();
        assertEq(factory.ownedVaultsOf(alice, 0, 100).length, 0);
        assertEq(factory.ownedVaultsOf(bob, 0, 100), _one(address(vault)));
        assertEq(factory.pendingVaultsOf(bob, 0, 100).length, 0);
        assertEq(factory.vaultOf(alice, SALT), address(vault));
        assertEq(vault.keeper(), aliceKeeper);
    }

    function test_replacingAndCancellingPendingTransfersUpdatesDiscovery() public {
        vm.startPrank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);
        vault.transferOwnership(bob);
        vault.transferOwnership(factoryOwner);
        assertEq(factory.pendingVaultsOf(bob, 0, 100).length, 0);
        assertEq(factory.pendingVaultsOf(factoryOwner, 0, 100), _one(address(vault)));
        vault.transferOwnership(address(0));
        vm.stopPrank();
        assertEq(factory.pendingVaultsOf(factoryOwner, 0, 100).length, 0);
        assertEq(factory.pendingVaultsOf(address(0), 0, 100).length, 0);
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(vault)));
    }

    function test_ownerLookupFollowsRepeatedAndSelfTransfers() public {
        vm.startPrank(alice);
        Seavault first = factory.createVault(SALT, aliceKeeper);
        first.transferOwnership(bob);
        vm.stopPrank();
        vm.startPrank(bob);
        first.acceptOwnership();
        first.transferOwnership(alice);
        vm.stopPrank();
        vm.prank(alice);
        first.acceptOwnership();

        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(first)));
        assertEq(factory.ownedVaultsOf(bob, 0, 100).length, 0);
        assertEq(factory.pendingVaultsOf(alice, 0, 100).length, 0);
        vm.prank(alice);
        first.transferOwnership(alice);
        vm.prank(alice);
        first.acceptOwnership();
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(first)));
    }

    function test_ownerCanAcceptAnotherVaultWhileOwningOne() public {
        vm.prank(alice);
        Seavault incoming = factory.createVault(SALT, aliceKeeper);
        vm.prank(alice);
        incoming.transferOwnership(bob);
        vm.prank(bob);
        Seavault existing = factory.createVault(SALT, bobKeeper);

        vm.prank(bob);
        incoming.acceptOwnership();
        assertEq(incoming.owner(), bob);
        assertEq(incoming.pendingOwner(), address(0));
        assertEq(factory.ownedVaultsOf(alice, 0, 100).length, 0);
        assertEq(factory.ownedVaultsOf(bob, 0, 100), _two(address(existing), address(incoming)));
        assertEq(factory.pendingVaultsOf(bob, 0, 100).length, 0);
    }

    function test_transferringOneOfSeveralVaultsKeepsTheOthers() public {
        vm.startPrank(alice);
        Seavault first = factory.createVault(SALT, aliceKeeper);
        Seavault second = factory.createVault(keccak256("secondary"), aliceKeeper);
        Seavault third = factory.createVault(keccak256("tertiary"), aliceKeeper);
        first.transferOwnership(bob);
        vm.stopPrank();
        assertEq(factory.ownedVaultsOf(alice, 0, 100).length, 3);

        vm.prank(bob);
        first.acceptOwnership();
        // The last vault takes the place of the one that left.
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _two(address(third), address(second)));
        assertEq(factory.ownedVaultsOf(bob, 0, 100), _one(address(first)));
        assertEq(second.owner(), alice);
        assertEq(third.owner(), alice);
    }

    function test_canCreateAgainAfterTransferringOwnedVault() public {
        vm.prank(alice);
        Seavault first = factory.createVault(SALT, aliceKeeper);
        vm.prank(alice);
        first.transferOwnership(bob);
        vm.prank(bob);
        first.acceptOwnership();
        vm.prank(alice);
        Seavault replacement = factory.createVault(keccak256("replacement"), aliceKeeper);
        assertEq(factory.ownedVaultsOf(alice, 0, 100), _one(address(replacement)));
        assertEq(factory.ownedVaultsOf(bob, 0, 100), _one(address(first)));
        assertEq(factory.vaultOf(alice, SALT), address(first));
    }

    function test_onlyRegisteredVaultsCanUpdateDiscovery() public {
        vm.expectRevert(abi.encodeWithSelector(SeavaultFactory.NotAVault.selector, alice));
        vm.prank(alice);
        factory.syncVaultOwnership(alice, bob);
    }

    function test_incomingTransferPagesAreBounded() public {
        address first;
        address last;
        for (uint256 i; i < 101; ++i) {
            address creator = address(uint160(i + 100));
            vm.prank(creator);
            Seavault vault = factory.createVault(bytes32(i), aliceKeeper);
            vm.prank(creator);
            vault.transferOwnership(bob);
            if (i == 0) first = address(vault);
            last = address(vault);
        }

        address[] memory pending = factory.pendingVaultsOf(bob, 0, type(uint256).max);
        assertEq(pending.length, 100);
        assertEq(pending[0], first);
        assertEq(factory.pendingVaultsOf(bob, 100, 100), _one(last));
        assertEq(factory.pendingVaultsOf(bob, 101, 100).length, 0);
        assertEq(factory.pendingVaultsOf(bob, 0, 0).length, 0);
        assertEq(factory.pendingVaultsOf(bob, type(uint256).max, 100).length, 0);
    }

    function test_ownedVaultPagesAreBounded() public {
        address first;
        address last;
        vm.startPrank(alice);
        for (uint256 i; i < 101; ++i) {
            last = address(factory.createVault(bytes32(i), aliceKeeper));
            if (i == 0) first = last;
        }
        vm.stopPrank();

        address[] memory owned = factory.ownedVaultsOf(alice, 0, type(uint256).max);
        assertEq(owned.length, 100);
        assertEq(owned[0], first);
        assertEq(factory.ownedVaultsOf(alice, 100, 100), _one(last));
        assertEq(factory.ownedVaultsOf(alice, 99, 1).length, 1);
        assertEq(factory.ownedVaultsOf(alice, 101, 100).length, 0);
        assertEq(factory.ownedVaultsOf(alice, 0, 0).length, 0);
        assertEq(factory.ownedVaultsOf(alice, type(uint256).max, 100).length, 0);
    }

    function _one(address vault) private pure returns (address[] memory result) {
        result = new address[](1);
        result[0] = vault;
    }

    function _two(address first, address second) private pure returns (address[] memory result) {
        result = new address[](2);
        result[0] = first;
        result[1] = second;
    }

    function test_rejectsReusedSalt() public {
        vm.startPrank(alice);
        factory.createVault(SALT, aliceKeeper);

        vm.expectRevert(abi.encodeWithSelector(SeavaultFactory.VaultAlreadyExists.selector, SALT));
        factory.createVault(SALT, aliceKeeper);
        vm.stopPrank();
    }

    /// @dev The address depends on the owner and salt only, so it is the same on every chain even
    ///      though the factory passes a different Seaport or conduit in.
    function test_sameVaultAddressAcrossChains() public {
        uint256 beforeCreate = vm.snapshotState();
        vm.prank(alice);
        address onBase = address(factory.createVault(SALT, aliceKeeper));

        vm.revertToState(beforeCreate);
        vm.chainId(1);
        vm.prank(alice);
        address onEthereum = address(factory.createVault(SALT, makeAddr("otherKeeper")));

        assertEq(onEthereum, onBase);
    }

    /// @dev Transferring a vault moves one chain's instance. On a chain where the vault does not
    ///      exist yet, its address is still the creator's to claim, and never the new owner's.
    function test_transferredVaultAddressStaysWithItsCreatorOnOtherChains() public {
        uint256 otherChain = vm.snapshotState();
        vm.prank(alice);
        Seavault sold = factory.createVault(SALT, aliceKeeper);
        vm.prank(alice);
        sold.transferOwnership(bob);
        vm.prank(bob);
        sold.acceptOwnership();
        assertEq(sold.owner(), bob);

        vm.revertToState(otherChain);
        vm.chainId(1);
        vm.prank(bob);
        Seavault bobs = factory.createVault(SALT, bobKeeper);
        assertTrue(address(bobs) != address(sold));

        vm.prank(alice);
        Seavault alices = factory.createVault(SALT, aliceKeeper);
        assertEq(address(alices), address(sold));
        assertEq(alices.owner(), alice);
    }

    /// @dev Two factories cannot land on the same vault address, so a redeployed factory (new
    ///      Seaport, say) yields a fresh set of vaults rather than colliding with the old ones.
    function test_vaultAddressIsScopedToTheFactory() public {
        SeavaultFactory other =
            new SeavaultFactory(address(SEAPORT), OPENSEA_CONDUIT, factoryOwner, WETH, USDC);

        assertTrue(factory.predictVault(alice, SALT) != other.predictVault(alice, SALT));
    }

    /// @dev Nobody can put their own code at a vault address before its owner claims it: CreateX only
    ///      honours the factory's salt for the factory itself.
    function test_strangerCannotOccupyAVaultAddress() public {
        address predicted = factory.predictVault(alice, SALT);
        bytes32 factorySalt = bytes32(
            abi.encodePacked(
                bytes20(address(factory)), bytes1(0x00), bytes11(keccak256(abi.encode(alice, SALT)))
            )
        );

        vm.prank(makeAddr("stranger"));
        address squatted =
            factory.CREATE_X().deployCreate3(factorySalt, type(Squatter).creationCode);

        assertTrue(squatted != predicted);

        vm.prank(alice);
        assertEq(address(factory.createVault(SALT, aliceKeeper)), predicted);
    }

    function test_rejectsZeroKeeper() public {
        vm.expectRevert(SeavaultFactory.ZeroAddress.selector);
        vm.prank(alice);
        factory.createVault(SALT, address(0));
    }

    function test_rejectsZeroAddressesAtDeployment() public {
        vm.expectRevert(SeavaultFactory.ZeroAddress.selector);
        new SeavaultFactory(address(0), OPENSEA_CONDUIT, factoryOwner, WETH, USDC);

        vm.expectRevert(SeavaultFactory.ZeroAddress.selector);
        new SeavaultFactory(address(SEAPORT), address(0), factoryOwner, WETH, USDC);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new SeavaultFactory(address(SEAPORT), OPENSEA_CONDUIT, address(0), WETH, USDC);
    }

    /// @dev A new vault starts inside a trial window, so it can trade before anyone pays.
    function test_createdVaultStartsOnATrial() public {
        vm.prank(factoryOwner);
        factory.setSubscription(factoryOwner, 0.05 ether);

        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);

        assertEq(factory.paidThrough(address(vault)), block.timestamp + factory.trialPeriod());
        assertTrue(factory.isSubscribed(address(vault)));

        vm.warp(block.timestamp + factory.trialPeriod() + 1);
        assertFalse(factory.isSubscribed(address(vault)));
    }

    /// @dev Third parties extend service at the factory without spending any of the vault's assets.
    function test_walletRenewsViaFactoryWithoutSpendingVaultBalance() public {
        vm.prank(factoryOwner);
        factory.setSubscription(factoryOwner, 0.05 ether);
        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);
        vm.deal(address(vault), 1 ether);
        uint256 trialExpiry = factory.paidThrough(address(vault));
        uint256 treasuryBefore = factoryOwner.balance;

        vm.prank(alice);
        (bool renewedFromVault,) = address(vault)
            .call(abi.encodeWithSignature("renewSubscription(uint256,uint256)", 2, 0.1 ether));
        assertFalse(renewedFromVault);

        vm.deal(bob, 0.1 ether);
        vm.prank(bob);
        factory.extendSubscription{value: 0.1 ether}(address(vault), 2);

        assertEq(
            factory.paidThrough(address(vault)), trialExpiry + 2 * factory.SUBSCRIPTION_PERIOD()
        );
        assertEq(factoryOwner.balance - treasuryBefore, 0.1 ether);
        assertEq(address(vault).balance, 1 ether);
        assertEq(bob.balance, 0);
    }

    /// @dev A vault from the factory behaves exactly like a directly deployed one.
    function test_vaultFromFactoryEnforcesPolicy() public {
        vm.prank(alice);
        Seavault vault = factory.createVault(SALT, aliceKeeper);

        bytes32 root = PolicyFixture.leaf(PolicyFixture.bounds(address(0xc0113c), 1 ether, 0));
        vm.prank(alice);
        vault.setPolicyRoot(bytes32(0), root);
        assertEq(vault.policyRoot(), root);

        vm.expectRevert();
        vault.setPolicyRoot(root, bytes32(0));
    }
}

contract Squatter {}
