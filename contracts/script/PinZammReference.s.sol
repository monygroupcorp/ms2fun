// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { console } from "forge-std/Script.sol";
import { DeployMainnet } from "./DeployMainnet.s.sol";
import { MainnetAddresses } from "./MainnetAddresses.sol";
import { AlignmentRegistryV1 } from "../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../src/master/interfaces/IAlignmentRegistry.sol";
import {
    ZAMMReferenceCheckpoint,
    ZAMMReferenceCheckpointFactory,
    ZAMMPoolKey
} from "../src/peripherals/ZAMMReferenceCheckpoint.sol";

/// @title PinZammReference
/// @notice Re-pins the price reference the ZAMM token's Uni and ZAMM vaults read, to a ZAMM pool against
///         native ETH. `DeployMainnet` already pins ZAMM's market as it registers the target, so this is
///         for afterwards: re-pinning the same pool, or moving the reference to another ZAMM pool if
///         ZAMM's market moves.
///
/// @dev The reference is the registry owner's, so the pin is a batch the Safe proposes and the Timelock
///      executes, the path `PinLaunchReferences` takes for CULT and MS2. It is one call: a kind-1
///      reference naming the pool's `ZAMMReferenceCheckpoint` over 30 minutes.
///
///      The pool, by default the one the deploy pins: ZAMM V0's 1% pool, native ETH against the token's
///      Coins entry. Environment overrides name another:
///
///        `ZAMM_REFERENCE_ZAMM`         the ZAMM singleton the pool is on (V0 or V1);
///        `ZAMM_REFERENCE_FEE_OR_HOOK`  the pool's fee or hook;
///        `ZAMM_REFERENCE_BY_ERC20`     true when the pool keys the token by its ERC-20, not its Coins entry.
///
///      A checkpoint answers only after it has been running a window, and until then a vault's floor
///      reverts. Re-pinning to the deploy's own pool reuses its checkpoint, which is long warm. A new pool's
///      checkpoint is created when the batch is proposed, so the 24h Timelock delay warms it before the
///      pin lands and the vaults never wait on it.
///
///      Steps, each its own `--sig`:
///
///        `createCheckpoint()`  broadcast; creates the pool's checkpoint, or finds it, and records the
///                              pool once. Permissionless; anyone can.
///        `printPinBatch()`     read-only; prints the batch and, when `TIMELOCK_ADDRESS` is set, the
///                              Timelock `propose` calldata the Safe signs.
///        `verify()`            read-only; fails unless ZAMM reads back as pinned to the pool here.
///
///      Input: `DEPLOY_RECORD` (the deploy record, `deployments/mainnet.json`).
contract PinZammReference is DeployMainnet {
    /// @dev ERC-7821 single-batch mode, the one Solady's Timelock proposes and executes.
    bytes32 internal constant BATCH_MODE = bytes32(uint256(0x01) << 248);

    /// @dev The registry's default window, which the deploy's own pin resolves to.
    uint32 internal constant ZAMM_REFERENCE_WINDOW = 1800;

    struct Call {
        address to;
        bytes data;
    }

    /// @dev Not the deploy: this script inherits `DeployMainnet` for its config alone.
    function run() public pure override {
        revert("PinZammReference: name a step with --sig: createCheckpoint(), printPinBatch() or verify()");
    }

    function createCheckpoint() external {
        ZAMMReferenceCheckpointFactory factory = _factory(_registry());
        (address zamm, ZAMMPoolKey memory key) = poolKey();
        vm.startBroadcast();
        address checkpoint = factory.create(zamm, key);
        bool written = ZAMMReferenceCheckpoint(checkpoint).checkpoint();
        vm.stopBroadcast();
        console.log("checkpoint:", checkpoint);
        console.log(written ? "recorded" : "not recorded: the last record is under five minutes old");
    }

    function printPinBatch() external view {
        address registry = _registry();
        Call[] memory calls = referenceCalls(registry, _targetOf(registry), _checkpoint(registry));
        console.log("=== The Timelock must execute this call, as a batch of one ===");
        console.log("  target:", calls[0].to);
        console.log("  calldata:");
        console.logBytes(calls[0].data);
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
        IAlignmentRegistry.ReferencePool memory ref =
            IAlignmentRegistry(registry).getReferencePool(_targetOf(registry), ZAMM_TOKEN);
        require(ref.kind == 1 && ref.pool == _checkpoint(registry), "PinZammReference: ZAMM is not pinned to the pool");
        require(ref.twapWindow == ZAMM_REFERENCE_WINDOW, "PinZammReference: ZAMM's window");
        console.log("ZAMM reads the reference pinned here:", ref.pool);
    }

    /// @notice The ZAMM singleton and the pool key: the deploy's pool, unless the environment names another.
    function poolKey() public view returns (address zamm, ZAMMPoolKey memory key) {
        zamm = vm.envOr("ZAMM_REFERENCE_ZAMM", MainnetAddresses.ZAMM_V0);
        bool byErc20 = vm.envOr("ZAMM_REFERENCE_BY_ERC20", false);
        // Native ETH is token0; the token is token1, as its own ERC-20 or as its Coins entry.
        key = ZAMMPoolKey({
            id0: 0,
            id1: byErc20 ? 0 : uint256(uint160(ZAMM_TOKEN)),
            token0: address(0),
            token1: byErc20 ? ZAMM_TOKEN : MainnetAddresses.COINS,
            feeOrHook: vm.envOr("ZAMM_REFERENCE_FEE_OR_HOOK", ZAMM_V0_FEE_OR_HOOK)
        });
    }

    /// @notice The batch: one kind-1 pin of `checkpoint` for the ZAMM token.
    function referenceCalls(address registry, uint256 zammTarget, address checkpoint)
        public
        pure
        returns (Call[] memory calls)
    {
        calls = new Call[](1);
        calls[0] = Call(
            registry,
            abi.encodeCall(
                AlignmentRegistryV1.setReferencePool,
                (
                    zammTarget,
                    ZAMM_TOKEN,
                    IAlignmentRegistry.ReferencePool({ pool: checkpoint, kind: 1, twapWindow: ZAMM_REFERENCE_WINDOW })
                )
            )
        );
    }

    /// @notice The pool's checkpoint, or zero if `createCheckpoint()` has not been run for it.
    function checkpointOf(ZAMMReferenceCheckpointFactory factory) public view returns (address) {
        (address zamm, ZAMMPoolKey memory key) = poolKey();
        return factory.checkpointOf(zamm, uint256(keccak256(abi.encode(key))));
    }

    function _checkpoint(address registry) internal view returns (address checkpoint) {
        checkpoint = checkpointOf(_factory(registry));
        require(checkpoint != address(0), "PinZammReference: no checkpoint for the pool; run createCheckpoint()");
    }

    /// @dev The registry accepts kind-1 references only from the factory it was built with.
    function _factory(address registry) internal view returns (ZAMMReferenceCheckpointFactory factory) {
        factory = ZAMMReferenceCheckpointFactory(AlignmentRegistryV1(registry).zammCheckpointFactory());
        require(address(factory).code.length > 0, "PinZammReference: the registry has no ZAMM checkpoint factory");
    }

    function _registry() internal view returns (address registry) {
        registry = vm.parseJsonAddress(vm.readFile(vm.envString("DEPLOY_RECORD")), ".contracts.AlignmentRegistry");
        require(registry.code.length > 0, "PinZammReference: the record's registry holds no code");
    }

    /// @dev The launch roster registers each token under exactly one target.
    function _targetOf(address registry) internal view returns (uint256) {
        return AlignmentRegistryV1(registry).tokenToTargetIds(ZAMM_TOKEN, 0);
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
