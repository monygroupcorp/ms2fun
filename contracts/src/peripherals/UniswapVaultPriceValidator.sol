// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IVaultPriceValidator } from "../interfaces/IVaultPriceValidator.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolId } from "v4-core/types/PoolId.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { LiquidityAmounts } from "../libraries/v4/LiquidityAmounts.sol";
import { FullMath } from "v4-core/libraries/FullMath.sol";

// ========== External Protocol Interfaces ==========

/// @notice Uniswap V3 Factory interface
interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @notice Uniswap V3 Pool interface
interface IUniswapV3Pool {
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
    function liquidity() external view returns (uint128);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/// @notice The ZAMM checkpoint surface a kind-1 reference is read through.
/// @dev Hand-written; the implementation is `peripherals/ZAMMReferenceCheckpoint.sol`.
interface IZAMMTwapCheckpoint {
    function token() external view returns (address);
    function currentCumulative() external view returns (uint256 cumulative, uint32 timestamp);
    function observationAtLeast(uint32 window) external view returns (uint256 cumulative, uint32 timestamp);
}

/// @notice Sizes alignment-vault zap-ins and quotes token value in ETH against Uniswap V3 TWAPs and
/// ZAMM checkpoints.
///
/// @dev Note:
/// - A spot price is manipulable within a block, so a swap proportion is checked against a V3 TWAP,
///   when one exists, on price and on proportion, and is always clamped to [35%, 65%].
/// - A missing pinned reference reverts {ReferenceTwapUnavailable}; a quote never fails open to 0.
contract UniswapVaultPriceValidator is IVaultPriceValidator {
    using StateLibrary for IPoolManager;

    /// @dev The spot swap proportion is more than 5% (5e16) from the TWAP proportion.
    error SwapProportionDeviationTooHigh();
    /// @dev The caller's spot price is further from the V3 TWAP than `maxPriceDeviationBps` allows.
    error SpotTwapPriceDeviationTooHigh();
    /// @dev The pinned reference could not produce a usable TWAP.
    error ReferenceTwapUnavailable();
    /// @dev `kind` passed to {quoteEthForTokensVia} is not a supported pool family (0 and 1 are).
    error UnsupportedPoolKind(uint8 kind);
    /// @dev `v3Factory` is codeless, or `maxPriceDeviationBps` is outside (0, 10_000].
    ///
    /// Note: A codeless factory is a misconfiguration and reverts; a real factory with no pool for a
    /// token is expected and yields no TWAP.
    error PriceValidatorMisconfigured();

    /// @dev The WETH address V3 pools are paired against.
    address public immutable weth;
    /// @dev The Uniswap V3 factory scanned for TWAP references.
    address public immutable v3Factory;
    /// @dev The Uniswap V4 pool manager.
    address public immutable poolManager;
    /// @dev Max spot-vs-TWAP price deviation, in bps of price.
    uint256 public immutable maxPriceDeviationBps;
    /// @dev TWAP window for V3 price queries, in seconds. Defaults to 30 minutes.
    uint32 public immutable twapSecondsAgo;

    /// @dev Minimum in-range liquidity a V3 pool needs to serve as the TWAP reference. A dust pool's
    /// cumulatives can be set for the cost of a wei of liquidity, so it is skipped.
    ///
    /// Note: The value has no on-chain anchor: a meaningful WETH pool sits orders of magnitude above
    /// it, a dust pool far below.
    uint128 private constant MIN_REFERENCE_LIQUIDITY = 1e15;

    constructor(
        // slither-disable-next-line missing-zero-check
        address _weth,
        // slither-disable-next-line missing-zero-check
        address _v3Factory,
        // slither-disable-next-line missing-zero-check
        address _poolManager,
        uint256 _maxPriceDeviationBps,
        uint32 _twapSecondsAgo
    ) {
        // Zero would revert every conversion; above 100% the band is wider than the `sqrtDiff > refSqrt`
        // reject in `_requireSpotWithinTwapBand` can express.
        if (_maxPriceDeviationBps == 0 || _maxPriceDeviationBps > 10_000) revert PriceValidatorMisconfigured();
        weth = _weth;
        v3Factory = _v3Factory;
        poolManager = _poolManager;
        maxPriceDeviationBps = _maxPriceDeviationBps;
        twapSecondsAgo = _twapSecondsAgo == 0 ? 1800 : _twapSecondsAgo;
    }

    // --- IVaultPriceValidator ---

    /// @inheritdoc IVaultPriceValidator
    function quoteEthForTokensVia(address pool, uint8 kind, uint32 window, address token, uint256 amount)
        external
        view
        override
        returns (uint256)
    {
        if (kind > 1) revert UnsupportedPoolKind(kind);
        if (amount == 0) return 0;

        // window == 0 falls back to the validator's configured TWAP window (constructor-guaranteed non-zero).
        uint32 win = window == 0 ? twapSecondsAgo : window;

        if (kind == 1) return (amount * _zammTwapEthPerToken(pool, win, token)) / 1e18;

        int56 tickCumulativeDelta = _pinnedTwapTickDelta(pool, kind, win);

        // Token ordering is canonical (token0 = lower address) on a Uniswap V3 factory, so WETH is token0
        // iff `weth < token` — no token0() call needed.
        (bool ok, uint256 ethPerToken) = _ethPerTokenFromTwapDelta(tickCumulativeDelta, win, weth < token);

        // A zero / unusable price means the pinned pool cannot serve as a reference; never return 0.
        if (!ok) revert ReferenceTwapUnavailable();

        return (amount * ethPerToken) / 1e18;
    }

    /// @dev Returns the tick-cumulative delta over `window` from the pinned V3 `pool`. Reverts
    /// {ReferenceTwapUnavailable} on any failure. Kind 0 only.
    function _pinnedTwapTickDelta(
        address pool,
        uint8,
        /* kind */
        uint32 window
    )
        private
        view
        returns (int56)
    {
        // try/catch does not trap the compiler's extcodesize pre-check, so a codeless pool is checked here.
        if (pool.code.length == 0) revert ReferenceTwapUnavailable();

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;

        try IUniswapV3Pool(pool).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            return tickCumulatives[1] - tickCumulatives[0];
        } catch {
            revert ReferenceTwapUnavailable();
        }
    }

