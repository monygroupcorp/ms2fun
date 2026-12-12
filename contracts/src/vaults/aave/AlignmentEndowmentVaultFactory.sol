// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { AlignmentEndowmentVault } from "./AlignmentEndowmentVault.sol";
import { IAlignmentRegistry } from "../../master/interfaces/IAlignmentRegistry.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { IFactory } from "../../interfaces/IFactory.sol";
import { CreateXSalt, ICreateX, CREATEX } from "../../shared/CreateXConstants.sol";
import { SafeOwnable } from "../../shared/SafeOwnable.sol";

/// @title AlignmentEndowmentVaultFactory
/// @notice Deploys AlignmentEndowmentVault clones (EIP-1167) via CREATE3.
///
/// @dev Note:
/// - Only the owner deploys, one vault per `(targetId, token)`.
/// - The factory owns every vault it deploys. That ownership carries the emergency position migration
///   and nothing about the community payout, which each vault reads live from the alignment registry.
/// - Each vault self-registers in the MasterRegistry under a name derived on chain and a hardcoded
///   metadata URI; neither is caller-supplied, so the roster cannot be used for phishing.
/// - The factory MUST be an active `IFactory` in the MasterRegistry to register vaults.
contract AlignmentEndowmentVaultFactory is SafeOwnable, IFactory {
    /// @dev Metadata URI of every self-registered vault.
    string constant METADATA_URI = "https://ms2.fun";

    address public immutable vaultImplementation;
    address public immutable weth;

    /// @dev The ERC-4626 every vault from this factory holds its endowment in. See the constructor
    ///      for the property it MUST have.
    address public immutable stataToken;
    address public immutable protocolTreasury;
    address public immutable masterRegistry;
    IAlignmentRegistry public immutable alignmentRegistry;

    /// @dev The canonical vault per `keccak256(abi.encode(alignmentTargetId, alignmentToken))`. The
    ///      registry dedups on vault address only, so this is what stops roster spam.
    mapping(bytes32 => address) public canonicalVault;

    /// @dev A vault for this `(targetId, token)` already exists.
    error VaultAlreadyExists();

    event VaultDeployed(address indexed vault, address indexed alignmentToken, uint256 indexed targetId);

    /// @dev Records the shared dependencies of every vault and deploys the vault implementation.
    ///
    ///      Note: `_stataToken` MUST price shares from a monotonic index, deriving `totalAssets()` from
    ///      `totalSupply()`, as Aave's static aToken does. Under an assets-over-shares price, EIP-4626's
    ///      round-up share burn ratchets the price until a redemption takes the last share over assets
    ///      still held, and the next `harvest()` splits those orphaned assets as yield. No guard catches it.
    constructor(
        // slither-disable-next-line missing-zero-check
        address _weth,
        // slither-disable-next-line missing-zero-check
        address _stataToken,
        // slither-disable-next-line missing-zero-check
        address _protocolTreasury,
        // slither-disable-next-line missing-zero-check
        address _masterRegistry,
        IAlignmentRegistry _alignmentRegistry
    ) {
        _initializeOwner(msg.sender);
        weth = _weth;
        stataToken = _stataToken;
        protocolTreasury = _protocolTreasury;
        masterRegistry = _masterRegistry;
        alignmentRegistry = _alignmentRegistry;
        vaultImplementation = address(new AlignmentEndowmentVault());
    }

    // ── IFactory ───────────────────────────────────────────────────────────────
    // A vault factory contributes no wizard component-steps, so its feature sets are empty.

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

    /// @dev Redeems `vault`'s whole principal position to `to` and decommissions it, for an Aave reserve
    ///      deprecation. Owner-only. See {AlignmentEndowmentVault.migratePosition}.
    function migrateVault(address vault, address to) external onlyOwner {
        AlignmentEndowmentVault(payable(vault)).migratePosition(to);
    }

    /// @dev Deploys, initializes and registers the vault for `(alignmentTargetId, alignmentToken)` at the
    ///      CREATE3 address of `salt`, bound to `msg.sender`. Owner-only. Reverts {VaultAlreadyExists}.
    ///      Emits a {VaultDeployed} event.
    // slither-disable-next-line reentrancy-events
    function deployVault(bytes32 salt, address alignmentToken, uint256 alignmentTargetId)
        external
        onlyOwner
        returns (address vault)
    {
        bytes32 dedupKey = keccak256(abi.encode(alignmentTargetId, alignmentToken));
        if (canonicalVault[dedupKey] != address(0)) revert VaultAlreadyExists();

        bytes memory proxyCreationCode = abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", vaultImplementation, hex"5af43d82803e903d91602b57fd5bf3"
        );
        // A permissioned salt makes CreateX guard it with `msg.sender`, so no third party can front-run it.
        bytes32 create3Salt = CreateXSalt.permissioned(address(this), msg.sender, salt);
        vault = ICreateX(CREATEX).deployCreate3(create3Salt, proxyCreationCode);

        // No payout is passed: the vault resolves its target sink from `alignmentRegistry` on every send.
        AlignmentEndowmentVault(payable(vault))
            .initialize(
                address(this), weth, stataToken, protocolTreasury, masterRegistry, alignmentToken, alignmentTargetId
            );

        canonicalVault[dedupKey] = vault;

        // The registry enforces target-active and token-in-target.
        string memory derivedName =
            string.concat(alignmentRegistry.getAlignmentTarget(alignmentTargetId).title, " Aave Endowment Vault");
        IMasterRegistry(masterRegistry).registerVault(vault, msg.sender, derivedName, METADATA_URI, alignmentTargetId);

        emit VaultDeployed(vault, alignmentToken, alignmentTargetId);
    }

    /// @dev Returns the address {deployVault} yields for `creator` and `salt`.
    function computeVaultAddress(address creator, bytes32 salt) external view returns (address) {
        bytes32 create3Salt = CreateXSalt.permissioned(address(this), creator, salt);
        return ICreateX(CREATEX).computeCreate3Address(CreateXSalt.guarded(address(this), create3Salt), CREATEX);
    }
}
