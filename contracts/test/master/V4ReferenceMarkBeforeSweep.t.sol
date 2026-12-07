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

/**
 * @title V4ReferenceMarkBeforeSweepTest
 * @notice A kind-2 reference is kept by no one: whoever sweeps a vault priced by it marks the checkpoint
 *         first, from cold, waits out the window, then converts. This is the schedule
 *         `scripts/mark-v4-reference.sh` runs, against the window the launch batch pins MS2 at.
 */
contract V4ReferenceMarkBeforeSweepTest is Test {
    /// @dev `scripts/mark-v4-reference.sh`'s default: under the checkpoint's 300-second weight cap.
    uint256 internal constant MARK_INTERVAL = 240;
    /// @dev The launch wait: a sweeper marks for about half an hour, not an hour.
    uint256 internal constant SWEEPER_WAIT = 30 minutes;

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

    /// @dev Mark every `MARK_INTERVAL` seconds for `duration`: what a sweeper's run of the script sends.
    function _markFor(uint256 duration) internal returns (uint256 marks) {
        uint256 end = vm.getBlockTimestamp() + duration;
        while (true) {
            checkpoint.record(MS2_POOL_ID);
            marks++;
            if (vm.getBlockTimestamp() + MARK_INTERVAL > end) break;
            vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
        }
        vm.warp(end); // the convert lands after the last mark, in a later block
    }

    function _floor() internal view returns (uint256) {
        return harness.ethFor(registry, address(validator), ms2Target, MS2, 1e18);
    }

    /// @notice From a checkpoint nobody has ever recorded, half an hour of the sweeper's own marks is enough
    ///         for the launch batch to pin MS2 and for a convert's floor to read. At an hour's window the
    ///         same marks leave the pin refused, so this pins the half-hour window, not a longer one.
    function test_HalfAnHourOfMarksFromColdPinsMs2AndTheFloorReads() public {
        uint256 marks = _markFor(SWEEPER_WAIT);
        _pinMs2();
        assertEq(_window(), SWEEPER_WAIT, "MS2's V4 leg averages over the sweeper's half hour");

        assertEq(_floor(), 3e18, "the floor reads: one MS2 at tick 0 is one CULT, three wei of ETH per unit");
        (, uint32 weight) = checkpoint.consult(MS2_POOL_ID, _window());
        assertEq(weight, _window(), "the marks cover the whole window at full weight");
        assertEq(marks, 8, "eight marks from cold, a mark every four minutes for half an hour");
    }

    /// @notice With no keeper the reference goes cold between sweeps and the floor fails closed rather than
    ///         price from a stale record; the next sweeper's own half hour of marks brings it back.
    function test_BetweenSweepsNothingKeepsItAndTheFloorFailsClosed() public {
        _markFor(SWEEPER_WAIT);
        _pinMs2();
        _floor();

        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.expectRevert();
        harness.ethFor(registry, address(validator), ms2Target, MS2, 1e18);

        manager.setTick(-200); // the market moved while nobody watched
        _markFor(SWEEPER_WAIT);
        (int24 meanTick,) = checkpoint.consult(MS2_POOL_ID, _window());
        assertEq(meanTick, -200, "the read is the sweeper's half hour alone, not last week's records");
        assertGt(_floor(), 0);
    }

    /// @notice Why a convert does not poke a kind-2 reference on use, as the ZAMM vaults poke a kind-1 one:
    ///         a record weighs nothing to a read in its own block, so marking inside the convert cannot carry
    ///         the convert. The marks have to come first, in earlier blocks.
    function test_AMarkInTheConvertsOwnBlockCannotCarryIt() public {
        _markFor(SWEEPER_WAIT);
        _pinMs2();
        vm.warp(vm.getBlockTimestamp() + 7 days);

        checkpoint.record(MS2_POOL_ID);
        vm.expectRevert();
        harness.ethFor(registry, address(validator), ms2Target, MS2, 1e18);
    }
}
