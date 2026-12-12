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
 * @dev A graduated collection's pool carries a hook once `alignmentHookFactory` is set, with a dynamic
 *      fee the hook's `beforeSwap` prices per swap; the app's own aggregator cannot name a hook in its V4
 *      entry point (and on mainnet is a third party's deployment), so this router ships from this repo's
 *      source on every network instead, trading exactly the pool shape the hook binds to (native-ETH
 *      `currency0`, the graduated token `currency1`) and nothing else. It holds one pool's delta per
 *      call, no standing approvals, and no balance between calls, settling whatever
 *      `IPoolManager.swap` reports rather than the amount requested — the hook moves part of that delta
 *      itself, so the two rarely match.
 *
 *      Every swap names the extreme `sqrtPriceLimitX96` sentinel for its direction rather than a
 *      caller-chosen one: on the two shapes where the hook's tithe is priced on the ETH the caller
 *      named (before the pool fills it), a binding limit could leave the pool filling only part of
 *      that leg while the tithe is already charged on the whole of it, with no way to refund the
 *      difference — so the swap reverts `NamedEthLegNotFilled` instead of partial-filling. `amountLimit`
 *      is the real price-impact cap here, checked against the tithed result in a currency the caller
 *      chose.
 */
contract AlignmentHookSwapRouter is IUnlockCallback {
    using CurrencySettler for Currency;

    /// @notice The V4 singleton this router settles against. Fixed at construction.
    IPoolManager public immutable poolManager;

    /// @dev Transient latch proving the callback below belongs to an unlock this contract opened.
    ///      `msg.sender == poolManager` already implies it, because V4 calls back only the address that
    ///      called `unlock`; the latch is a second check costing two gas. The slot is `uint256(keccak256("AlignmentHookSwapRouter.swapping")) - 1`, written as a
    ///      literal because inline assembly cannot read a computed constant, and namespaced so it
    ///      cannot collide with a transient slot another contract in the same frame reserves.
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

    /// @dev What `swap` hands the callback. `payer` funds the input leg and receives any ETH
    ///      refund; `to` receives the output. They are separate because the app sells on behalf of
    ///      the connected wallet and may direct proceeds elsewhere.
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
     * @notice Swap against a hooked ETH/token V4 pool.
     * @param key         The pool's FULL key, hook and dynamic fee included. The caller reads it
     *                    from the deployer module rather than assembling it from a fee tier.
     * @param zeroForOne  True to spend ETH for the token, false to sell the token for ETH.
     * @param exactOut    False to spend exactly `amount`, true to receive exactly `amount`.
     * @param amount      The exact side's amount, in the input currency when `exactOut` is false
     *                    and in the output currency when it is true.
     * @param amountLimit Exact-in: the minimum output that makes the trade acceptable. Exact-out:
     *                    the maximum input. Zero disables the check, which is how a quote is taken
     *                    by simulation; a live trade should always carry one.
     * @param to          Recipient of the output leg.
     * @param deadline    Latest block timestamp at which this may execute.
     * @return amountIn   Input actually paid, the hook's tithe included.
     * @return amountOut  Output actually delivered to `to`.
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

        // ETH already here before this call, so the refund below is bounded to this trade's own change.
        // Nothing this router does leaves ETH here: the manager pays a sell's ETH leg straight to `to`,
        // and with no `receive()` an ordinary send reverts. ETH can still arrive unbidden (`selfdestruct`,
        // a block reward), so a bare `address(this).balance` refund would hand the next trader whatever
        // collected that way. Same as the aggregator's `_restingEth`: a refund is change, not a sweep.
        uint256 resting = address(this).balance - msg.value;
        // The hook refuses a key whose currency0 is not native ETH; checking here keeps the failure
        // legible rather than a hook error deeper in.
        if (!key.currency0.isAddressZero()) revert PoolNotNativeEth();
        // Only the zero hook is refused, with no whitelist of alignment hooks: `payer` is
        // `msg.sender`, this router holds no balance and no standing approval of anyone else's, and a
        // non-zero `amountLimit` bounds both directions. A hostile hook can spend only the caller's own
        // funds within the caller's bound, the same exposure as naming a hostile pool on any router.
        if (address(key.hooks) == address(0)) revert PoolHasNoHook();

        // `amountSpecified` is V4's sign convention: negative is an exact input, positive an exact
        // output. `amount` is unsigned here and `exactOut` says which. An unchecked cast of an `amount`
        // at or above 2**255 wraps negative and silently turns an exact-output request into an
        // exact-input one, so the range is checked here.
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

        // ETH the caller sent beyond what the swap owed: the whole of `msg.value` on a token sell, and on
        // an exact-output buy the overpayment the caller could not size because the hook's cut is priced
        // inside the swap.
        //
        // The subtraction reverts on underflow, which is stricter than the aggregator's
        // `zRouter._changeOver` (clamps at zero, so a trade drawing on resting ETH succeeds and pays its
        // caller nothing back). A swap that settled more ETH than `msg.value` can only have taken the
        // difference from resting ETH that is somebody else's, so the whole transaction unwinds.
        // `test_drawingOnStrandedEthRevertsTheWholeTrade` pins it.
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

    /**
     * @dev Pay or collect one currency according to the sign of its delta.
     * @return paid Amount owed to the manager and settled, zero if this leg was a credit.
     * @return got  Amount taken from the manager to `to`, zero if this leg was a debt.
     */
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
