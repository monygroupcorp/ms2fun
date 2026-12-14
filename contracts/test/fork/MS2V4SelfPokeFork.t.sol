// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test, console } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { IV4PriceCheckpoint } from "../../src/interfaces/IV4PriceCheckpoint.sol";
import { UniswapVaultPriceValidator } from "../../src/peripherals/UniswapVaultPriceValidator.sol";
import { V4PriceCheckpoint } from "../../src/peripherals/V4PriceCheckpoint.sol";
import { UniAlignmentVault } from "../../src/vaults/uni/UniAlignmentVault.sol";
import { UniAlignmentVaultFactory } from "../../src/vaults/uni/UniAlignmentVaultFactory.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { ReferenceQuote } from "../../src/shared/libraries/ReferenceQuote.sol";
import { MainnetAddresses } from "../../script/MainnetAddresses.sol";
import { PinLaunchReferences } from "../../script/PinLaunchReferences.s.sol";

/**
 * @title MS2V4SelfPokeForkTest
 * @notice MS2's Uni vault, priced by its kind-2 reference through a checkpoint nobody has recorded, converts from
 *         the sweeper's `convertAndAddLiquidity` calls alone. Each sweep that finds the reference short of recent
 *         history records the pool, reports `ReferenceWarming` and returns 0 with the pending ETH untouched; from
 *         cold the fourth sweep converts: three five minutes apart, then one half an hour after the first.
 * @dev Fork-gated: `MAINNET_RPC_URL` unset -> skipped. Run:
 *      MAINNET_RPC_URL=<url> forge test --mp test/fork/MS2V4SelfPokeFork.t.sol -vv
 *
 *      Wired as `DeployMainnet` wires a Uni vault (1% / 200, the canonical zQuoter behind a `RouteAcquirer`, the
 *      mainnet validator settings), on a fresh registry and checkpoint, with MS2 pinned by the launch batch's call.
 *
 *      The contribution is 0.002 ETH because of the buy, not the reference: MS2's market is its CULT pool, the
 *      acquirer buys only from ETH pools, and MS2's ETH 1% / 200 pool is thin. On the fork of 2026-12-07 a
 *      0.025 ETH convert read the reference and then reverted `Slippage()` against the 5% floor.
 *
 *      Pinned to `FORK_BLOCK`, because the fourth sweep's buy is a live comparison between two pools that
 *      drift independently: the floor comes from MS2's CULT route, and the buy fills from the ETH pool.
 *      The ETH pool is nearly dormant (the same 0.001 ETH bought the same MS2 to the wei on every block
 *      probed across December 2026), while the CULT route moves with CULT's market, so at `latest` the
 *      0.002 ETH convert cleared the floor on 2026-12-02, 2026-12-07 and 2026-12-10 and reverted
 *      `Slippage()` on 2026-12-04 and 2026-12-14. Which state the run happened to catch said nothing about
 *      the warming mechanic this file proves; the pin takes the calendar out of it.
 */
