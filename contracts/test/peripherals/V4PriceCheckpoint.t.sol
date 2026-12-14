// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { V4PriceCheckpoint } from "../../src/peripherals/V4PriceCheckpoint.sol";
import { IV4PriceCheckpoint } from "../../src/interfaces/IV4PriceCheckpoint.sol";
import { MockSlot0Manager } from "../mocks/MockSlot0Manager.sol";

contract V4PriceCheckpointTest is Test {
    V4PriceCheckpoint internal checkpoint;
    MockSlot0Manager internal manager;

    bytes32 internal constant POOL = keccak256("pool");
    uint32 internal constant WINDOW = 3600;
    uint32 internal constant CAP = 300;

    function setUp() public {
        vm.warp(1_700_000_000);
        manager = new MockSlot0Manager();
        checkpoint = new V4PriceCheckpoint(IPoolManager(address(manager)));
    }

    /// @dev Record at `tick` now, then every `spacing` seconds `n` more times.
    function _recordEvery(int24 tick, uint256 spacing, uint256 n) internal {
        manager.setTick(tick);
        checkpoint.record(POOL);
        for (uint256 i; i < n; i++) {
            vm.warp(vm.getBlockTimestamp() + spacing);
            checkpoint.record(POOL);
        }
    }

    function test_ConstantPrice_MeanIsThatTick() public {
        _recordEvery(-12_345, CAP, 13);
        (int24 meanTick, uint32 weight) = checkpoint.consult(POOL, WINDOW);
        assertEq(meanTick, -12_345);
        assertEq(weight, WINDOW, "records every cap seconds cover the window fully");
    }

    function test_RecordInsideSpacing_IsANoop() public {
        manager.setTick(10);
        assertTrue(checkpoint.record(POOL));
        vm.warp(vm.getBlockTimestamp() + 59);
        assertFalse(checkpoint.record(POOL));
        (, uint16 count) = checkpoint.latest(POOL);
        assertEq(count, 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        assertTrue(checkpoint.record(POOL));
    }

    /// @notice A transaction that moves the pool and records cannot move its own read.
    function test_RecordThisBlock_WeighsNothingToThisBlocksRead() public {
        _recordEvery(0, CAP, 12);
        vm.warp(vm.getBlockTimestamp() + CAP);
        manager.setTick(50_000);
        assertTrue(checkpoint.record(POOL));
        (int24 meanTick,) = checkpoint.consult(POOL, WINDOW);
        assertEq(meanTick, 0);
    }

    /// @notice One record left standing twice the cap weighs the cap, not the time it stood.
    function test_RecordStandingPastTheCap_WeighsTheCap() public {
        _recordEvery(0, CAP, 12);
        vm.warp(vm.getBlockTimestamp() + CAP);
        manager.setTick(10_000);
        checkpoint.record(POOL); // T: the outlier
        vm.warp(vm.getBlockTimestamp() + 2 * CAP);
        _recordEvery(0, CAP, 9); // T+600 .. T+3300
        vm.warp(vm.getBlockTimestamp() + CAP); // now = T+3600

        (int24 meanTick, uint32 weight) = checkpoint.consult(POOL, WINDOW);
        // Span [T, now]: outlier 300s (not 600) + ten honest stretches of 300s.
        assertEq(weight, 3300);
        assertEq(meanTick, int24(int256(10_000 * 300) / 3300)); // 909; uncapped it would be 1666
    }

    function test_NobodyRecorded_FailsClosed() public {
        _recordEvery(0, CAP, 12);
        uint32 last = uint32(vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        vm.expectRevert(
            abi.encodeWithSelector(
                IV4PriceCheckpoint.CheckpointHistoryStale.selector, last, uint32(vm.getBlockTimestamp()) - WINDOW
            )
        );
        checkpoint.consult(POOL, WINDOW);
    }

    /// @notice Fresh records after a long gap do not carry the last record before the gap into the read. Without
    ///         the freshness bound, three fresh records and the week-old one would pass the coverage floor of a
    ///         half-hour read, with a week-old price as a third of it.
    function test_RecordBeforeAGap_IsStaleNotUsed() public {
        uint32 window = 1800;
        _recordEvery(5000, CAP, 6);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        _recordEvery(0, CAP, 2); // t0, t0 + 300, t0 + 600
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert();
        checkpoint.consult(POOL, window);
        try checkpoint.consult(POOL, window) { }
        catch (bytes memory reason) {
            assertEq(bytes4(reason), IV4PriceCheckpoint.CheckpointHistoryStale.selector);
        }

        // A window after the first fresh record, the read starts there and is the fresh price alone.
        vm.warp(vm.getBlockTimestamp() + window - 2 * CAP - 1);
        (int24 meanTick, uint32 weight) = checkpoint.consult(POOL, window);
        assertEq(meanTick, 0);
        assertEq(weight, 3 * CAP, "three records five minutes apart are the least a half-hour read takes");
    }

    function test_SparseRecords_FailClosed() public {
        // A record every 15 minutes covers 300 of every 900 seconds: a third, under the half the read needs.
        _recordEvery(0, 900, 8);
        vm.expectRevert();
        checkpoint.consult(POOL, WINDOW);
    }

    function test_NoHistory_Reverts() public {
        vm.expectRevert(IV4PriceCheckpoint.CheckpointHistoryTooShort.selector);
        checkpoint.consult(POOL, WINDOW);

        _recordEvery(0, CAP, 5); // 25 minutes of records, an hour asked for
        vm.expectRevert(IV4PriceCheckpoint.CheckpointHistoryTooShort.selector);
        checkpoint.consult(POOL, WINDOW);
    }

    function test_WindowUnderFourRecords_Reverts() public {
        _recordEvery(0, CAP, 13);
        vm.expectRevert(abi.encodeWithSelector(V4PriceCheckpoint.CheckpointWindowTooShort.selector, 1199, 1200));
        checkpoint.consult(POOL, 1199);
    }

    function test_UninitialisedPool_RefusesARecord() public {
        manager.setUninitialised(true);
        vm.expectRevert(V4PriceCheckpoint.PoolNotInitialized.selector);
        checkpoint.record(POOL);
    }

    /// @notice After the ring wraps, the binary search and the cumulatives agree with a direct sum.
    function testFuzz_MatchesADirectSum(uint256 seed, uint16 nRaw, uint32 windowRaw) public {
        uint256 n = bound(nRaw, 30, 400);
        uint32 window = uint32(bound(windowRaw, checkpoint.MIN_WINDOW(), 7200));
        uint256[] memory ts = new uint256[](n);
        int24[] memory ticks = new int24[](n);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            if (i > 0) vm.warp(vm.getBlockTimestamp() + 60 + (seed % 300)); // 60..359s apart
            ticks[i] = int24(int256(seed >> 128) % 200_000 - 100_000);
            ts[i] = vm.getBlockTimestamp();
            manager.setTick(ticks[i]);
            assertTrue(checkpoint.record(POOL));
        }
        vm.warp(vm.getBlockTimestamp() + (seed % 200));

        // Newest record at or before now - window, among the ones the ring still holds.
        uint256 oldestKept = n > 144 ? n - 144 : 0;
        uint256 target = vm.getBlockTimestamp() - window;
        if (ts[oldestKept] > target) {
            vm.expectRevert(IV4PriceCheckpoint.CheckpointHistoryTooShort.selector);
            checkpoint.consult(POOL, window);
            return;
        }
        uint256 a = oldestKept;
        while (a + 1 < n && ts[a + 1] <= target) a++;
        if (ts[a] + CAP < target) {
            vm.expectRevert(abi.encodeWithSelector(IV4PriceCheckpoint.CheckpointHistoryStale.selector, ts[a], target));
            checkpoint.consult(POOL, window);
            return;
        }

        int256 sum;
        uint256 weight;
        for (uint256 i = a; i < n; i++) {
            uint256 held = (i + 1 < n ? ts[i + 1] : vm.getBlockTimestamp()) - ts[i];
            uint256 w = held < CAP ? held : CAP;
            sum += int256(ticks[i]) * int256(w);
            weight += w;
        }
        if (weight * 2 < window) {
            vm.expectRevert();
            checkpoint.consult(POOL, window);
            return;
        }
        int256 expected = sum / int256(weight);
        if (sum < 0 && sum % int256(weight) != 0) expected--;

        (int24 meanTick, uint32 gotWeight) = checkpoint.consult(POOL, window);
        assertEq(gotWeight, weight);
        assertEq(meanTick, expected);
    }

    function test_Quote_BothDirections() public {
        _recordEvery(6932, CAP, 13); // 1.0001^6932 ≈ 2.0
        uint256 oneInZero = checkpoint.quote(POOL, WINDOW, true, 1e18);
        uint256 oneInOne = checkpoint.quote(POOL, WINDOW, false, 1e18);
        assertApproxEqRel(oneInZero, 2e18, 1e14);
        assertApproxEqRel(oneInOne, 0.5e18, 1e14);
    }
}
