// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { Hooks } from "v4-core/libraries/Hooks.sol";
import { SafeCast } from "v4-core/libraries/SafeCast.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta } from "v4-core/types/BeforeSwapDelta.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IAlignmentVault } from "../../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../../master/interfaces/IMasterRegistry.sol";
import { IAlignmentHook } from "./IAlignmentHook.sol";

/**
 * @title UniAlignmentV4Hook
 * @notice Uniswap v4 hook that takes an ETH tithe on every swap of its one pool and forwards it to the
 *         alignment vault, credited to the launch's fixed `benefactor`.
 * @dev Note:
 *      - v4 applies a beforeSwap return delta to the specified currency and an afterSwap one to the
 *        unspecified currency. So beforeSwap tithes the two ETH-specified shapes (1: exact-input ETH buy,
 *        4: exact-output ETH-out sell) and afterSwap the two ETH-unspecified ones (2: exact-output ETH
 *        buy, 3: exact-input token sell).
 *      - The tithe is priced on ETH the swap moved. Shapes 2 and 3 take `hookFeeBips` of the realised
 *        delta; shapes 1 and 4 take it of the named leg, and afterSwap reverts unless the pool filled
 *        that leg whole.
 *      - `hookFeeBips` is immutable. `lpFeeRate` is owner-set, capped at {MAX_CONFIGURABLE_LP_FEE}.
 *      - A failed vault forward queues the ETH in {queuedFees}; once the registry retires `vault`, the
 *        tithe can be halted and the queue rescued to another curated vault.
 */
