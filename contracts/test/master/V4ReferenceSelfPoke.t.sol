// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { V4PriceCheckpoint } from "../../src/peripherals/V4PriceCheckpoint.sol";
import { PinLaunchReferences } from "../../script/PinLaunchReferences.s.sol";
import { MockSlot0Manager } from "../mocks/MockSlot0Manager.sol";
import { MockUniV3RefPool, MockUniV3RefFactory } from "./AlignmentRegistryReferencePool.t.sol";
import { RecordingValidator, ReferenceQuoteHarness } from "./AlignmentRegistryV4Reference.t.sol";
import { ReferenceQuote } from "../../src/shared/libraries/ReferenceQuote.sol";

/// @dev The step a convert runs before it reads a price: `ReferenceQuote.v4Ready` against the pinned reference.
contract SelfPokeHarness {
    function ready(IAlignmentRegistry registry, uint256 targetId, address token) external returns (bool) {
        return ReferenceQuote.v4Ready(registry, targetId, token, registry.getReferencePool(targetId, token));
    }
}

/**
 * @title V4ReferenceSelfPokeTest
 * @notice A kind-2 reference is kept by no one, so every convert against it marks it. A convert that finds it short
 *         of recent history keeps its mark and stops without reverting; the sweeper retries, and from cold the
 *         fourth try converts: three marks five minutes apart, then a read half an hour after the first.
 */
