// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { SafeOwnableUUPS } from "../shared/SafeOwnableUUPS.sol";
import { IMasterRegistry } from "./interfaces/IMasterRegistry.sol";
import { IAlignmentRegistry } from "./interfaces/IAlignmentRegistry.sol";
import { IComponentRegistry } from "../registry/interfaces/IComponentRegistry.sol";
import { MetadataUtils } from "../shared/libraries/MetadataUtils.sol";
import { IFactoryInstance } from "../interfaces/IFactoryInstance.sol";
import { IFactory } from "../interfaces/IFactory.sol";
import { IInstanceLifecycle } from "../interfaces/IInstanceLifecycle.sol";
import { IAlignmentVault } from "../interfaces/IAlignmentVault.sol";
import { RevenueSplitLib } from "../shared/libraries/RevenueSplitLib.sol";

/**
 * @title MasterRegistryV1
 * @notice Central registry for factories, instances, and vaults
 * @dev UUPS upgradeable. Owner is the Safe multisig via Timelock.
 *      Alignment target curation is handled by AlignmentRegistryV1.
 */
contract MasterRegistryV1 is SafeOwnableUUPS, IMasterRegistry {
    // ==== Custom Errors ====
    error InvalidAddress();
    error InvalidContractType();
    error InvalidTitle();
    error InvalidName();
    error InvalidMetadataURI();
    error AlreadyRegistered();
    error NotRegistered();
    error FactoryNotActive();
    error FactoryHasNoProtocol();
    error InstanceHasNoVault();
    error VaultMismatch();
    error VaultNotDeployed();
    error InstanceHasNoTreasury();
    error MissingInstanceType();
    error NameAlreadyTaken();
    error TargetNotActive();
    error TokenNotInTarget();
    error VaultMustBeContract();
    error UnregisteredVault();
    error VaultAlreadyInArray();
    error VaultFamilyMismatch();
    error NoVaults();
    error NoAlignmentToken();
    error NotEmergencyRevoker();

    /// @dev Longest vault name `registerVault` accepts. A vault factory names each vault it deploys as
    ///      its alignment target's title plus a fixed suffix (" Aave Endowment Vault", 21 bytes), and
    ///      AlignmentRegistryV1 admits titles up to 256 bytes. The cap leaves 64 bytes over the title
    ///      cap so that every title the alignment registry accepts can also have a vault.
    uint256 internal constant MAX_VAULT_NAME_BYTES = 320;

    // ==== Core State ====
    uint256 public nextFactoryId;
    bool private _initialized;

    // ==== Factory Registry ====
    mapping(uint256 => address) public factoryIdToAddress;
    mapping(address => FactoryInfo) public factoryInfo;
    mapping(address => bool) public registeredFactories;

    // ==== Instance Registry ====
    mapping(address => IMasterRegistry.InstanceInfo) public instanceInfo;
    mapping(bytes32 => bool) public nameHashes;

    // ==== Vault Registry ====
    mapping(address => IMasterRegistry.VaultInfo) public vaultInfo;
    mapping(address => bool) public registeredVaults;

    // ==== External Modules ====
    IAlignmentRegistry public alignmentRegistry;
    IComponentRegistry public componentRegistry;

    // ==== Agent Management ====
    mapping(address => bool) public isAgent;
    address public emergencyRevoker;

    /// @notice Tracks revoked instances. Revoked instances are invisible to all existence/legitimacy reads.
    mapping(address => bool) public revokedInstances;

    /// @dev nameHash => instance, the reverse of `nameHashes`, for slug resolution.
    ///
    /// Note: Storage behind the proxy is append-only, so this MUST stay the last state variable.
    mapping(bytes32 => address) public instanceByNameHash;

    // Events
    event AlignmentRegistrySet(address indexed oldRegistry, address indexed newRegistry);
    event CreatorInstanceAdded(address indexed creator, address indexed instance);
    event AgentUpdated(address indexed agent, bool authorized);
    event EmergencyRevokerSet(address indexed oldRevoker, address indexed newRevoker);

    constructor() {
        _initializeOwner(msg.sender);
    }

    /**
     * @notice Initialize the contract with a single owner
     * @param _owner Address of the owner (the protocol Safe/Timelock)
     */
    function initialize(address _owner) public {
        if (_initialized) revert AlreadyInitialized();
        if (_owner == address(0)) revert InvalidAddress();

        _initialized = true;
        _setOwner(_owner);
        nextFactoryId = 1;
    }

    // ==== Alignment Registry Wiring ====

    function setAlignmentRegistry(address _alignmentRegistry) external onlyOwner {
        if (_alignmentRegistry == address(0)) revert InvalidAddress();
        address old = address(alignmentRegistry);
        alignmentRegistry = IAlignmentRegistry(_alignmentRegistry);
        emit AlignmentRegistrySet(old, _alignmentRegistry);
    }

    // ==== ComponentRegistry Wiring ====

    function setComponentRegistry(address _componentRegistry) external onlyOwner {
        if (_componentRegistry == address(0)) revert InvalidAddress();
        componentRegistry = IComponentRegistry(_componentRegistry);
        emit ComponentRegistrySet(_componentRegistry);
    }

    // ==== Emergency Revoker Wiring ====

    function setEmergencyRevoker(address _revoker) external onlyOwner {
        address old = emergencyRevoker;
        emergencyRevoker = _revoker;
        emit EmergencyRevokerSet(old, _revoker);
    }

    // ==== Agent Management ====

    /// @notice Authorize or deauthorize a protocol agent (owner only, via Timelock)
    function setAgent(address agent, bool authorized) external onlyOwner {
        isAgent[agent] = authorized;
        emit AgentUpdated(agent, authorized);
    }

    /// @notice Emergency agent revocation (bypasses Timelock)
    function revokeAgent(address agent) external {
        if (msg.sender != emergencyRevoker) revert NotEmergencyRevoker();
        isAgent[agent] = false;
        emit AgentUpdated(agent, false);
    }

    // ==== Factory Registration ====

    /**
     * @notice Register a factory (admin only)
     */
    function registerFactory(
        address factoryAddress,
        string memory contractType,
        string memory title,
        string memory displayTitle,
        string memory metadataURI,
        bytes32[] memory features,
        address creator
    ) external onlyOwner {
        if (factoryAddress == address(0)) revert InvalidAddress();
        if (bytes(contractType).length == 0) revert InvalidContractType();
        if (registeredFactories[factoryAddress]) revert AlreadyRegistered();
        if (!MetadataUtils.isValidName(title)) revert InvalidTitle();
        if (!MetadataUtils.isValidURI(metadataURI)) revert InvalidMetadataURI();

        address factoryProtocol = IFactory(factoryAddress).protocol();
        if (factoryProtocol == address(0)) revert FactoryHasNoProtocol();

        uint256 factoryId = nextFactoryId++;
        factoryIdToAddress[factoryId] = factoryAddress;

        factoryInfo[factoryAddress] = FactoryInfo({
            factoryAddress: factoryAddress,
            factoryId: factoryId,
            contractType: contractType,
            title: title,
            displayTitle: displayTitle,
            metadataURI: metadataURI,
            features: features,
            creator: creator,
            active: true,
            registeredAt: block.timestamp
        });

        registeredFactories[factoryAddress] = true;

        emit FactoryRegistered(factoryAddress, factoryId, contractType);
    }

    // ==== Factory Deactivation ====

    function deactivateFactory(address factoryAddress) external override onlyOwner {
        if (!registeredFactories[factoryAddress]) revert NotRegistered();
        if (!factoryInfo[factoryAddress].active) revert FactoryNotActive();
        factoryInfo[factoryAddress].active = false;
        emit FactoryDeactivated(factoryAddress, factoryInfo[factoryAddress].factoryId);
    }

    /// @notice Update the metadata URI for a registered instance.
    ///         Callable by the instance's creator or the registry owner.
    function updateInstanceMetadata(address instance, string calldata uri) external override {
        IMasterRegistry.InstanceInfo storage info = instanceInfo[instance];
        if (info.instance == address(0)) revert NotRegistered();
        if (msg.sender != info.creator && msg.sender != owner()) revert Unauthorized();
        if (!MetadataUtils.isValidURI(uri)) revert InvalidMetadataURI();
        info.metadataURI = uri;
        emit InstanceMetadataUpdated(instance, uri);
    }

    /// @dev Permanently revokes `instance`. Owner only. Reverts {NotRegistered} for an unknown instance.
    /// Emits {InstanceRevoked}.
    ///
    /// Note: Afterwards `getInstanceInfo` reverts and `isRegisteredInstance` and
    /// `isInstanceFromApprovedFactory` return false. Instances check that read and skip the comment post
    /// rather than revert, so revocation silences an instance's comments, never its trades. {resolveName}
    /// still reserves its name.
    function revokeInstance(address instance) external override onlyOwner {
        if (instanceInfo[instance].instance == address(0)) revert NotRegistered();
        revokedInstances[instance] = true;
        emit InstanceRevoked(instance);
    }

    // ==== Instance Registration ====

    /**
     * @notice Register an instance (called by factory)
     */
    function registerInstance(
        address instance,
        address factory,
        address creator,
        string memory name,
        string memory metadataURI,
        address vault
    ) external override {
        if (!registeredFactories[factory]) revert NotRegistered();
        if (!factoryInfo[factory].active) revert FactoryNotActive();
        if (msg.sender != factory) revert Unauthorized();
        if (instance == address(0)) revert InvalidAddress();
        if (creator == address(0)) revert InvalidAddress();
        if (!MetadataUtils.isValidName(name)) revert InvalidName();
        if (!MetadataUtils.isValidURI(metadataURI)) revert InvalidMetadataURI();

        address instanceVault = IFactoryInstance(instance).vault();
        if (instanceVault == address(0)) revert InstanceHasNoVault();
        if (instanceVault != vault) revert VaultMismatch();
        if (instanceVault.code.length == 0) revert VaultNotDeployed();
        // The tithe routes only to a registered vault of an active target; a code check alone would let a
        // creator bind any contract exposing the vault surface. The sole such gate for ERC1155/721.
        if (!_vaultRegistered(vault)) revert UnregisteredVault();

        address instanceTreasury = IFactoryInstance(instance).protocolTreasury();
        if (instanceTreasury == address(0)) revert InstanceHasNoTreasury();

        if (IInstanceLifecycle(instance).instanceType() == bytes32(0)) revert MissingInstanceType();

        bytes32 nameHash = MetadataUtils.toNameHash(name);
        if (nameHashes[nameHash]) revert NameAlreadyTaken();

        nameHashes[nameHash] = true;
        instanceByNameHash[nameHash] = instance;

        address[] memory initialVaults = new address[](1);
        initialVaults[0] = vault;

        instanceInfo[instance] = IMasterRegistry.InstanceInfo({
            instance: instance,
            factory: factory,
            creator: creator,
            vaults: initialVaults,
            name: name,
            metadataURI: metadataURI,
            nameHash: nameHash,
            registeredAt: block.timestamp
        });

        emit InstanceRegistered(instance, factory, creator, name);
        emit CreatorInstanceAdded(creator, instance);
    }

    // ==== Factory Queries ====

    function getFactoryInfo(uint256 factoryId) external view returns (FactoryInfo memory) {
        address factoryAddress = factoryIdToAddress[factoryId];
        if (factoryAddress == address(0)) revert NotRegistered();
        return factoryInfo[factoryAddress];
    }

    function getFactoryInfoByAddress(address factoryAddress) external view returns (FactoryInfo memory) {
        if (!registeredFactories[factoryAddress]) revert NotRegistered();
        return factoryInfo[factoryAddress];
    }

    // slither-disable-next-line timestamp
    function getInstanceInfo(address instance) external view returns (IMasterRegistry.InstanceInfo memory) {
        if (instanceInfo[instance].instance == address(0) || revokedInstances[instance]) revert NotRegistered();
        return instanceInfo[instance];
    }

    function getTotalFactories() external view returns (uint256) {
        return nextFactoryId - 1;
    }

    function isFactoryRegistered(address factory) external view returns (bool) {
        return registeredFactories[factory];
    }

    function isInstanceFromApprovedFactory(address instance) external view override returns (bool) {
        IMasterRegistry.InstanceInfo storage info = instanceInfo[instance];
        return info.instance != address(0) && registeredFactories[info.factory] && !revokedInstances[instance];
    }

    // slither-disable-next-line timestamp
    function isRegisteredInstance(address instance) external view override returns (bool) {
        return instanceInfo[instance].instance != address(0) && !revokedInstances[instance];
    }

    function isNameTaken(string memory name) external view override returns (bool) {
        bytes32 nameHash = MetadataUtils.toNameHash(name);
        return nameHashes[nameHash];
    }

    /// @notice Resolve a collection name to its instance address.
    /// @dev Case-insensitive (names are lowercased before hashing). Returns address(0) for an
    ///      unknown name. Ignores revocation: a revoked instance still resolves so its slug stays
    ///      reserved and cannot be squatted. The frontend gates display of revoked instances.
    function resolveName(string calldata name) external view override returns (address) {
        return instanceByNameHash[MetadataUtils.toNameHash(name)];
    }

    // ==== Vault Registry ====

    /// @dev Registers `vault`, credited to `creator`, under alignment target `targetId`. Callable by an
    /// active factory or the owner.
    // slither-disable-next-line timestamp
    function registerVault(
        address vault,
        address creator,
        string memory name,
        string memory metadataURI,
        uint256 targetId
    ) external override {
        bool isActiveFactory =
            registeredFactories[msg.sender] && factoryInfo[msg.sender].active;
        if (!isActiveFactory && msg.sender != owner()) revert Unauthorized();

        if (vault == address(0)) revert InvalidAddress();
        if (creator == address(0)) revert InvalidAddress();
        if (bytes(name).length == 0 || bytes(name).length > MAX_VAULT_NAME_BYTES) revert InvalidName();
        if (registeredVaults[vault]) revert AlreadyRegistered();
        if (!MetadataUtils.isValidURI(metadataURI)) revert InvalidMetadataURI();
        if (vault.code.length == 0) revert VaultMustBeContract();

        // Alignment validation via AlignmentRegistry
        if (!alignmentRegistry.isAlignmentTargetActive(targetId)) revert TargetNotActive();
        address vaultToken = _getVaultAlignmentToken(vault);
        if (!alignmentRegistry.isTokenInTarget(targetId, vaultToken)) revert TokenNotInTarget();

        registeredVaults[vault] = true;

        vaultInfo[vault] = IMasterRegistry.VaultInfo({
            vault: vault,
            creator: creator,
            name: name,
            metadataURI: metadataURI,
            active: true,
            registeredAt: block.timestamp,
            targetId: targetId
        });

        emit VaultRegistered(vault, creator, name, targetId);
    }

    function getVaultInfo(address vault) external view override returns (VaultInfo memory) {
        if (!registeredVaults[vault]) revert NotRegistered();
        return vaultInfo[vault];
    }

    /// @dev Returns whether `vault` passes {_vaultRegistered}, the gate the graduation tithe checks.
    // slither-disable-next-line timestamp
    function isVaultRegistered(address vault) external view override returns (bool) {
        return _vaultRegistered(vault);
    }

    /// @dev Returns whether `vault` is registered, active, and bound to a still-active alignment target.
    ///
    /// Note: The two `active` flags are composed at read time rather than one being written on target
    /// deactivation, so revoking a target covers every vault of it at once. Every vault gate routes here.
    // slither-disable-next-line timestamp
    function _vaultRegistered(address vault) internal view returns (bool) {
        return registeredVaults[vault] && vaultInfo[vault].active
            && alignmentRegistry.isAlignmentTargetActive(vaultInfo[vault].targetId);
    }

    function deactivateVault(address vault) external override onlyOwner {
        if (!registeredVaults[vault]) revert NotRegistered();
        vaultInfo[vault].active = false;
        emit VaultDeactivated(vault);
    }

    // ==== Instance Vault Migration ====

    // slither-disable-next-line timestamp
    function migrateVault(address instance, address newVault) external override {
        if (msg.sender != instance) revert Unauthorized();
        if (instanceInfo[instance].instance == address(0)) revert NotRegistered();
        if (!_vaultRegistered(newVault)) revert FactoryNotActive();

        address[] storage vaults = instanceInfo[instance].vaults;
        uint256 genesisTargetId = vaultInfo[vaults[0]].targetId;
        if (vaultInfo[newVault].targetId != genesisTargetId) revert VaultMismatch();

        // Buyers paid in under the genesis vault's family (endowment or liquidity); swapping families
        // would change what the tithe is, not only where it sits.
        if (_isVaultLiquidityFamily(newVault) != _isVaultLiquidityFamily(vaults[0])) {
            revert VaultFamilyMismatch();
        }

        for (uint256 i = 0; i < vaults.length; i++) {
            if (vaults[i] == newVault) revert VaultAlreadyInArray();
        }

        vaults.push(newVault);
        emit InstanceVaultMigrated(instance, newVault, vaults.length - 1);
    }

    function getInstanceVaults(address instance) external view override returns (address[] memory) {
        return instanceInfo[instance].vaults;
    }

    function getActiveVault(address instance) external view override returns (address) {
        address[] storage vaults = instanceInfo[instance].vaults;
        if (vaults.length == 0) revert NoVaults();
        return vaults[vaults.length - 1];
    }

    // ==== Internal Helpers ====

    function _getVaultAlignmentToken(address vault) internal view returns (address) {
        (bool success, bytes memory data) = vault.staticcall(abi.encodeWithSignature("alignmentToken()"));
        if (!success || data.length < 32) revert NoAlignmentToken();
        return abi.decode(data, (address));
    }

    /// @dev Returns whether `vault`'s self-reported `vaultType()` is a liquidity family. An unknown
    /// family reverts in `RevenueSplitLib`.
    function _isVaultLiquidityFamily(address vault) internal view returns (bool) {
        return RevenueSplitLib.isLiquidityFamily(IAlignmentVault(payable(vault)).vaultType());
    }
}
