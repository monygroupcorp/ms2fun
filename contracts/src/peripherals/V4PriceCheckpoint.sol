// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolId } from "v4-core/types/PoolId.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { FullMath } from "v4-core/libraries/FullMath.sol";
import { IV4PriceCheckpoint } from "../interfaces/IV4PriceCheckpoint.sol";

/**
 * @title V4PriceCheckpoint
 * @notice A time-weighted price for Uniswap V4 pools that keep no price history of their own.
 * @dev A hookless V4 pool exposes only its current tick. This contract lets anyone write that tick
 *      down (`record`) and averages what was written (`consult`): each record's tick is weighted by
 *      the seconds it stood before the next record, and no record is weighted for more than
 *      `MAX_RECORD_WEIGHT` seconds however long it stood.
 *
 *      What this does not prevent: a record reads the pool's spot tick at the moment it is written,
 *      so a caller can move the pool, record, and move it back in one transaction. That costs the
 *      pool's swap fee on the round trip and nothing else, and the bad tick then holds its weight until
 *      the next record. A V3 pool's own oracle is immune to this because it writes the tick before
 *      the first swap of each block; nothing can be written before a hookless V4 pool's swaps. The
 *      defences here bound that attack's effect rather than prevent it:
 *
 *      - the weight cap: one sandwiched record left standing for hours weighs at most
 *        `MAX_RECORD_WEIGHT` seconds, so its share of a `window`-second average is at most
 *        `MAX_RECORD_WEIGHT / (window / 2)` (the coverage floor below) and typically
 *        `MAX_RECORD_WEIGHT / window`;
 *      - the spacing: one record per pool per `MIN_RECORD_SPACING` seconds, so history cannot be spammed
 *        out of the ring and an attacker cannot stack records in one block;
 *      - a record weighs nothing to a read in the block it was written, so a transaction that moves
 *        the pool and records cannot move its own read;
 *      - the coverage floor: a read fails unless the records in it weigh at least half the window, so
 *        a pool nobody has recorded recently fails closed instead of reporting a stale price;
 *      - the freshness bound: the record an average starts from carries up to `MAX_RECORD_WEIGHT` seconds of
 *        its tick into the read, so a read fails unless that record is at most `MAX_RECORD_WEIGHT` seconds older
 *        than the window. Without it, fresh records after a long gap would pass the coverage floor with the last
 *        record before the gap, however old, counted as a third of a 30-minute read.
 *
 *      Moving the average by a fraction `f` therefore takes either one sandwich that moves the pool by
 *      about `f / share` in log-price, or a sandwich on every record in the window. Both cost swap fees
 *      on the pool's depth, which is what the integrating fork test measures.
 *
 *      Liveness is the price of the coverage floor: a read needs records at most `MAX_RECORD_WEIGHT`
 *      seconds apart to cover its whole window, and at most `2 * MAX_RECORD_WEIGHT` to cover half. Nothing
 *      has to keep a pool recorded between reads. Whoever wants a read marks the pool first, a record every
 *      few minutes, and reads once the records reach back a window; a pool left alone goes cold and its
 *      reads fail closed until someone marks it again. The alignment vaults mark on every convert and stop
 *      without reverting while the read would fail (`ReferenceQuote.v4Ready`). Marking inside the reading
 *      transaction cannot help that read, since a record weighs nothing in its own block. `record` is
 *      permissionless and cheap, and a call inside the spacing is a no-op rather than a revert, so any number
 *      of callers can mark one pool.
 */