contract V4ReferenceSelfPokeTest is Test {
    event ReferenceWarming(address indexed checkpoint, bytes32 indexed poolId, uint32 window);

    uint256 internal constant MARK_INTERVAL = 300;

    address internal constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    address internal constant MS2 = 0x98Ed411B8cf8536657c660Db8aA55D9D4bAAf820;
    bytes32 internal constant MS2_POOL_ID = 0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33;

    AlignmentRegistryV1 internal registry;
    V4PriceCheckpoint internal checkpoint;
    MockSlot0Manager internal manager;
    MockUniV3RefPool internal cultPool;
    RecordingValidator internal validator;
    ReferenceQuoteHarness internal harness;
    PinLaunchReferences internal pin;
    SelfPokeHarness internal sweep;
    address internal timelock = makeAddr("timelock");
    address internal weth = makeAddr("WETH");
    uint256 internal cultTarget;
    uint256 internal ms2Target;

    function setUp() public {
        vm.warp(1_700_000_000);
        MockUniV3RefFactory uniFactory = new MockUniV3RefFactory();
        manager = new MockSlot0Manager();
        checkpoint = new V4PriceCheckpoint(IPoolManager(address(manager)));
        AlignmentRegistryV1 impl = new AlignmentRegistryV1(weth, address(uniFactory), address(0), address(checkpoint));
        registry = AlignmentRegistryV1(LibClone.deployERC1967(address(impl)));
        registry.initialize(timelock);
        cultTarget = _target(CULT, "CULT");
        ms2Target = _target(MS2, "MS2");

        cultPool = new MockUniV3RefPool(CULT, weth);
        uniFactory.register(CULT, weth, cultPool.fee(), address(cultPool));
        vm.prank(timelock);
        registry.setReferencePool(
            cultTarget, CULT, IAlignmentRegistry.ReferencePool({ pool: address(cultPool), kind: 0, twapWindow: 1800 })
        );
        validator = new RecordingValidator(address(cultPool), CULT);
        harness = new ReferenceQuoteHarness();
        pin = new PinLaunchReferences();
        sweep = new SelfPokeHarness();
    }

    function _target(address token, string memory symbol) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: token, symbol: symbol, info: "", metadataURI: "" });
        vm.prank(timelock);
        return registry.registerAlignmentTarget(symbol, "", "", assets);
    }

    /// @dev The launch batch's MS2 call, as the Timelock executes it. CULT is pinned above against a mock pool.
    function _pinMs2() internal {
        PinLaunchReferences.Call[] memory calls = pin.referenceCalls(address(registry), cultTarget, ms2Target);
        vm.prank(timelock);
        (bool ok, bytes memory ret) = calls[1].to.call(calls[1].data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function _window() internal view returns (uint32) {
        return registry.getReferencePool(ms2Target, MS2).twapWindow;
    }

    /// @dev The pin refuses an uncovered checkpoint, so it is marked for the pin; a week later it is stale.
    function _pinAndGoStale() internal {
        for (uint256 i; i <= 6; i++) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
            checkpoint.record(MS2_POOL_ID);
        }
        _pinMs2();
        vm.warp(vm.getBlockTimestamp() + 7 days);
    }

    function _count() internal view returns (uint16 count) {
        (, count) = checkpoint.latest(MS2_POOL_ID);
    }

    function _floor() internal view returns (uint256) {
        return harness.ethFor(registry, address(validator), ms2Target, MS2, 1e18);
    }

    /// @notice A stale checkpoint is not a missing one, and is not used: records exist, the floor still refuses to
    ///         read, and a convert's step marks the pool and reports warming instead of reverting.
    function test_StaleCheckpointWarmsAndKeepsTheMark() public {
        _pinAndGoStale();
        uint16 before = _count();
        assertGt(before, 0, "the checkpoint has records");
        vm.expectRevert();
        _floor();

        vm.expectEmit(true, true, false, true);
        emit ReferenceWarming(address(checkpoint), MS2_POOL_ID, 1800);
        assertFalse(sweep.ready(registry, ms2Target, MS2));
        assertEq(_count(), before + 1, "the sweep's mark is kept");
    }

    /// @notice From stale, sweeps alone bring the reference back: three that mark five minutes apart, then one at
    ///         half an hour that reads. Before half an hour it is still warming, and the week-old record never
    ///         counts toward the read.
    function test_SweepsAloneBringItBackOnTheFourth() public {
        _pinAndGoStale();
        manager.setTick(-200); // the market moved while nobody watched
        uint256 t0 = vm.getBlockTimestamp();

        assertFalse(sweep.ready(registry, ms2Target, MS2));
        vm.warp(t0 + MARK_INTERVAL);
        assertFalse(sweep.ready(registry, ms2Target, MS2));
        vm.warp(t0 + 2 * MARK_INTERVAL);
        assertFalse(sweep.ready(registry, ms2Target, MS2));
        vm.warp(t0 + 2 * MARK_INTERVAL + 1);
        assertFalse(sweep.ready(registry, ms2Target, MS2), "three marks are enough weight, but not yet a window old");

        vm.warp(t0 + _window());
        assertTrue(sweep.ready(registry, ms2Target, MS2));
        (int24 meanTick,) = checkpoint.consult(MS2_POOL_ID, _window());
        assertEq(meanTick, -200, "the read is the sweeps' marks alone, not last week's records");
        assertGt(_floor(), 0);
    }

    /// @notice A sweep that finds the reference ready still marks it, so a vault swept often stays warm.
    function test_AReadySweepStillMarks() public {
        _pinAndGoStale();
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i; i <= 6; i++) {
            vm.warp(t0 + i * MARK_INTERVAL);
            sweep.ready(registry, ms2Target, MS2);
        }
        uint16 before = _count();
        vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
        assertTrue(sweep.ready(registry, ms2Target, MS2));
        assertEq(_count(), before + 1);
        vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
        assertTrue(sweep.ready(registry, ms2Target, MS2), "marked by its own sweeps, it reads without a wait");
    }

    /// @notice The mark in a sweep's own block cannot carry that sweep: a record weighs nothing in its block, so a
    ///         reference one mark short stays one mark short until a later block.
    function test_AMarkInTheConvertsOwnBlockCannotCarryIt() public {
        _pinAndGoStale();
        checkpoint.record(MS2_POOL_ID);
        vm.expectRevert();
        _floor();
        vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
        assertFalse(sweep.ready(registry, ms2Target, MS2));
    }

    /// @notice Only "not enough recent history" is warming; anything else the checkpoint reverts with is passed on.
    function test_OtherCheckpointFailuresStillRevert() public {
        _pinAndGoStale();
        manager.setUninitialised(true);
        vm.expectRevert(V4PriceCheckpoint.PoolNotInitialized.selector);
        sweep.ready(registry, ms2Target, MS2);
    }

    /// @notice A reference that is not a V4 one is ready as it stands; nothing is marked.
    function test_NonV4ReferenceIsReady() public {
        assertTrue(sweep.ready(registry, cultTarget, CULT));
    }
}