contract UniAlignmentV4Hook is IAlignmentHook, ReentrancyGuard, Ownable {
    using Hooks for IHooks;
    using SafeCast for uint256;
    using SafeCast for int128;

    error InvalidAddress();
    error HookFeeTooHigh();
    /// @notice The constructor's `_initialLpFeeRate` is above {MAX_CONFIGURABLE_LP_FEE}.
    error LpFeeTooHigh();
    error PoolCurrency0MustBeNativeETH();
    /// @notice The `PoolKey` this hook was called for is not the pool it was deployed to serve.
    error PoolNotBound();
    error InvalidTickSpacing();
    /// @notice `setLpFeeRate` was given a rate above {MAX_CONFIGURABLE_LP_FEE}.
    error RateTooHigh();
    error NoQueuedFees();
    error VaultStillRegistered();
    error VaultNotRegistered();
    error TitheNotHalted();
    /// @notice The pool did not move the whole ETH leg the swapper named, so the tithe `beforeSwap`
    ///         charged against that name is worth more than `hookFeeBips` of the ETH that moved.
    /// @dev Reachable only on the two shapes where ETH is the SPECIFIED currency; see `afterSwap`.
    error NamedEthLegNotFilled();

    /// @notice The highest LP fee this hook will ever charge, in v4 fee units (1_000_000 = 100%,
    ///         so 10_000 = 1%), the top of Uniswap's standard fee ladder.
    ///
    /// @dev Note: Whoever holds `setLpFeeRate` prices the next swap, and v4's own bound (100%) is a pool
    ///      nobody can trade, so the ceiling keeps the pool tradeable whoever holds the key. A constant
    ///      rather than a constructor argument, so whoever calls the hook factory cannot choose it.
    uint24 public constant MAX_CONFIGURABLE_LP_FEE = 10_000;

    IPoolManager public immutable poolManager;
    IAlignmentVault public immutable vault;
    address public immutable weth;

    /// @notice The registry that says whether `vault` is still a vault the protocol curates.
    /// @dev The hook's only signal that `vault` is gone for good: a failed forward cannot tell a
    ///      transient revert from a permanent one, and the protocol owner retires a vault with
    ///      `deactivateVault`.
    IMasterRegistry public immutable masterRegistry;

    /// @notice The project instance credited for this pool's swap-fee contributions; immutable.
    /// @dev Note: Not the per-swap `sender`, which in v4 is the router that called `swap()`, never the
    ///      trader; crediting it would let a self-routing swapper farm benefactor credit.
    address public immutable benefactor;

    /// @notice Hook fee in basis points; immutable (100 = 1%)
    uint256 public immutable hookFeeBips;

    /// @notice The alignment token that must be `currency1` of the pool this hook serves.
    /// @dev Part of the `PoolKey` binding; see {_requireBoundPool}.
    address public immutable poolToken;

    /// @notice The tick spacing of the pool this hook serves. See {poolToken}.
    int24 public immutable poolTickSpacing;

    /// @notice LP fee rate; owner-configurable, overrides the pool's fee via beforeSwap
    uint24 public lpFeeRate;

    event AlignmentFeeCollected(uint256 ethAmount, address indexed benefactor);
    event AlignmentFeeQueued(uint256 ethAmount, address indexed benefactor);
    event QueuedFeesForwarded(uint256 ethAmount);
    event TitheHalted(address indexed vault);
    event TitheResumed(address indexed vault);
    event QueuedFeesRescued(address indexed fromVault, address indexed toVault, uint256 ethAmount);
    event LpFeeRateUpdated(uint24 newRate);

    /// @notice ETH held in hook pending retry after a failed vault.receiveContribution call
    uint256 public queuedFees;

    /// @notice While true the swap tithe is not charged at all: no take, no fee delta, nothing queued.
    /// @dev Set only while the registry says `vault` is unregistered, cleared only while it says it is
    ///      registered. Stored so the swap path pays an SLOAD rather than a registry call.
    bool public titheHalted;

    constructor(
        IPoolManager _poolManager,
        IAlignmentVault _vault,
        address _weth,
        address _owner,
        address _benefactor,
        uint256 _hookFeeBips,
        uint24 _initialLpFeeRate,
        IMasterRegistry _masterRegistry,
        address _poolToken,
        int24 _poolTickSpacing
    ) {
        if (address(_poolManager) == address(0)) revert InvalidAddress();
        if (address(_vault) == address(0)) revert InvalidAddress();
        if (_weth == address(0)) revert InvalidAddress();
        if (_owner == address(0)) revert InvalidAddress();
        if (_benefactor == address(0)) revert InvalidAddress();
        if (address(_masterRegistry) == address(0)) revert InvalidAddress();
        // `currency0` is native ETH, so a zero `currency1` would bind a pool of one currency twice.
        if (_poolToken == address(0)) revert InvalidAddress();
        // v4 requires 1 <= tickSpacing <= 32767; a hook bound to a key outside that could never serve
        // any pool.
        if (_poolTickSpacing <= 0 || _poolTickSpacing > 32767) revert InvalidTickSpacing();
        if (_hookFeeBips > 10000) revert HookFeeTooHigh();
        // The same ceiling `setLpFeeRate` enforces, so no pool is untradeable from its first block.
        if (_initialLpFeeRate > MAX_CONFIGURABLE_LP_FEE) revert LpFeeTooHigh();

        _initializeOwner(_owner);
        poolManager = _poolManager;
        vault = _vault;
        weth = _weth;
        benefactor = _benefactor;
        hookFeeBips = _hookFeeBips;
        lpFeeRate = _initialLpFeeRate;
        masterRegistry = _masterRegistry;
        poolToken = _poolToken;
        poolTickSpacing = _poolTickSpacing;

        // Validate hook permissions — beforeSwap + afterSwap with return delta
        Hooks.validateHookPermissions(
            IHooks(address(this)),
            Hooks.Permissions({
                beforeInitialize: false,
                afterInitialize: false,
                beforeAddLiquidity: false,
                afterAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: true,
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            })
        );
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        _;
    }

    /// @dev Reverts unless `key` is the pool this hook serves: native-ETH `currency0`, `poolToken`, the
    ///      dynamic-fee flag and `poolTickSpacing`; v4 itself pins `hooks`.
    ///
    ///      Note: Whoever calls `initialize` chooses the key, so without this anyone could open a second
    ///      pool on this hook and have its swaps credited to this launch. The bound fields are constructor
    ///      arguments, so a hook for another pool is a different hook at a different address.
    function _requireBoundPool(PoolKey calldata key) private view {
        if (Currency.unwrap(key.currency0) != address(0)) revert PoolCurrency0MustBeNativeETH();
        if (Currency.unwrap(key.currency1) != poolToken) revert PoolNotBound();
        if (key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) revert PoolNotBound();
        if (key.tickSpacing != poolTickSpacing) revert PoolNotBound();
    }

    /**
     * @dev Returns `lpFeeRate` as the dynamic LP-fee override and, on shapes 1 and 4 (ETH specified),
     *      takes `hookFeeBips` of `|amountSpecified|` in ETH, returned as a positive specified delta.
     *      Reverts {PoolNotBound} for any other pool. Emits {AlignmentFeeCollected} or {AlignmentFeeQueued}.
     *
     *      Note: v4 adds the delta to the swapped amount, so shape 1 swaps `feeAmount` less ETH in and
     *      shape 4 swaps `feeAmount` more ETH out. Neither flips the exact-in/exact-out type, so v4's
     *      `HookDeltaExceedsSwapAmount` cannot trip.
     */
    // slither-disable-next-line reentrancy-events
    function beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        // Must be the pool this hook was deployed for, whole key (afterSwap makes the same check).
        _requireBoundPool(key);

        uint24 feeOverride = lpFeeRate | LPFeeLibrary.OVERRIDE_FEE_FLAG;

        // ETH is the specified currency exactly when (amountSpecified < 0) == zeroForOne (shapes 1 and 4).
        // A halted tithe skips the tax: with the vault off the registry there is no destination.
        if (!titheHalted && (params.amountSpecified < 0) == params.zeroForOne) {
            uint256 ethSpecified =
                params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
            uint256 feeAmount = (ethSpecified * hookFeeBips) / 10000; // round down: favors swapper
            if (feeAmount > 0) {
                _collectAndForward(key.currency0, feeAmount);
                // Positive specified delta: v4 moves the swapped amount by feeAmount and credits the
                // hook feeAmount on currency0, cancelling the take's debt.
                return (IHooks.beforeSwap.selector, toBeforeSwapDelta(feeAmount.toInt128(), int128(0)), feeOverride);
            }
        }

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, feeOverride);
    }

    /**
     * @dev On shapes 2 and 3 (ETH unspecified), takes `hookFeeBips` of the ETH the swap moved and returns
     *      it as the unspecified delta. On shapes 1 and 4, takes nothing and reverts {NamedEthLegNotFilled}
     *      unless the pool filled the leg beforeSwap priced the tithe on. Reverts {PoolNotBound} for any
     *      other pool.
     *
     *      Note: A short fill reverts because it cannot be reconciled: the specified-currency credit was
     *      fixed in beforeSwap, and this callback's delta lands on the token, so no ETH can go back.
     */
    // slither-disable-next-line reentrancy-events
    function afterSwap(
        address, /* sender — v4 passes the router/locker, not the trader; we credit the fixed benefactor */
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, int128) {
        _requireBoundPool(key);

        // Shapes 1 and 4 were tithed in beforeSwap; here that tithe is only held to its fill.
        bool ethIsSpecified = (params.amountSpecified < 0) == params.zeroForOne;
        if (ethIsSpecified) {
            if (!titheHalted) _requireNamedEthLegFilled(params, delta);
            return (IHooks.afterSwap.selector, int128(0));
        }
        if (titheHalted) {
            return (IHooks.afterSwap.selector, int128(0));
        }

        int128 amount0 = delta.amount0();
        uint256 ethMoved = amount0 < 0 ? uint256(uint128(-amount0)) : uint256(uint128(amount0));
        uint256 feeAmount = (ethMoved * hookFeeBips) / 10000; // round down: favors swapper

        if (feeAmount > 0) {
            _collectAndForward(key.currency0, feeAmount);
            return (IHooks.afterSwap.selector, feeAmount.toInt128());
        }

        return (IHooks.afterSwap.selector, int128(0));
    }

    /**
     * @dev Reverts {NamedEthLegNotFilled} if `|delta.amount0()|` falls short of the ETH leg beforeSwap
     *      handed the pool, `|amountSpecified| -/+ feeAmount` for exact input / exact output. A no-op
     *      when the fee rounds to zero.
     */
    function _requireNamedEthLegFilled(IPoolManager.SwapParams calldata params, BalanceDelta delta) private view {
        uint256 ethNamed =
            params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        // Recomputed from `params` and an immutable, so no transient slot carries it between callbacks.
        uint256 feeAmount = (ethNamed * hookFeeBips) / 10000;
        if (feeAmount == 0) return; // nothing was charged, so nothing can have been over-charged

        uint256 ethLeg = params.amountSpecified < 0 ? ethNamed - feeAmount : ethNamed + feeAmount;
        int128 amount0 = delta.amount0();
        uint256 ethFilled = amount0 < 0 ? uint256(uint128(-amount0)) : uint256(uint128(amount0));
        if (ethFilled < ethLeg) revert NamedEthLegNotFilled();
    }

    /// @dev Takes `feeAmount` of ETH from the PoolManager and forwards it to `vault` credited to
    ///      `benefactor`, emitting {AlignmentFeeCollected}. If the vault reverts, adds it to {queuedFees}
    ///      and emits {AlignmentFeeQueued}. The caller's returned delta cancels the take's debt.
    function _collectAndForward(Currency currency0, uint256 feeAmount) internal {
        poolManager.take(currency0, address(this), feeAmount);
        (bool ok,) = address(vault).call{ value: feeAmount }(
            abi.encodeCall(IAlignmentVault.receiveContribution, (currency0, feeAmount, benefactor))
        );
        if (ok) {
            emit AlignmentFeeCollected(feeAmount, benefactor);
        } else {
            queuedFees += feeAmount;
            emit AlignmentFeeQueued(feeAmount, benefactor);
        }
    }

    /// @dev Forwards {queuedFees} to `vault`, credited to `benefactor`. Permissionless. Reverts if nothing
    ///      is queued, if the registry has retired `vault`, or if the vault reverts. Emits {QueuedFeesForwarded}.
    ///
    ///      Note: Disjoint from {rescueQueuedFees}: this is the only exit while `vault` is curated.
    function flushQueuedFees() external nonReentrant {
        uint256 amount = queuedFees;
        if (amount == 0) revert NoQueuedFees();
        if (!masterRegistry.isVaultRegistered(address(vault))) revert VaultNotRegistered();
        queuedFees = 0;
        vault.receiveContribution{ value: amount }(Currency.wrap(address(0)), amount, benefactor);
        emit QueuedFeesForwarded(amount);
    }

    /// @dev Sets {titheHalted}. Permissionless; reverts {VaultStillRegistered} unless the registry has
    ///      retired `vault`. Emits {TitheHalted}.
    function haltTithe() external {
        if (masterRegistry.isVaultRegistered(address(vault))) revert VaultStillRegistered();
        titheHalted = true;
        emit TitheHalted(address(vault));
    }

    /// @dev Clears {titheHalted}. Permissionless; reverts {VaultNotRegistered} unless the registry lists
    ///      `vault` again. Emits {TitheResumed}.
    function resumeTithe() external {
        if (!masterRegistry.isVaultRegistered(address(vault))) revert VaultNotRegistered();
        titheHalted = false;
        emit TitheResumed(address(vault));
    }

    /**
     * @dev Forwards {queuedFees} to `destinationVault`, credited to `benefactor`. Owner-only. Reverts if
     *      nothing is queued, `vault` is still registered, the tithe is not halted, or `destinationVault`
     *      is not registered. Emits {QueuedFeesRescued}.
     *
     *      Note: Not a sweep: the ETH can only reach a curated vault, never the owner or treasury.
     */
    function rescueQueuedFees(address destinationVault) external onlyOwner nonReentrant {
        uint256 amount = queuedFees;
        if (amount == 0) revert NoQueuedFees();
        if (masterRegistry.isVaultRegistered(address(vault))) revert VaultStillRegistered();
        if (!titheHalted) revert TitheNotHalted();
        if (!masterRegistry.isVaultRegistered(destinationVault)) revert VaultNotRegistered();
        queuedFees = 0;
        IAlignmentVault(payable(destinationVault)).receiveContribution{ value: amount }(
            Currency.wrap(address(0)), amount, benefactor
        );
        emit QueuedFeesRescued(address(vault), destinationVault, amount);
    }

    /// @dev Sets {lpFeeRate} to `_rate`, in v4 fee units. Owner-only. Reverts {RateTooHigh} above
    ///      {MAX_CONFIGURABLE_LP_FEE}. Emits {LpFeeRateUpdated}.
    function setLpFeeRate(uint24 _rate) external onlyOwner {
        if (_rate > MAX_CONFIGURABLE_LP_FEE) revert RateTooHigh();
        lpFeeRate = _rate;
        emit LpFeeRateUpdated(_rate);
    }

    // ============================================
    // Unused Hook Implementations (Stub Methods)
    // ============================================

    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        return IHooks.beforeInitialize.selector;
    }

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        return IHooks.afterInitialize.selector;
    }

    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return IHooks.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return IHooks.beforeDonate.selector;
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return IHooks.afterDonate.selector;
    }

    /// @notice Receive ETH from poolManager.take() before forwarding to vault
    receive() external payable { }
}
