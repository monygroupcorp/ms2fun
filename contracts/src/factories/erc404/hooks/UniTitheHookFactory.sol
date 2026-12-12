// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Ownable } from "solady/auth/Ownable.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IAlignmentVault } from "../../../interfaces/IAlignmentVault.sol";
import { IAlignmentHookFactory } from "./IAlignmentHookFactory.sol";
import { HookAddressMiner } from "./HookAddressMiner.sol";
import { UniAlignmentV4Hook } from "./UniAlignmentV4Hook.sol";
import { IMasterRegistry } from "../../../master/interfaces/IMasterRegistry.sol";

/// @title UniTitheHookFactory
/// @notice Deploys one `UniAlignmentV4Hook` (the ETH swap-tithe hook) per graduation, at a Uniswap v4
/// permission-bit-valid address.
///
/// @dev Note:
/// - Deploys with raw CREATE2, not CREATE3: v4 encodes hook permissions in the low 14 bits of the
///   address, and `HookAddressMiner.mineSalt` evaluates the raw CREATE2 formula.
/// - The hook constructor's `validateHookPermissions()` is the on-chain guard against a bad address.
/// - Each hook's owner holds `setLpFeeRate` and `rescueQueuedFees` on it for life. {hookOwner} is
///   owner-settable, not immutable, so it can move from the deploying key to governance.
/// - One parameterization yields one hook: {deployedHook} keys on the init-code hash, not the mined
///   address, which varies with the block.
contract UniTitheHookFactory is IAlignmentHookFactory, Ownable {
    /// @dev Uniswap v4 PoolManager the deployed hooks bind to.
    IPoolManager public immutable poolManager;

    /// @dev WETH address passed to each deployed hook.
    address public immutable weth;

    /// @dev Master registry passed to each deployed hook, which reads it to learn that its `vault` was
    /// retired with `deactivateVault` and stop taxing.
    address public immutable masterRegistry;

    /// @dev Owner stamped into each hook deployed from here on.
    ///
    /// Note: Part of the init-code hash, so changing it changes the identity of later hooks. A deployed
    /// hook's owner moves only through that hook's own ownership handover.
    address public hookOwner;

    /// @dev Required permission bits (0xCC = beforeSwap|afterSwap|beforeSwapReturnDelta|afterSwapReturnDelta).
    uint160 public constant REQUIRED_FLAGS = HookAddressMiner.ULTRA_ALIGNMENT_HOOK_FLAGS;

    /// @dev Forbidden permission bits: every other hook flag.
    uint160 public constant FORBIDDEN_FLAGS = HookAddressMiner.ULTRA_ALIGNMENT_FORBIDDEN_FLAGS;

    /// @dev The hook already deployed for an init-code hash, which commits to the creation code and all
    /// ten constructor arguments.
    ///
    /// Note: Keyed on identity because the mine's start varies per block: an address-only check would
    /// find empty code at a new candidate and deploy a duplicate.
    mapping(bytes32 initCodeHash => address hook) public deployedHook;

    /// @dev A constructor argument or `newHookOwner` is the zero address.
    error InvalidAddress();

    /// @dev {hookOwner} changed from `previousHookOwner` to `newHookOwner`.
    event HookOwnerUpdated(address indexed previousHookOwner, address indexed newHookOwner);

    /// @dev Emitted for every hook this factory deploys.
    event AlignmentHookDeployed(
        address indexed hook, address indexed vault, address indexed benefactor, uint256 hookFeeBips, uint24 lpFeeRate
    );

    /// @dev {deployHook} returned an existing hook. A distinct topic from {AlignmentHookDeployed}.
    event AlignmentHookAdopted(
        address indexed hook, address indexed vault, address indexed benefactor, uint256 hookFeeBips, uint24 lpFeeRate
    );

    constructor(IPoolManager _poolManager, address _weth, address _hookOwner, address _masterRegistry) {
        if (address(_poolManager) == address(0)) revert InvalidAddress();
        if (_weth == address(0)) revert InvalidAddress();
        if (_hookOwner == address(0)) revert InvalidAddress();
        if (_masterRegistry == address(0)) revert InvalidAddress();
        poolManager = _poolManager;
        weth = _weth;
        hookOwner = _hookOwner;
        masterRegistry = _masterRegistry;
        _initializeOwner(msg.sender);
        emit HookOwnerUpdated(address(0), _hookOwner);
    }

    /// @dev Sets {hookOwner} for hooks deployed after this call. Owner only. Reverts {InvalidAddress}
    /// for zero. Emits {HookOwnerUpdated}.
    function setHookOwner(address newHookOwner) external onlyOwner {
        if (newHookOwner == address(0)) revert InvalidAddress();
        emit HookOwnerUpdated(hookOwner, newHookOwner);
        hookOwner = newHookOwner;
    }

    /// @inheritdoc IAlignmentHookFactory
    function deployHook(
        IAlignmentVault vault,
        address benefactor,
        uint256 hookFeeBips,
        uint24 lpFeeRate,
        address poolToken,
        int24 poolTickSpacing
    ) external returns (address hook) {
        // Creation code ++ abi.encode(the ten constructor args, in order), as `new` below assembles it.
        bytes32 initCodeHash = HookAddressMiner.computeInitCodeHash(
            type(UniAlignmentV4Hook).creationCode,
            address(poolManager),
            address(vault),
            weth,
            hookOwner,
            benefactor,
            hookFeeBips,
            lpFeeRate,
            masterRegistry,
            poolToken,
            poolTickSpacing
        );

        // Anyone can call this with arguments derivable from public state, so the hook may already
        // exist; adopt it rather than revert on a CREATE2 collision and leave the pool un-graduatable.
        // The hash names the pool too, so a pre-deploy can only be this graduation's own hook.
        address adopted = deployedHook[initCodeHash];
        if (adopted != address(0)) {
            emit AlignmentHookAdopted(adopted, address(vault), benefactor, hookFeeBips, lpFeeRate);
            return adopted;
        }

        // A block-derived start, so a mine that does not fit in one block scans a different window on
        // retry. A proposer's influence over `prevrandao` only changes which valid address is found.
        uint256 startOffset = uint256(keccak256(abi.encode(block.prevrandao, block.number, initCodeHash)));

        // Expected hit for 0xCC is ~2^14 iterations, well inside `SCAN_WINDOW`; exhausting it reverts
        // `NoValidSaltFound`, retryable next block.
        (bytes32 salt, address predicted) =
            HookAddressMiner.mineSalt(address(this), initCodeHash, REQUIRED_FLAGS, FORBIDDEN_FLAGS, startOffset);

        // Only this factory, with this init code, can occupy `predicted`, so code there is this hook.
        if (predicted.code.length != 0) {
            deployedHook[initCodeHash] = predicted;
            emit AlignmentHookAdopted(predicted, address(vault), benefactor, hookFeeBips, lpFeeRate);
            return predicted;
        }

        // Lands on `predicted` by construction (same deployer, salt and init code); the tests assert it.
        hook = address(
            new UniAlignmentV4Hook{ salt: salt }(
                poolManager,
                vault,
                weth,
                hookOwner,
                benefactor,
                hookFeeBips,
                lpFeeRate,
                IMasterRegistry(masterRegistry),
                poolToken,
                poolTickSpacing
            )
        );

        deployedHook[initCodeHash] = hook;
        emit AlignmentHookDeployed(hook, address(vault), benefactor, hookFeeBips, lpFeeRate);
    }

    /// @inheritdoc IAlignmentHookFactory
    function hookFlags() external pure returns (uint160 required, uint160 forbidden) {
        return (REQUIRED_FLAGS, FORBIDDEN_FLAGS);
    }
}
