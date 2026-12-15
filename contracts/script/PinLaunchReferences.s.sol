// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { console } from "forge-std/Script.sol";
import { DeployMainnet } from "./DeployMainnet.s.sol";
import { AlignmentRegistryV1 } from "../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../src/master/interfaces/IAlignmentRegistry.sol";
import { IV4PriceCheckpoint } from "../src/interfaces/IV4PriceCheckpoint.sol";

/// @title PinLaunchReferences
/// @notice Pins MS2's price reference, the one target `DeployMainnet` leaves unpinned, and re-pins CULT's to
///         the same pool so the batch stands on its own. A vault's convert reverts `NoReferencePool` until its
///         token has one.
///
/// @dev The references are the registry owner's, so the pin is a batch the Safe proposes and the Timelock
///      executes:
///
///        - CULT: kind 0, the CULT/WETH 1% Uniswap V3 pool's own oracle over 30 minutes;
///        - MS2: kind 2, the hookless CULT/MS2 1% / 200 V4 pool, MS2's canonical market, through the
///          deploy's `V4PriceCheckpoint` over 30 minutes, times CULT's reference above. MS2 has no WETH pool
///          deep enough to price it.
///
///      Nothing keeps MS2's checkpoint recorded on a timer: there is no keeper and no standing cost. Every MS2
///      convert records the pool itself, and one that finds it short of recent history keeps that record and
///      returns 0 (`ReferenceQuote.v4Ready`); from cold the fourth sweep converts, three five minutes apart and
///      one half an hour after the first. The pin refuses until the checkpoint covers the window, so before the
///      Timelock executes it someone runs `recordMs2Pool()` the same way: three times five minutes apart, then
///      the pin half an hour after the first (`scripts/v4-reference-status.sh` says when it is ready).
///
///      Steps, each its own `--sig`:
///
///        `recordMs2Pool()`  broadcast; records the MS2/CULT pool once.
///        `printPinBatch()`  read-only; prints the batch and, when `TIMELOCK_ADDRESS` is set, the Timelock
///                           `propose` calldata the Safe signs.
///        `verify()`         read-only; fails unless both references read back as pinned here.
///
///      Input: `DEPLOY_RECORD` (the deploy record, `deployments/mainnet.json`).
contract PinLaunchReferences is DeployMainnet {
    /// @dev ERC-7821 single-batch mode, the one Solady's Timelock proposes and executes.
    bytes32 internal constant BATCH_MODE = bytes32(uint256(0x01) << 248);

    /// @notice CULT/WETH, 1%: CULT's deepest WETH pool.
    address internal constant CULT_V3_REFERENCE_POOL = 0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2;
    uint32 internal constant CULT_REFERENCE_WINDOW = 1800;

    /// @notice MS2's canonical pool: hookless CULT/MS2 at 1% / 200.
    uint24 internal constant MS2_POOL_FEE = 10_000;
    int24 internal constant MS2_POOL_TICK_SPACING = 200;
    bytes32 internal constant MS2_POOL_ID = 0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33;
    /// @dev 30 minutes, down from an hour (2026-12-07). What the shorter window gives up: the
    ///      checkpoint weighs a record at most 300 seconds, so one sandwiched record is at most a sixth of a
    ///      fully covered half hour (a twelfth of an hour), and a third at the read's coverage floor (a sixth
    ///      of an hour). Moving the floor a given amount therefore costs about half what it did at an hour:
    ///      on the mainnet fork of 2026-12-07, moving MS2's floor 5% cost about 0.0040 ETH in pool fees at
    ///      an hour and about 0.0020 ETH at 30 minutes (`test/fork/MS2V4ReferenceFork.t.sol`). Both are
    ///      small because the pool is shallow. Those 5% are room to sandwich the convert, so the attack pays
    ///      on a convert that swaps more than about twenty times its cost: roughly 0.04 ETH at 30 minutes
    ///      against 0.08 ETH at an hour. A sweeper marks every record itself, so it can make either attack
    ///      on its own convert; the window prices it, nothing prevents it.
    ///      What it gains: with no keeper, a sweep from cold waits the window out, so a sweeper's wait is
    ///      halved. From cold the read stands at its coverage floor (three records), where one record is a third.
    uint32 internal constant MS2_REFERENCE_WINDOW = 1800;

    struct Call {
        address to;
        bytes data;
    }

    /// @dev Not the deploy: this script inherits `DeployMainnet` for its config alone.
    function run() public pure override {
        revert("PinLaunchReferences: name a step with --sig: recordMs2Pool(), printPinBatch() or verify()");
    }

    /// @notice One mark, for the pin. The pin's read needs three, five minutes apart, and a window after the first;
    ///         `scripts/v4-reference-status.sh` says when it can read.
    function recordMs2Pool() external {
        IV4PriceCheckpoint checkpoint = IV4PriceCheckpoint(_checkpoint());
        vm.startBroadcast();
        bool written = checkpoint.record(MS2_POOL_ID);
        vm.stopBroadcast();
        console.log(written ? "recorded" : "not recorded: the last record is under a minute old");
    }

    function printPinBatch() external view {
        address registry = _registry();
        Call[] memory calls = referenceCalls(registry, _targetOf(registry, CULT_TOKEN), _targetOf(registry, MS2_TOKEN));
        console.log("=== The Timelock must execute these calls, as one batch, in this order ===");
        for (uint256 i; i < calls.length; i++) {
            console.log("  target:", calls[i].to);
            console.log("  calldata:");
            console.logBytes(calls[i].data);
        }
        if (vm.envOr("TIMELOCK_ADDRESS", address(0)) != address(0)) {
            console.log("=== The Safe proposes this to the Timelock ===");
            console.log("  target:", vm.envAddress("TIMELOCK_ADDRESS"));
            console.log("  calldata (propose(bytes32,bytes,uint256), the 24h delay):");
            console.logBytes(
                abi.encodeWithSignature(
                    "propose(bytes32,bytes,uint256)", BATCH_MODE, _executionData(calls), uint256(86_400)
                )
            );
            console.log("  then anyone executes, after the delay, with execute(bytes32,bytes) and the same data");
        }
    }

    function verify() external view {
        address registry = _registry();
        uint256 cultTarget = _targetOf(registry, CULT_TOKEN);
        uint256 ms2Target = _targetOf(registry, MS2_TOKEN);
        IAlignmentRegistry.ReferencePool memory cult =
            IAlignmentRegistry(registry).getReferencePool(cultTarget, CULT_TOKEN);
        require(cult.pool == CULT_V3_REFERENCE_POOL && cult.kind == 0, "PinLaunchReferences: CULT is not pinned");
        IAlignmentRegistry.ReferencePool memory ms2 =
            IAlignmentRegistry(registry).getReferencePool(ms2Target, MS2_TOKEN);
        IAlignmentRegistry.V4ReferenceLeg memory leg =
            IAlignmentRegistry(registry).getV4ReferenceLeg(ms2Target, MS2_TOKEN);
        require(ms2.kind == 2 && leg.poolId == MS2_POOL_ID, "PinLaunchReferences: MS2 is not pinned to its pool");
        require(leg.pairToken == CULT_TOKEN && leg.pairTargetId == cultTarget, "PinLaunchReferences: MS2's pair");
        console.log("CULT and MS2 read the references pinned here");
    }

    /// @notice The batch: CULT first, since MS2's pin refuses a pair with no reference of its own.
    function referenceCalls(address registry, uint256 cultTarget, uint256 ms2Target)
        public
        pure
        returns (Call[] memory calls)
    {
        calls = new Call[](2);
        calls[0] = Call(
            registry,
            abi.encodeCall(
                AlignmentRegistryV1.setReferencePool,
                (
                    cultTarget,
                    CULT_TOKEN,
                    IAlignmentRegistry.ReferencePool({
                        pool: CULT_V3_REFERENCE_POOL, kind: 0, twapWindow: CULT_REFERENCE_WINDOW
                    })
                )
            )
        );
        calls[1] = Call(
            registry,
            abi.encodeCall(
                AlignmentRegistryV1.setV4Reference,
                (
                    ms2Target,
                    MS2_TOKEN,
                    IAlignmentRegistry.V4Reference({
                        pairToken: CULT_TOKEN,
                        pairTargetId: cultTarget,
                        fee: MS2_POOL_FEE,
                        tickSpacing: MS2_POOL_TICK_SPACING,
                        twapWindow: MS2_REFERENCE_WINDOW
                    })
                )
            )
        );
    }

    function _record() internal view returns (string memory) {
        return vm.readFile(vm.envString("DEPLOY_RECORD"));
    }

    function _registry() internal view returns (address registry) {
        registry = vm.parseJsonAddress(_record(), ".contracts.AlignmentRegistry");
        require(registry.code.length > 0, "PinLaunchReferences: the record's registry holds no code");
    }

    function _checkpoint() internal view returns (address checkpoint) {
        checkpoint = vm.parseJsonAddress(_record(), ".contracts.V4PriceCheckpoint");
        require(checkpoint.code.length > 0, "PinLaunchReferences: the record's checkpoint holds no code");
    }

    /// @dev The launch roster registers each token under exactly one target.
    function _targetOf(address registry, address token) internal view returns (uint256) {
        return AlignmentRegistryV1(registry).tokenToTargetIds(token, 0);
    }

    function _executionData(Call[] memory calls) internal pure returns (bytes memory) {
        Execution[] memory batch = new Execution[](calls.length);
        for (uint256 i; i < calls.length; i++) {
            batch[i] = Execution(calls[i].to, 0, calls[i].data);
        }
        return abi.encode(batch);
    }

    struct Execution {
        address to;
        uint256 value;
        bytes data;
    }
}