    /// @dev Returns ETH per `token` (1e18-scaled), averaged over a ZAMM checkpoint's cumulative price
    /// from the newest observation at least `window` old to now. Reverts {ReferenceTwapUnavailable} on
    /// any failure or a zero price.
    ///
    /// Note: The current end extends the accumulator only for the time since the pool last updated, so
    /// a swap in this block carries no weight.
    function _zammTwapEthPerToken(address checkpoint, uint32 window, address token)
        private
        view
        returns (uint256 ethPerToken)
    {
        if (checkpoint.code.length == 0) revert ReferenceTwapUnavailable();
        IZAMMTwapCheckpoint cp = IZAMMTwapCheckpoint(checkpoint);
        uint256 cumulativeNow;
        uint32 timeNow;
        uint256 cumulativeThen;
        uint32 timeThen;
        try cp.token() returns (address t) {
            if (t != token) revert ReferenceTwapUnavailable();
        } catch {
            revert ReferenceTwapUnavailable();
        }
        try cp.currentCumulative() returns (uint256 c, uint32 t) {
            (cumulativeNow, timeNow) = (c, t);
        } catch {
            revert ReferenceTwapUnavailable();
        }
        try cp.observationAtLeast(window) returns (uint256 c, uint32 t) {
            (cumulativeThen, timeThen) = (c, t);
        } catch {
            revert ReferenceTwapUnavailable();
        }
        uint256 averageX112;
        unchecked {
            // Accumulators and timestamps wrap, as in ZAMM; the differences are exact across a wrap.
            uint32 elapsed = timeNow - timeThen;
            if (elapsed == 0) revert ReferenceTwapUnavailable();
            averageX112 = (cumulativeNow - cumulativeThen) / elapsed;
        }
        ethPerToken = FullMath.mulDiv(averageX112, 1e18, 1 << 112);
        if (ethPerToken == 0) revert ReferenceTwapUnavailable();
    }