contract V4PriceCheckpoint is IV4PriceCheckpoint {
    using StateLibrary for IPoolManager;

    error PoolNotInitialized();
    error CheckpointWindowTooShort(uint32 window, uint32 minimum);

    event Checkpointed(bytes32 indexed poolId, int24 tick, uint32 timestamp);

    /// @notice The most seconds one record's tick is weighted for, however long it stood.
    uint32 public constant MAX_RECORD_WEIGHT = 300;
    /// @notice A pool takes at most one record per this many seconds.
    uint32 public constant MIN_RECORD_SPACING = 60;
    /// @notice Records kept per pool. At the spacing, the ring always reaches back at least
    ///         `(CAPACITY - 1) * MIN_RECORD_SPACING` seconds (2h23m), which bounds the longest window.
    uint16 public constant CAPACITY = 144;
    /// @notice Shortest window a read accepts: four full-weight records, so one record is at most half of the
    ///         coverage floor.
    uint32 public constant MIN_WINDOW = 4 * MAX_RECORD_WEIGHT;

    /// @dev `tickWeightCumulative` and `weightCumulative` sum every earlier record's capped weight, up to this
    ///      record's `timestamp` and not including its own tick.
    struct Record {
        uint32 timestamp;
        int24 tick;
        int56 tickWeightCumulative;
        uint32 weightCumulative;
    }

    /// @dev `newest` indexes the latest record; `count` is how many slots hold one.
    struct Ring {
        uint16 newest;
        uint16 count;
    }

    IPoolManager public immutable poolManager;

    mapping(bytes32 => Record[CAPACITY]) internal records;
    mapping(bytes32 => Ring) internal rings;

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
    }

    /**
     * @notice Write down `poolId`'s current tick.
     * @return written False when the pool's last record is younger than `MIN_RECORD_SPACING`; nothing is
     *         written and the call succeeds, so it is always safe to call.
     */
    function record(bytes32 poolId) external returns (bool written) {
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(PoolId.wrap(poolId));
        if (sqrtPriceX96 == 0) revert PoolNotInitialized();

        uint32 now_ = uint32(block.timestamp);
        Ring memory ring = rings[poolId];
        if (ring.count == 0) {
            records[poolId][0] = Record({ timestamp: now_, tick: tick, tickWeightCumulative: 0, weightCumulative: 0 });
            rings[poolId] = Ring({ newest: 0, count: 1 });
            emit Checkpointed(poolId, tick, now_);
            return true;
        }

        Record memory last = records[poolId][ring.newest];
        if (now_ < last.timestamp + MIN_RECORD_SPACING) return false;

        (int56 tickWeightCumulative, uint32 weightCumulative) = _extend(last, now_);
        uint16 slot = (ring.newest + 1) % CAPACITY;
        records[poolId][slot] = Record({
            timestamp: now_, tick: tick, tickWeightCumulative: tickWeightCumulative, weightCumulative: weightCumulative
        });
        rings[poolId] = Ring({ newest: slot, count: ring.count < CAPACITY ? ring.count + 1 : CAPACITY });
        emit Checkpointed(poolId, tick, now_);
        return true;
    }

    /**
     * @notice The weighted mean tick of `poolId` over the last `window` seconds.
     * @dev The average runs from the newest record at or before `now - window` to now, so it can span
     *      somewhat more than `window`, at most `window + MAX_RECORD_WEIGHT`. Reverts rather than return a price
     *      it cannot stand behind: no record old enough, a starting record older than that, or records over the
     *      span weighing less than `window / 2`.
     * @return meanTick Mean tick, rounded toward negative infinity
     * @return weight   Seconds of record weight the mean is taken over
     */
    function consult(bytes32 poolId, uint32 window) public view returns (int24 meanTick, uint32 weight) {
        if (window < MIN_WINDOW) revert CheckpointWindowTooShort(window, MIN_WINDOW);
        Ring memory ring = rings[poolId];
        uint32 now_ = uint32(block.timestamp);
        if (ring.count == 0 || now_ < window) revert CheckpointHistoryTooShort();

        (int56 tickWeightNow, uint32 weightNow) = _extend(records[poolId][ring.newest], now_);
        Record memory anchor = _newestAtOrBefore(poolId, ring, now_ - window);
        if (anchor.timestamp + MAX_RECORD_WEIGHT < now_ - window) {
            revert CheckpointHistoryStale(anchor.timestamp, now_ - window);
        }

        weight = weightNow - anchor.weightCumulative;
        if (uint256(weight) * 2 < window) revert CheckpointCoverageTooThin(weight, (uint256(window) + 1) / 2);

        int56 delta = tickWeightNow - anchor.tickWeightCumulative;
        int56 w = int56(uint56(weight));
        meanTick = int24(delta / w);
        if (delta < 0 && delta % w != 0) meanTick--;
    }

    /**
     * @notice What `baseAmount` of one side of `poolId` is worth in the other side, at the mean tick over
     *         `window`.
     * @param baseIsCurrency0 True when `baseAmount` is of the pool's currency0 (the lower address)
     */
    function quote(bytes32 poolId, uint32 window, bool baseIsCurrency0, uint256 baseAmount)
        external
        view
        returns (uint256 quoteAmount)
    {
        (int24 meanTick,) = consult(poolId, window);
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(meanTick);
        // Price is currency1 per currency0. Split as the price validator does so the square never overflows.
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * sqrtPriceX96;
            quoteAmount = baseIsCurrency0
                ? FullMath.mulDiv(ratioX192, baseAmount, 1 << 192)
                : FullMath.mulDiv(1 << 192, baseAmount, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64);
            quoteAmount = baseIsCurrency0
                ? FullMath.mulDiv(ratioX128, baseAmount, 1 << 128)
                : FullMath.mulDiv(1 << 128, baseAmount, ratioX128);
        }
    }

    /// @notice The newest record of `poolId` and how many are kept.
    function latest(bytes32 poolId) external view returns (Record memory newest, uint16 count) {
        Ring memory ring = rings[poolId];
        if (ring.count != 0) newest = records[poolId][ring.newest];
        count = ring.count;
    }

    /// @dev The cumulatives carried from `last` to `at`, weighting `last.tick` by the capped seconds it stood.
    function _extend(Record memory last, uint32 at) private pure returns (int56, uint32) {
        uint32 held = at - last.timestamp;
        uint32 w = held < MAX_RECORD_WEIGHT ? held : MAX_RECORD_WEIGHT;
        return (last.tickWeightCumulative + int56(last.tick) * int56(uint56(w)), last.weightCumulative + w);
    }

    /// @dev Binary search for the newest record with `timestamp <= target`. Timestamps rise strictly from the
    ///      oldest record to the newest, so position `i` (0 = oldest) maps to slot `(oldest + i) % CAPACITY`.
    function _newestAtOrBefore(bytes32 poolId, Ring memory ring, uint32 target)
        private
        view
        returns (Record memory found)
    {
        uint256 oldest = ring.count < CAPACITY ? 0 : (uint256(ring.newest) + 1) % CAPACITY;
        Record[CAPACITY] storage ringRecords = records[poolId];
        if (ringRecords[oldest].timestamp > target) revert CheckpointHistoryTooShort();

        uint256 lo = 0;
        uint256 hi = ring.count - 1;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (ringRecords[(oldest + mid) % CAPACITY].timestamp <= target) lo = mid;
            else hi = mid - 1;
        }
        found = ringRecords[(oldest + lo) % CAPACITY];
    }
}
