// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { MasterRegistryV1 } from "../../src/master/MasterRegistryV1.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IMasterRegistry } from "../../src/master/interfaces/IMasterRegistry.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";

contract MockFactory {
    address public creator;
    address public protocol;

    constructor(address _creator, address _protocol) {
        creator = _creator;
        protocol = _protocol;
    }
}

contract MockVaultSimple {
    address public alignmentToken;
    // Default to a yield-family (endowment) vaultType so same-family migrations pass the
    // MasterRegistryV1 cross-family choke-point; tests flip this to drive the mismatch branch.
    string private _vaultType = "AaveEndowment";

    constructor(address _token) {
        alignmentToken = _token;
    }

    function vaultType() external view returns (string memory) {
        return _vaultType;
    }

    function setVaultType(string calldata vt) external {
        _vaultType = vt;
    }
}

contract MockInstance {
    address public vault;
    address public protocolTreasury;
    address private _globalMessageRegistry;
    address private _masterRegistry;

    function initialize(address _vault, address _treasury, address _gmr, address _mr) external {
        vault = _vault;
        protocolTreasury = _treasury;
        _globalMessageRegistry = _gmr;
        _masterRegistry = _mr;
    }

    function getGlobalMessageRegistry() external view returns (address) {
        return _globalMessageRegistry;
    }

    function instanceType() external pure returns (bytes32) {
        return keccak256("erc404");
    }

    function migrateVault(address newVault) external {
        vault = newVault;
        IMasterRegistry(_masterRegistry).migrateVault(address(this), newVault);
    }
}