    /// @dev Converts a tick-cumulative delta over `window` into a 1e18-scaled ETH-per-token price.
    /// Returns `ok = false` when the price rounds to zero.
    function _ethPerTokenFromTwapDelta(int56 tickCumulativeDelta, uint32 window, bool token0IsWeth)
        private
        pure
        returns (bool ok, uint256 ethPerToken)
    {
        int24 meanTick = _meanTickFromCumulativeDelta(tickCumulativeDelta, window);
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(meanTick);
        return _priceFromSqrtPriceX96(sqrtPriceX96, token0IsWeth);
    }

    /// @dev Returns `delta / window` rounded toward negative infinity, the Uniswap V3 TWAP mean tick.
    function _meanTickFromCumulativeDelta(int56 delta, uint32 window) private pure returns (int24 meanTick) {
        meanTick = int24(delta / int56(uint56(window)));
        if (delta < 0 && (delta % int56(uint56(window)) != 0)) meanTick--;
    }

    /// @dev Returns the 1e18-scaled ETH-per-token price for a Q64.96 sqrt price, inverting the pool's
    /// token1/token0 price when WETH is token0. Returns `ok = false` when the price rounds to zero.
    /// Uses the same overflow-safe 512-bit split as {_tokenValueInEth}.
    function _priceFromSqrtPriceX96(uint160 sqrtPriceX96, bool token0IsWeth)
        private
        pure
        returns (bool ok, uint256 ethPerToken)
    {
        uint256 rawPrice;
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
            rawPrice = FullMath.mulDiv(ratioX192, 1e18, 1 << 192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64);
            rawPrice = FullMath.mulDiv(ratioX128, 1e18, 1 << 128);
        }
        if (rawPrice == 0) return (false, 0);