contract MS2V4SelfPokeForkTest is Test {
    address internal constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    address internal constant MS2 = 0x98Ed411B8cf8536657c660Db8aA55D9D4bAAf820;
    address internal constant CULT_V3_POOL = 0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2;
    bytes32 internal constant MS2_POOL_ID = 0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33;
    uint32 internal constant WINDOW = 1800;
    uint256 internal constant RETRY = 300;

    /// @dev The mainnet block this suite reads. Pinned so that the fourth sweep's buy meets the same floor on
    ///      every run (see the header for the drift that made `latest` flip). The pin needs an ARCHIVE RPC;
    ///      a pruned endpoint fails the fork creation rather than skipping, as `AaveEndowmentStrandMainnetFork`
    ///      says, and that is the right failure.
    uint256 internal constant FORK_BLOCK = 26_600_000;

    V4PriceCheckpoint internal checkpoint;
    AlignmentRegistryV1 internal registry;
    UniAlignmentVault internal vault;
    address internal owner = makeAddr("timelock");
    address internal sweeper = makeAddr("sweeper");
    uint256 internal ms2Target;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);

        IPoolManager manager = IPoolManager(MainnetAddresses.V4_POOL_MANAGER);
        checkpoint = new V4PriceCheckpoint(manager);
        AlignmentRegistryV1 impl = new AlignmentRegistryV1(
            MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, address(0), address(checkpoint)
        );
        registry = AlignmentRegistryV1(LibClone.deployERC1967(address(impl)));
        registry.initialize(owner);
        uint256 cultTarget = _target(CULT, "CULT");
        ms2Target = _target(MS2, "MS2");

        // The pin refuses a checkpoint that cannot read, so it is answered once here; the checkpoint itself is
        // never recorded before the sweeps.
        vm.mockCall(
            address(checkpoint),
            abi.encodeWithSelector(IV4PriceCheckpoint.consult.selector, MS2_POOL_ID, WINDOW),
            abi.encode(int24(0), WINDOW)
        );
        PinLaunchReferences.Call[] memory calls =
            new PinLaunchReferences().referenceCalls(address(registry), cultTarget, ms2Target);
        for (uint256 i; i < calls.length; i++) {
            vm.prank(owner);
            (bool ok, bytes memory ret) = calls[i].to.call(calls[i].data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        vm.clearMockedCalls();

        UniswapVaultPriceValidator validator = new UniswapVaultPriceValidator(
            MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, address(manager), 500, 1800
        );
        UniAlignmentVaultFactory factory = new UniAlignmentVaultFactory(
            MainnetAddresses.WETH,
            address(manager),
            MainnetAddresses.ZROUTER,
            10_000,
            200,
            address(0xFEE),
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(registry)),
            address(
                new RouteAcquirer(MainnetAddresses.ZROUTER, MainnetAddresses.ZQUOTER, new RouteAcquirer.KnownVenue[](0))
            )
        );
        vault = UniAlignmentVault(
            payable(factory.deployVault(keccak256("ms2-self-poke"), MS2, ms2Target, IVaultPriceValidator(address(0))))
        );
        factory.setVaultPoolKey(
            address(vault),
            PoolKey({
                currency0: Currency.wrap(address(0)),
                currency1: Currency.wrap(MS2),
                fee: 10_000,
                tickSpacing: 200,
                hooks: IHooks(address(0))
            })
        );

        address alice = makeAddr("alice");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool sent,) = address(vault).call{ value: 0.002 ether }("");
        require(sent, "contribution failed");
    }

    function _target(address token, string memory symbol) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: token, symbol: symbol, info: "", metadataURI: "" });
        vm.prank(owner);
        return registry.registerAlignmentTarget(symbol, "", "", assets);
    }

    function _count() internal view returns (uint16 count) {
        (, count) = checkpoint.latest(MS2_POOL_ID);
    }

    /// @dev One sweep, as its own transaction. Returns what the convert returned and whether it reported warming.
    function _sweep() internal returns (uint256 lpValue, bool warming) {
        vm.recordLogs();
        vm.prank(sweeper);
        lpValue = vault.convertAndAddLiquidity(1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == ReferenceQuote.ReferenceWarming.selector) {
                warming = true;
            }
        }
    }

    /// @notice From a checkpoint never recorded, sweeps alone convert MS2's vault: three warm it, the fourth converts,
    ///         and no `record` is sent by anyone but the vault.
    function test_ColdCheckpoint_SweepsAloneConvert() public {
        assertEq(_count(), 0, "nobody has recorded the pool");
        uint256 pending = vault.totalPendingETH();
        uint256 t0 = vm.getBlockTimestamp();

        uint256 sweeps;
        for (uint256 i; i < 3; i++) {
            vm.warp(t0 + i * RETRY);
            vm.roll(block.number + 25);
            (uint256 lp, bool warming) = _sweep();
            sweeps++;
            assertEq(lp, 0, "a warming sweep converts nothing");
            assertTrue(warming, "and says so");
            assertEq(_count(), i + 1, "and its record is kept");
            assertEq(vault.totalPendingETH(), pending, "the pending ETH waits for the next sweep");
        }

        vm.warp(t0 + WINDOW);
        vm.roll(block.number + 125);
        (uint256 lpValue, bool stillWarming) = _sweep();
        sweeps++;
        assertFalse(stillWarming);
        assertGt(lpValue, 0, "the fourth sweep converts");
        assertLt(vault.totalPendingETH(), 1e6, "all of it deployed but the rounding residual the vault re-credits");
        assertEq(sweeps, 4);
        console.log("sweeps from cold to a convert", sweeps);
        console.log("records, all written by the vault", _count());
        console.log("LP value of the convert (wei)", lpValue);
    }

    /// @notice A checkpoint that holds records, but none within the window, is stale: the floor will not read it,
    ///         and a sweep marks and warms rather than price from it.
    function test_StaleCheckpoint_IsNotUsed() public {
        for (uint256 i; i <= 6; i++) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + RETRY);
            checkpoint.record(MS2_POOL_ID);
        }
        checkpoint.consult(MS2_POOL_ID, WINDOW); // covered now
        vm.warp(vm.getBlockTimestamp() + WINDOW + RETRY + 1);
        vm.roll(block.number + 200);

        uint16 before = _count();
        vm.expectRevert();
        checkpoint.consult(MS2_POOL_ID, WINDOW);
        (uint256 lp, bool warming) = _sweep();
        assertEq(lp, 0);
        assertTrue(warming, "a stale checkpoint warms like an empty one");
        assertEq(_count(), before + 1);
    }
}