contract MasterRegistryReworkTest is Test {
    MasterRegistryV1 public registry;
    AlignmentRegistryV1 public alignmentRegistry;
    address public daoOwner = makeAddr("dao");
    address public alice = makeAddr("alice");
    address public dummyToken = address(0x1234);

    function setUp() public {
        registry = new MasterRegistryV1();
        registry.initialize(daoOwner);

        alignmentRegistry = new AlignmentRegistryV1(makeAddr("WETH"), address(0), address(0), address(0));
        alignmentRegistry.initialize(daoOwner);

        // Wire alignment registry
        vm.prank(daoOwner);
        registry.setAlignmentRegistry(address(alignmentRegistry));
    }

    function test_Initialize_SetsOwner() public view {
        assertEq(registry.owner(), daoOwner);
    }

    function test_RegisterFactory_OwnerOnly() public {
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(daoOwner);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), address(0)
        );
        assertTrue(registry.isFactoryRegistered(address(factory)));
    }

    function test_RegisterFactory_RevertIfNotOwner() public {
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), address(0)
        );
    }

    function test_RegisterFactory_CreditsBuilder() public {
        // A third-party builds the factory; the platform (owner) registers it and
        // credits the builder via the `creator` argument. Attribution must survive.
        address builder = address(0xB4173);
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(daoOwner);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), builder
        );

        IMasterRegistry.FactoryInfo memory info = registry.getFactoryInfoByAddress(address(factory));
        assertEq(info.creator, builder);
    }

    function test_RegisterFactory_ZeroCreatorSentinelAllowed() public {
        // First-party platform factories have no external builder; address(0) is an
        // accepted sentinel ("platform-built") and must not revert.
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(daoOwner);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), address(0)
        );

        IMasterRegistry.FactoryInfo memory info = registry.getFactoryInfoByAddress(address(factory));
        assertEq(info.creator, address(0));
    }

    function test_RegisterVault_OwnerOnly() public {
        // Create an alignment target with dummyToken
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: dummyToken, symbol: "DUMMY", info: "", metadataURI: "" });

        vm.prank(daoOwner);
        uint256 targetId = alignmentRegistry.registerAlignmentTarget("Test Target", "", "", assets);

        // Deploy vault with matching alignment token
        MockVaultSimple vault = new MockVaultSimple(dummyToken);

        vm.prank(daoOwner);
        registry.registerVault(address(vault), daoOwner, "Test Vault", "ipfs://test", targetId);
        assertTrue(registry.isVaultRegistered(address(vault)));
    }

    function test_RegisterVault_RevertIfNotAuthorized() public {
        MockVaultSimple vault = new MockVaultSimple(dummyToken);
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.registerVault(address(vault), alice, "Test Vault", "ipfs://test", 0);
    }

    // ============ DeactivateFactory Tests ============

    function test_DeactivateFactory_OwnerOnly() public {
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(daoOwner);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), address(0)
        );

        vm.prank(daoOwner);
        registry.deactivateFactory(address(factory));

        IMasterRegistry.FactoryInfo memory info = registry.getFactoryInfoByAddress(address(factory));
        assertFalse(info.active);
    }

    function test_DeactivateFactory_RevertIfNotOwner() public {
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(daoOwner);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), address(0)
        );

        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.deactivateFactory(address(factory));
    }

    function test_DeactivateFactory_RevertIfAlreadyInactive() public {
        MockFactory factory = new MockFactory(alice, daoOwner);
        vm.prank(daoOwner);
        registry.registerFactory(
            address(factory), "ERC404", "Test", "Test Factory", "ipfs://test", new bytes32[](0), address(0)
        );

        vm.prank(daoOwner);
        registry.deactivateFactory(address(factory));

        vm.prank(daoOwner);
        vm.expectRevert(MasterRegistryV1.FactoryNotActive.selector);
        registry.deactivateFactory(address(factory));
    }

    function test_DeactivateFactory_RevertIfNotRegistered() public {
        vm.prank(daoOwner);
        vm.expectRevert(MasterRegistryV1.NotRegistered.selector);
        registry.deactivateFactory(address(0x999));
    }

    // ============ Migration Helpers ============

    function _setupTargetAndVault(address token) internal returns (uint256 targetId, address vault) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: token, symbol: "TKN", info: "", metadataURI: "" });
        vm.prank(daoOwner);
        targetId = alignmentRegistry.registerAlignmentTarget("Target", "", "", assets);
        vault = address(new MockVaultSimple(token));
        vm.prank(daoOwner);
        registry.registerVault(vault, alice, "Vault One", "ipfs://v1", targetId);
    }

    function _registerFactory() internal returns (address factory) {
        factory = address(new MockFactory(alice, daoOwner));
        vm.prank(daoOwner);
        registry.registerFactory(
            factory, "ERC404", "Test", "Test Factory", "ipfs://factory", new bytes32[](0), address(0)
        );
    }

    function _registerInstance(address factory, address vault) internal returns (address instance) {
        MockInstance inst = new MockInstance();
        inst.initialize(vault, alice, address(0x999), address(registry));
        vm.prank(factory);
        registry.registerInstance(address(inst), factory, alice, "MyProject", "ipfs://proj", vault);
        return address(inst);
    }

    // ============ Vault Array Tests ============

    function test_RegisterInstance_StoresVaultArray() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        address[] memory vaults = registry.getInstanceVaults(instance);
        assertEq(vaults.length, 1);
        assertEq(vaults[0], vault);
        assertEq(registry.getActiveVault(instance), vault);
    }

    // ============ Vault-Registry Gate (curation choke-point) ============

    function test_RegisterInstance_RevertsOnUnregisteredVault() public {
        // A code-bearing but UNregistered vault must be rejected at the choke-point so the alignment
        // tithe can't be routed to a creator-controlled, off-curation contract.
        address factory = _registerFactory();
        address rogueVault = address(new MockVaultSimple(dummyToken)); // has code, never registered

        MockInstance inst = new MockInstance();
        inst.initialize(rogueVault, alice, address(0x999), address(registry));

        vm.prank(factory);
        vm.expectRevert(MasterRegistryV1.UnregisteredVault.selector);
        registry.registerInstance(address(inst), factory, alice, "Rogue", "ipfs://proj", rogueVault);
    }

    function test_RegisterInstance_RevertsOnDeactivatedVault() public {
        // A registered-but-deactivated vault is not `active` → same gate rejects it.
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();

        vm.prank(daoOwner);
        registry.deactivateVault(vault);

        MockInstance inst = new MockInstance();
        inst.initialize(vault, alice, address(0x999), address(registry));

        vm.prank(factory);
        vm.expectRevert(MasterRegistryV1.UnregisteredVault.selector);
        registry.registerInstance(address(inst), factory, alice, "Deactivated", "ipfs://proj", vault);
    }

    function test_RegisterInstance_PassesOnRegisteredVault() public {
        // A registered + active vault passes the gate (regression guard for legitimate flows).
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);
        assertTrue(registry.isRegisteredInstance(instance));
    }

    function test_MigrateVault_AppendsToArray() public {
        (uint256 targetId, address vault1) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        address vault2 = address(new MockVaultSimple(dummyToken));
        vm.prank(daoOwner);
        registry.registerVault(vault2, alice, "Vault Two", "ipfs://v2", targetId);

        vm.prank(instance);
        registry.migrateVault(instance, vault2);

        address[] memory vaults = registry.getInstanceVaults(instance);
        assertEq(vaults.length, 2);
        assertEq(vaults[0], vault1);
        assertEq(vaults[1], vault2);
        assertEq(registry.getActiveVault(instance), vault2);
    }

    function test_MigrateVault_RevertIfNotCalledByInstance() public {
        (, address vault1) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        address vault2 = address(new MockVaultSimple(dummyToken));

        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.migrateVault(instance, vault2);
    }

    function test_MigrateVault_RevertIfDifferentTarget() public {
        (uint256 targetId, address vault1) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        address otherToken = address(0x5678);
        IAlignmentRegistry.AlignmentAsset[] memory assets2 = new IAlignmentRegistry.AlignmentAsset[](1);
        assets2[0] = IAlignmentRegistry.AlignmentAsset({ token: otherToken, symbol: "OTH", info: "", metadataURI: "" });
        vm.prank(daoOwner);
        uint256 otherId = alignmentRegistry.registerAlignmentTarget("Other", "", "", assets2);
        address vault2 = address(new MockVaultSimple(otherToken));
        vm.prank(daoOwner);
        registry.registerVault(vault2, alice, "Other Vault", "ipfs://v2", otherId);

        vm.prank(instance);
        vm.expectRevert(MasterRegistryV1.VaultMismatch.selector);
        registry.migrateVault(instance, vault2);
    }

    function test_MigrateVault_RevertIfDuplicate() public {
        (, address vault1) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        vm.prank(instance);
        vm.expectRevert(MasterRegistryV1.VaultAlreadyInArray.selector);
        registry.migrateVault(instance, vault1);
    }

    function test_MigrateVault_RevertIfVaultInactive() public {
        (, address vault1) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        address vault2 = address(new MockVaultSimple(dummyToken));
        // vault2 is NOT registered

        vm.prank(instance);
        vm.expectRevert(MasterRegistryV1.FactoryNotActive.selector);
        registry.migrateVault(instance, vault2);
    }

    // ── Cross-family migration choke-point (audit finding #2) ─────────────────

    /// @notice A same-target vault of a DIFFERENT revenue-split family is rejected: this is the
    ///         choke-point that stops a creator from flipping an endowment collection's 1/80/19 split
    ///         to the liquidity 1/19/80 after buyers paid in under the endowment promise.
    function test_MigrateVault_RevertIfCrossFamily() public {
        (uint256 targetId, address vault1) = _setupTargetAndVault(dummyToken);
        // Genesis vault1 is yield-family (AaveEndowment, the MockVaultSimple default).
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        // Register a same-target vault but flip it to the liquidity family.
        MockVaultSimple lpVault = new MockVaultSimple(dummyToken);
        lpVault.setVaultType("UniswapV4LP");
        vm.prank(daoOwner);
        registry.registerVault(address(lpVault), alice, "LP Vault", "ipfs://lp", targetId);

        vm.prank(instance);
        vm.expectRevert(MasterRegistryV1.VaultFamilyMismatch.selector);
        registry.migrateVault(instance, address(lpVault));
    }

    /// @notice Same-family migration (endowment → another endowment of the same target) still succeeds —
    ///         the choke-point must not over-block legitimate vault upgrades.
    function test_MigrateVault_SameFamilySucceeds() public {
        (uint256 targetId, address vault1) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault1);

        MockVaultSimple vault2 = new MockVaultSimple(dummyToken);
        vault2.setVaultType("AaveEndowment"); // same yield family as genesis
        vm.prank(daoOwner);
        registry.registerVault(address(vault2), alice, "Vault Two", "ipfs://v2", targetId);

        vm.prank(instance);
        registry.migrateVault(instance, address(vault2));

        address[] memory vaults = registry.getInstanceVaults(instance);
        assertEq(vaults.length, 2);
        assertEq(vaults[1], address(vault2));
    }

    // ── ComponentRegistry wiring ──────────────────────────────────────────────

    // ============ UpdateInstanceMetadata Tests ============

    function test_UpdateInstanceMetadata_CreatorCanUpdate() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(alice); // alice is the creator in _registerInstance
        registry.updateInstanceMetadata(instance, "ipfs://updated");

        IMasterRegistry.InstanceInfo memory info = registry.getInstanceInfo(instance);
        assertEq(info.metadataURI, "ipfs://updated");
    }

    function test_UpdateInstanceMetadata_OwnerCanUpdate() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(daoOwner);
        registry.updateInstanceMetadata(instance, "ipfs://owner-updated");

        IMasterRegistry.InstanceInfo memory info = registry.getInstanceInfo(instance);
        assertEq(info.metadataURI, "ipfs://owner-updated");
    }

    function test_UpdateInstanceMetadata_StrangerReverts() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.updateInstanceMetadata(instance, "ipfs://hack");
    }

    function test_UpdateInstanceMetadata_InvalidURIReverts() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(alice);
        vm.expectRevert(MasterRegistryV1.InvalidMetadataURI.selector);
        registry.updateInstanceMetadata(instance, "");
    }

    function test_UpdateInstanceMetadata_EmitsEvent() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(alice);
        vm.expectEmit(true, false, false, true);
        emit IMasterRegistry.InstanceMetadataUpdated(instance, "ipfs://event-test");
        registry.updateInstanceMetadata(instance, "ipfs://event-test");
    }

    function test_UpdateInstanceMetadata_UnregisteredReverts() public {
        vm.prank(daoOwner);
        vm.expectRevert(MasterRegistryV1.NotRegistered.selector);
        registry.updateInstanceMetadata(address(0x999), "ipfs://test");
    }

    // ============ RevokeInstance Tests ============

    function test_RevokeInstance_OwnerCanRevoke() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(daoOwner);
        registry.revokeInstance(instance);

        assertTrue(registry.revokedInstances(instance));
    }

    function test_RevokeInstance_GetInstanceInfoReverts() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(daoOwner);
        registry.revokeInstance(instance);

        vm.expectRevert(MasterRegistryV1.NotRegistered.selector);
        registry.getInstanceInfo(instance);
    }

    function test_RevokeInstance_StrangerReverts() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.revokeInstance(instance);
    }

    function test_RevokeInstance_EmitsEvent() public {
        (, address vault) = _setupTargetAndVault(dummyToken);
        address factory = _registerFactory();
        address instance = _registerInstance(factory, vault);

        vm.prank(daoOwner);
        vm.expectEmit(true, false, false, false);
        emit IMasterRegistry.InstanceRevoked(instance);
        registry.revokeInstance(instance);
    }

    function test_RevokeInstance_UnregisteredReverts() public {
        vm.prank(daoOwner);
        vm.expectRevert(MasterRegistryV1.NotRegistered.selector);
        registry.revokeInstance(address(0x999));
    }

    function test_setComponentRegistry_setsPointer() public {
        // Deploy a mock ComponentRegistry address
        address mockRegistry = address(0xC001);
        vm.prank(daoOwner);
        registry.setComponentRegistry(mockRegistry);
        assertEq(address(registry.componentRegistry()), mockRegistry);
    }

    function test_setComponentRegistry_revertsOnZeroAddress() public {
        vm.prank(daoOwner);
        vm.expectRevert(MasterRegistryV1.InvalidAddress.selector);
        registry.setComponentRegistry(address(0));
    }

    function test_setComponentRegistry_revertsIfNotOwner() public {
        vm.expectRevert();
        registry.setComponentRegistry(address(0xC001));
    }
}