        ethPerToken = token0IsWeth ? (1e18 * 1e18) / rawPrice : rawPrice;
        if (ethPerToken == 0) return (false, 0);
        return (true, ethPerToken);
    }

    /// @inheritdoc IVaultPriceValidator
    // slither-disable-next-line unused-return
    function calculateSwapProportion(
        address token,
        int24 tickLower,
        int24 tickUpper,
        address _poolManager,
        bytes32 poolId
    ) external view override returns (uint256 proportionToSwap) {
        // No LP position yet (zero ticks): balanced 50:50 entry.
        if (tickLower == 0 && tickUpper == 0) {
            return 5e17; // 50%
        }

        // A poolManager without code (mock address) gets the balanced entry.
        if (_poolManager.code.length == 0) {
            return 5e17;
        }

        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(IPoolManager(_poolManager), PoolId.wrap(poolId));

        // A V4 alignment pool is native-ETH-paired, so ETH is currency0. The TWAP cross-check reads its
        // own ordering off the V3 pool it queries.
        return _swapProportionFromSqrtPrice(token, tickLower, tickUpper, sqrtPriceX96, true);
    }

    /// @inheritdoc IVaultPriceValidator
    function calculateSwapProportionFromSqrtPrice(
        address token,
        int24 tickLower,
        int24 tickUpper,
        uint160 sqrtPriceX96,
        bool ethIsCurrency0
    ) external view override returns (uint256 proportion) {
        return _swapProportionFromSqrtPrice(token, tickLower, tickUpper, sqrtPriceX96, ethIsCurrency0);
    }

    /// @dev Returns the guarded swap proportion at `sqrtPriceX96`: checked against the V3 TWAP by
    /// {_requireSpotWithinTwapBand} and {_applyProportionGuards}, then clamped. A zero or out-of-range
    /// spot returns the balanced 5e17.
    function _swapProportionFromSqrtPrice(
        address token,
        int24 tickLower,
        int24 tickUpper,
        uint160 sqrtPriceX96,
        bool ethIsCurrency0
    ) private view returns (uint256) {
        if (sqrtPriceX96 == 0) {
            return 5e17;
        }

        (bool spotValid, uint256 spotProportion) =
            _computeProportionFromSqrtPrice(sqrtPriceX96, ethIsCurrency0, tickLower, tickUpper);
        if (!spotValid) {
            return 5e17;
        }

        // Each proportion is computed on the ordering of the pool it came from: the spot on the caller's
        // `ethIsCurrency0`, the TWAP on the V3 pool's. Proportions on opposite numeraires are not
        // comparable.
        (uint160 twapSqrtPrice, bool twapEthIsCurrency0) = _getTwapSqrtPriceX96(token);
        bool twapValid = false;
        uint256 twapProportion = 0;
        if (twapSqrtPrice != 0) {
            // Not conditioned on `twapValid`: an invalid TWAP proportion is itself one sign of a wrong price.
            _requireSpotWithinTwapBand(sqrtPriceX96, twapSqrtPrice, twapEthIsCurrency0 == ethIsCurrency0);

            // The range is stated in the caller's pool. When the TWAP pool orders the pair the other way,
            // inverting the price maps tick `t` to `-t`, so the range becomes `[-tickUpper, -tickLower]`.
            (int24 twapLower, int24 twapUpper) =
                twapEthIsCurrency0 == ethIsCurrency0 ? (tickLower, tickUpper) : (-tickUpper, -tickLower);
            (twapValid, twapProportion) =
                _computeProportionFromSqrtPrice(twapSqrtPrice, twapEthIsCurrency0, twapLower, twapUpper);
        }

        return _applyProportionGuards(spotProportion, twapValid, twapProportion);
    }

    /// @dev Returns `spotProportion` clamped to [35%, 65%]. Reverts {SwapProportionDeviationTooHigh}
    /// when `twapValid` and the two proportions differ by more than 5e16.
    ///
    /// Note: Both guards are blind on a full-range position, whose proportion is 5e17 at every price;
    /// {_requireSpotWithinTwapBand} is the guard that binds there. These serve bounded ranges.
    function _applyProportionGuards(uint256 spotProportion, bool twapValid, uint256 twapProportion)
        internal
        pure
        returns (uint256)
    {
        if (twapValid) {
            uint256 diff =
                spotProportion > twapProportion ? spotProportion - twapProportion : twapProportion - spotProportion;
            if (diff > 5e16) revert SwapProportionDeviationTooHigh();
        }

        if (spotProportion < 35e16) spotProportion = 35e16;
        if (spotProportion > 65e16) spotProportion = 65e16;
        return spotProportion;
    }

    /// @dev Reverts {SpotTwapPriceDeviationTooHigh} unless the spot price is within
    /// `maxPriceDeviationBps` of the TWAP price. `sameOrdering` false reads the TWAP in the other
    /// numeraire.
    ///
    /// Note: Measured on price, not on the sqrt, which would admit a band about twice its label. Holds
    /// for every position shape, unlike the proportion guards.
    function _requireSpotWithinTwapBand(uint160 spotSqrtPriceX96, uint160 twapSqrtPriceX96, bool sameOrdering)
        private
        view
    {
        uint256 spotSqrt = spotSqrtPriceX96;
        // The reciprocal price's sqrt is `2**192 / s`, exact to one ulp; tick space would round to a whole
        // tick, the very unit of the band.
        uint256 refSqrt = sameOrdering ? uint256(twapSqrtPriceX96) : (uint256(1) << 192) / uint256(twapSqrtPriceX96);

        uint256 sqrtDiff = spotSqrt > refSqrt ? spotSqrt - refSqrt : refSqrt - spotSqrt;
        // A sqrt gap wider than the reference is a price over 4x it, past any band the 10000 bps cap
        // admits. Rejecting it here also keeps the next line inside a uint256.
        if (sqrtDiff > refSqrt) revert SpotTwapPriceDeviationTooHigh();
        // |P_s - P_r| / P_r == |s_s - s_r| * (s_s + s_r) / s_r^2. Divided by the reference in one
        // full-width step so the s^2 term never has to fit in a word; what remains is <= 3 * s_r.
        uint256 scaledPriceDiff = FullMath.mulDiv(sqrtDiff, spotSqrt + refSqrt, refSqrt);
        if (scaledPriceDiff * 10_000 > refSqrt * maxPriceDeviationBps) revert SpotTwapPriceDeviationTooHigh();
    }

    /// @dev Returns the fraction (1e18-scaled) of pending ETH to swap into the token for a zap-in to the
    /// `[tickLower, tickUpper]` position at `sqrtPriceX96`: the token leg's ETH value over the total.
    /// Returns `(false, 0)` when both legs are zero.
    ///
    /// Note: With E pending, s swapped and P tokens per ETH, `(E - s) / (s*P) = amount0 / amount1` gives
    /// `s/E = tokenValueInEth / (ethValue + tokenValueInEth)`, which is 5e17 at every price for a full
    /// range. The ordering comes from the caller: a WETH pool's ETH leg can be currency1.
    function _computeProportionFromSqrtPrice(
        uint160 sqrtPriceX96,
        bool ethIsCurrency0,
        int24 tickLower,
        int24 tickUpper
    ) internal pure returns (bool valid, uint256 proportion) {
        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        (uint256 amount0, uint256 amount1) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, 1e18);

        uint256 ethValue = ethIsCurrency0 ? amount0 : amount1;
        uint256 tokenAmount = ethIsCurrency0 ? amount1 : amount0;

        // Value the token leg in ETH so both legs share one numeraire.
        uint256 tokenValueInEth = _tokenValueInEth(sqrtPriceX96, tokenAmount, ethIsCurrency0);

        uint256 denom = ethValue + tokenValueInEth;
        if (denom == 0) {
            return (false, 0);
        }

        proportion = FullMath.mulDiv(tokenValueInEth, 1e18, denom);
        if (proportion > 1e18) proportion = 1e18;
        return (true, proportion);
    }

    /// @dev Returns the ETH value of `tokenAmount` at `sqrtPriceX96`: divided by the pool price when ETH
    /// is currency0, multiplied by it otherwise. Uses the Uniswap `OracleLibrary.getQuoteAtTick` split
    /// so `sqrtPriceX96**2` never overflows.
    function _tokenValueInEth(uint160 sqrtPriceX96, uint256 tokenAmount, bool ethIsCurrency0)
        private
        pure
        returns (uint256)
    {
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
            return ethIsCurrency0
                ? FullMath.mulDiv(1 << 192, tokenAmount, ratioX192)
                : FullMath.mulDiv(ratioX192, tokenAmount, 1 << 192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64);
            return ethIsCurrency0
                ? FullMath.mulDiv(1 << 128, tokenAmount, ratioX128)
                : FullMath.mulDiv(ratioX128, tokenAmount, 1 << 128);
        }
    }

    /// @dev Returns the TWAP sqrt price of the first `weth`/`token` V3 pool, across the 0.3%, 0.05% and 1%
    /// tiers, that clears {MIN_REFERENCE_LIQUIDITY} and has the observation history, with that pool's
    /// `ethIsCurrency0`. Returns a zero price when none does. Reverts {PriceValidatorMisconfigured}
    /// for a codeless `v3Factory`.
    function _getTwapSqrtPriceX96(address token) private view returns (uint160, bool ethIsCurrency0) {
        if (v3Factory.code.length == 0) revert PriceValidatorMisconfigured();
        ethIsCurrency0 = weth < token;

        uint24[3] memory feeTiers = [uint24(3000), uint24(500), uint24(10000)];
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapSecondsAgo;
        secondsAgos[1] = 0;

        for (uint256 i = 0; i < feeTiers.length; i++) {
            address pool = IUniswapV3Factory(v3Factory).getPool(weth, token, feeTiers[i]);
            if (pool == address(0)) continue;

            // Depth gate: a dust pool's `observe` cumulatives are attacker-controlled.
            try IUniswapV3Pool(pool).liquidity() returns (uint128 liq) {
                if (liq < MIN_REFERENCE_LIQUIDITY) continue;
            } catch {
                continue;
            }

            try IUniswapV3Pool(pool).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
                int56 delta = tickCumulatives[1] - tickCumulatives[0];
                return
                    (TickMath.getSqrtPriceAtTick(_meanTickFromCumulativeDelta(delta, twapSecondsAgo)), ethIsCurrency0);
            } catch { }
        }

        return (0, ethIsCurrency0);
    }
}
