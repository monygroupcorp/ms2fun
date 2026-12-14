// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { CurrencySettler } from "../libraries/v4/CurrencySettler.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

/**
 * @title AlignmentHookSwapRouter
 * @notice Trades a graduated Uniswap-V4 pool whose key carries an alignment hook.
 *
 * @dev Note:
 *      - A hooked graduation pool's key names the hook and `LPFeeLibrary.DYNAMIC_FEE_FLAG`. The app's
 *        aggregator builds V4 keys with `hooks: address(0)`, so it cannot reach these pools; hookless
 *        pools belong to it.
 *      - One pool per call, no balance kept between calls, and only the shape the hook binds to:
 *        `currency0` native ETH, `currency1` the graduated token.
 *      - Settlement follows the returned delta, which folds in the hook's tithe, not the requested
 *        amount; settling the request would leave the unlock unbalanced.
 *      - Every swap uses the extreme price-limit sentinel for its direction. On the shapes the hook
 *        tithes in `beforeSwap`, a short fill reverts `NamedEthLegNotFilled`, so a caller bounds price
 *        impact with `amountLimit`, never `sqrtPriceLimitX96`.
 */
contract AlignmentHookSwapRouter is IUnlockCallback {
    using CurrencySettler for Currency;

    /// @notice The V4 singleton this router settles against. Fixed at construction.
    IPoolManager public immutable poolManager;

    /// @dev Transient slot of the swap latch, set while this router's own unlock is open. An arbitrary
    ///      constant, chosen to collide with no slot another contract in the same transaction reserves.
    ///
    ///      Note: A second check: V4 already calls back only the address that called `unlock`.
    uint256 private constant SWAPPING_SLOT = 0x9b3a1f0e2c5d47a8b6e0d31f8c7a25b4e91d6038fa4c72e5d80b1a3c6f9e4d20;

    /// @dev `unlockCallback` reached by anything but the pool manager this router was built against.
    error NotPoolManager();
    /// @dev The callback was reached without this router having opened the unlock.
    error NotSwapping();
    /// @dev `deadline` has passed.
    error Expired();
    /// @dev Exact-in received less than `amountLimit`, or exact-out spent more than it.
    error Slippage();
    /// @dev `amount` was zero — a swap of nothing is a caller mistake, not a no-op worth gas.
    error ZeroAmount();
    /// @dev `amount` does not fit V4's signed `amountSpecified`, so the cast would flip its sign.
    error AmountTooLarge();
    /// @dev The key is not the ETH/token shape the alignment hook binds to.
    error PoolNotNativeEth();
    /// @dev The key names no hook. Those pools belong to the aggregator, not here.
    error PoolHasNoHook();

    /// @dev What `swap` hands the callback. `payer` funds the input leg; `to` receives the output.
    struct SwapCallbackData {
        PoolKey key;
        bool zeroForOne;
        int256 amountSpecified;
        address payer;
        address to;
    }

    constructor(address _poolManager) {
        poolManager = IPoolManager(_poolManager);
    }

    /**
     * @dev Swaps on hooked pool `key` (its full key, hook and dynamic fee included): ETH for the token
     *      when `zeroForOne`, else the reverse. `amount` is the exact input, or the exact output when
     *      `exactOut`. Delivers the output to `to`, refunds unused ETH to the caller, and returns
     *      `amountIn` (tithe included) and `amountOut`. Reverts after `deadline`, and {Slippage} past a
     *      non-zero `amountLimit` (minimum out, or maximum in when `exactOut`); zero disables the check.
     */
    function swap(
        PoolKey calldata key,
        bool zeroForOne,
        bool exactOut,
        uint256 amount,
        uint256 amountLimit,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut) {
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0) revert ZeroAmount();

        // ETH already here before this call (forced in by `selfdestruct` or a block reward), excluded so
        // the refund below is this trade's change, not a sweep.
        uint256 resting = address(this).balance - msg.value;
        if (!key.currency0.isAddressZero()) revert PoolNotNativeEth();
        // No hook whitelist: the payer is `msg.sender` and the router holds nothing, so a hostile hook
        // can spend only the caller's own funds within `amountLimit`.
        if (address(key.hooks) == address(0)) revert PoolHasNoHook();

        // V4 sign convention: negative is exact input, positive exact output. An `amount` at or above
        // 2**255 would wrap the cast and flip the type.
        if (amount > uint256(type(int256).max)) revert AmountTooLarge();
        int256 amountSpecified = exactOut ? int256(amount) : -int256(amount);

        assembly ("memory-safe") {
            tstore(SWAPPING_SLOT, 1)
        }

        (amountIn, amountOut) = abi.decode(
            poolManager.unlock(
                abi.encode(
                    SwapCallbackData({
                        key: key, zeroForOne: zeroForOne, amountSpecified: amountSpecified, payer: msg.sender, to: to
                    })
                )
            ),
            (uint256, uint256)
        );

        assembly ("memory-safe") {
            tstore(SWAPPING_SLOT, 0)
        }

        if (amountLimit != 0) {
            if (exactOut ? amountIn > amountLimit : amountOut < amountLimit) revert Slippage();
        }

        // ETH sent beyond what the swap owed. Underflow reverts: a swap that settled more than
        // `msg.value` drew on resting ETH that is not the caller's
        // (`test_drawingOnStrandedEthRevertsTheWholeTrade`).
        uint256 change = address(this).balance - resting;
        if (change != 0) SafeTransferLib.safeTransferETH(msg.sender, change);
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        uint256 swapping;
        assembly ("memory-safe") {
            swapping := tload(SWAPPING_SLOT)
        }
        if (swapping == 0) revert NotSwapping();

        SwapCallbackData memory data = abi.decode(rawData, (SwapCallbackData));

        // No price limit of its own: the bound is `amountLimit`, and a sqrt-price bound on top of it
        // would return a partial fill instead of reverting. The extremes are the "no limit" sentinels.
        BalanceDelta delta = poolManager.swap(
            data.key,
            IPoolManager.SwapParams({
                zeroForOne: data.zeroForOne,
                amountSpecified: data.amountSpecified,
                sqrtPriceLimitX96: data.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );

        // Each leg is settled on its own sign, not the requested direction: a hook holding both return
        // deltas can move either side, so which currency is owed is not assumed.
        (uint256 paid0, uint256 got0) = _settleLeg(data.key.currency0, delta.amount0(), data.payer, data.to);
        (uint256 paid1, uint256 got1) = _settleLeg(data.key.currency1, delta.amount1(), data.payer, data.to);

        return abi.encode(paid0 + paid1, got0 + got1);
    }

    /// @dev Settles a negative `amount` of `currency` from `payer` (ETH from this router's balance) and
    ///      returns it as `paid`, or takes a positive one to `to` and returns it as `got`.
    function _settleLeg(Currency currency, int128 amount, address payer, address to)
        private
        returns (uint256 paid, uint256 got)
    {
        if (amount < 0) {
            paid = uint256(uint128(-amount));
            // Native ETH is settled from the value this router is already holding for the caller;
            // the token leg is pulled from the payer, who has approved this router for it.
            currency.settle(poolManager, currency.isAddressZero() ? address(this) : payer, paid, false);
        } else if (amount > 0) {
            got = uint256(uint128(amount));
            currency.take(poolManager, to, got, false);
        }
    }
}
