// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IZAMM, ZAMMAlignmentVault } from "./ZAMMAlignmentVault.sol";
import { IVaultPriceValidator } from "../../interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../master/interfaces/IAlignmentRegistry.sol";
import { IFactory } from "../../interfaces/IFactory.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { CreateXSalt, ICreateX, CREATEX } from "../../shared/CreateXConstants.sol";
import { SafeOwnable } from "../../shared/SafeOwnable.sol";

/// @title ZAMMAlignmentVaultFactory
/// @notice Deploys ZAMMAlignmentVault clones via CREATE3. No peripherals — just zamm + zRouter singletons.
///         The factory owns every vault it deploys, so post-deploy pool-key wiring routes through
///         setVaultPoolKey (onlyOwner), mirroring UniAlignmentVaultFactory.
///         Vault creation is owner-gated: only the protocol may deploy a vault for an approved,
///         active alignment target. The factory self-registers each vault in the MasterRegistry
///         with an on-chain-derived name and a factory-hardcoded metadataURI — neither is
///         caller-supplied, closing the roster-phishing vector (mirrors AlignmentEndowmentVaultFactory).
contract ZAMMAlignmentVaultFactory is SafeOwnable, IFactory {
    /// @notice Factory-hardcoded metadataURI for every self-registered vault — NOT caller-supplied, so
    ///         it cannot be weaponised for roster phishing. Mirrors AlignmentEndowmentVaultFactory.
    string constant METADATA_URI = "https://ms2.fun";

    address public immutable vaultImplementation;
    address public immutable zamm;
    address public immutable zRouter;
    /// @notice Canonical WETH threaded into every deployed vault as the ETH-transfer fallback rail
    ///         the same house WETH the other vault factories receive.
    address public immutable weth;
    address public immutable protocolTreasury;
    /// @notice Oracle/TWAP validator wired into every deployed vault. The vault's swap floor is
    ///         inert when this is address(0), so a live deployment passes the shared validator.
    IVaultPriceValidator public immutable defaultPriceValidator;
    /// @notice Registry wired into every deployed vault; source of the DAO-pinned canonical
    ///         ReferencePool the vault's anti-sandwich floor reads (mirrors UniAlignmentVaultFactory).
    IAlignmentRegistry public immutable alignmentRegistry;
    /// @notice The registry each deployed vault self-registers in.
    address public immutable masterRegistry;
    /// @notice Acquirer wired into every vault deployed from now on. Storage, not immutable: the owner
    ///         rotates it with `setDefaultAcquirer`, and existing vaults with `setVaultAcquirer`.
    address public defaultAcquirer;

    /// @notice The single canonical vault per `(alignmentTargetId, alignmentToken)` pair. The registry
    ///         dedups on vault ADDRESS only, which does not stop N distinct vaults for the same
    ///         (target, token); this mapping closes that roster-spam vector (mirrors AlignmentEndowmentVaultFactory).
    mapping(bytes32 => address) public canonicalVault;

    event VaultDeployed(address indexed vault, address indexed alignmentToken);
    event DefaultAcquirerUpdated(address indexed acquirer);

    error InvalidAddress();
    /// @notice A vault for this `(targetId, token)` already exists (see `canonicalVault`).
    error VaultAlreadyExists();

    constructor(
        address _zamm,
        address _zRouter,
        address _weth,
        address _protocolTreasury,
        IVaultPriceValidator _defaultPriceValidator,
        IAlignmentRegistry _alignmentRegistry,
        // slither-disable-next-line missing-zero-check
        address _masterRegistry,
        address _defaultAcquirer
    ) {
        if (_defaultAcquirer == address(0)) revert InvalidAddress();
        zamm = _zamm;
        zRouter = _zRouter;
        weth = _weth;
        protocolTreasury = _protocolTreasury;
        defaultPriceValidator = _defaultPriceValidator;
        alignmentRegistry = _alignmentRegistry;
        masterRegistry = _masterRegistry;
        defaultAcquirer = _defaultAcquirer;
        vaultImplementation = address(new ZAMMAlignmentVault());
        _initializeOwner(msg.sender);
    }

    // ── IFactory ───────────────────────────────────────────────────────────────
    // The MasterRegistry gates factory registration on `protocol() != address(0)`. A vault factory
    // contributes no wizard component-steps, so its feature sets are empty (mirrors
    // AlignmentEndowmentVaultFactory / ERC721AuctionFactory).

    /// @inheritdoc IFactory
    function protocol() external view returns (address) {
        return owner();
    }

    /// @inheritdoc IFactory
    function features() external pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    /// @inheritdoc IFactory
    function requiredFeatures() external pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    /// @notice Deploy a new ZAMM-backed vault clone via CREATE3
    /// @dev onlyOwner. A vault binds itself to an alignment target, so creation is a protocol act.
    ///      `salt` stays bound to `msg.sender`, which under this gate is the owner.
    /// @param salt CREATE3 deployment salt for deterministic vanity address
    /// @param alignmentToken The token this vault aligns to
    /// @param alignmentTargetId The alignment target this vault is bound to (keys the reference-pool lookup)
    /// @param poolKey ZAMM pool key for the ETH/alignmentToken pool
    /// @return vault Address of the deployed vault clone
    function deployVault(
        bytes32 salt,
        address alignmentToken,
        uint256 alignmentTargetId,
        IZAMM.PoolKey calldata poolKey
    ) external onlyOwner returns (address vault) {
        // Dedup: one canonical vault per (target, token). The registry only dedups on vault address,
        // so this guard is what stops N vaults per (target, token) from spamming the roster.
        bytes32 dedupKey = keccak256(abi.encode(alignmentTargetId, alignmentToken));
        if (canonicalVault[dedupKey] != address(0)) revert VaultAlreadyExists();

        bytes memory proxyCreationCode = abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", vaultImplementation, hex"5af43d82803e903d91602b57fd5bf3"
        );
        // CreateX reads its front-run guard off the SHAPE of this salt: first 20 bytes the caller,
        // 21st byte 0x00, and the guard becomes keccak256(msg.sender, salt), which no third party can
        // reproduce. See CreateXSalt.
        bytes32 create3Salt = CreateXSalt.permissioned(address(this), msg.sender, salt);
        vault = ICreateX(CREATEX).deployCreate3(create3Salt, proxyCreationCode);
        ZAMMAlignmentVault(payable(vault))
            .initialize(
                zamm,
                zRouter,
                weth,
                alignmentToken,
                poolKey,
                protocolTreasury,
                address(defaultPriceValidator),
                alignmentRegistry,
                alignmentTargetId
            );

        // The factory is the vault owner, so it wires the acquirer after initialize.
        ZAMMAlignmentVault(payable(vault)).setAcquirer(defaultAcquirer);

        canonicalVault[dedupKey] = vault;

        // Self-register in the MasterRegistry with an on-chain-derived name (never caller-supplied) and
        // the factory-hardcoded metadataURI, the same pattern as AlignmentEndowmentVaultFactory. Requires
        // this factory to be an active IFactory in the MasterRegistry (see MasterRegistryV1.registerVault).
        string memory derivedName =
            string.concat(alignmentRegistry.getAlignmentTarget(alignmentTargetId).title, " ZAMM LP Vault");
        IMasterRegistry(masterRegistry).registerVault(vault, msg.sender, derivedName, METADATA_URI, alignmentTargetId);

        emit VaultDeployed(vault, alignmentToken);
    }

    /// @notice Set the ZAMM pool key on a vault deployed by this factory.
    /// @dev The factory is the owner of every vault it deploys, so pool-key wiring routes through
    ///      the factory. onlyOwner (the deployer/protocol) prevents a front-runner from wiring a
    ///      manipulated pool before the real key is set.
    /// @param vault Address of the vault (must have been deployed by this factory)
    /// @param poolKey The ZAMM pool key to configure on the vault
    function setVaultPoolKey(address vault, IZAMM.PoolKey calldata poolKey) external onlyOwner {
        ZAMMAlignmentVault(payable(vault)).setPoolKey(poolKey);
    }

    /// @notice Rotate the price validator on a vault deployed by this factory.
    /// @dev The factory owns every vault it deploys, so the vault's onlyOwner setPriceValidator is
    ///      only reachable here. onlyOwner, so a compromised anti-manipulation validator can be rotated.
    /// @param vault Address of the vault (must have been deployed by this factory)
    /// @param validator The price validator to set on the vault
    function setVaultPriceValidator(address vault, address validator) external onlyOwner {
        ZAMMAlignmentVault(payable(vault)).setPriceValidator(validator);
    }

    /// @notice Re-point the 1% protocol-cut destination on a vault deployed by this factory.
    /// @dev The vault's `setProtocolTreasury` is onlyOwner and the factory is the owner, so this
    ///      passthrough is the only way to call it. The destination is the protocol's own treasury,
    ///      never a community's sink, which is read live from the alignment registry and has no
    ///      setter anywhere.
    /// @param vault Address of the vault (must have been deployed by this factory)
    /// @param treasury The protocol treasury to set on the vault
    function setVaultProtocolTreasury(address vault, address treasury) external onlyOwner {
        ZAMMAlignmentVault(payable(vault)).setProtocolTreasury(treasury);
    }

    /// @notice Set the acquirer every vault deployed from now on is wired with.
    /// @dev Existing vaults keep theirs until rotated with `setVaultAcquirer`.
    /// @param acquirer The acquirer contract; never zero
    function setDefaultAcquirer(address acquirer) external onlyOwner {
        if (acquirer == address(0)) revert InvalidAddress();
        defaultAcquirer = acquirer;
        emit DefaultAcquirerUpdated(acquirer);
    }

    /// @notice Rotate the acquirer on a vault deployed by this factory.
    /// @dev The factory owns every vault it deploys, so the vault's onlyOwner setAcquirer is only
    ///      reachable here. A routing defect is repaired by deploying a new acquirer and rotating to it.
    /// @param vault Address of the vault (must have been deployed by this factory)
    /// @param acquirer The acquirer to set on the vault; never zero
    function setVaultAcquirer(address vault, address acquirer) external onlyOwner {
        ZAMMAlignmentVault(payable(vault)).setAcquirer(acquirer);
    }

    /// @notice Set the maximum allowed price deviation on a vault deployed by this factory.
    /// @dev onlyOwner passthrough — the factory owns the vault. Mirrors setVaultPoolKey.
    /// @param vault Address of the vault (must have been deployed by this factory)
    /// @param bps Deviation in basis points
    function setVaultMaxPriceDeviationBps(address vault, uint256 bps) external onlyOwner {
        ZAMMAlignmentVault(payable(vault)).setMaxPriceDeviationBps(bps);
    }

    /// @notice Preview the deterministic address for a given salt
    function computeVaultAddress(address creator, bytes32 salt) external view returns (address) {
        bytes32 create3Salt = CreateXSalt.permissioned(address(this), creator, salt);
        return ICreateX(CREATEX).computeCreate3Address(CreateXSalt.guarded(address(this), create3Salt), CREATEX);
    }
}
