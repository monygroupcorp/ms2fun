// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { DeployCore } from "../../script/DeployCore.sol";
import { DeployMainnet } from "../../script/DeployMainnet.s.sol";
import { MainnetAddresses } from "../../script/MainnetAddresses.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";

contract LaunchReferencePoolsHarness is DeployMainnet {
    function config() external pure returns (NetworkConfig memory) {
        return _mainnetConfig();
    }
}

interface IUniswapV3PoolState {
    function liquidity() external view returns (uint128);
}

/**
 * @title LaunchReferencePoolsForkTest
 * @notice The live half of the launch reference pools: every pool `DeployMainnet` pins passes the
 *         registry's own probe on mainnet today. The probe runs inside the deploy, so a pool that
 *         stopped passing would fail the launch-day simulation; this says so before the day. The
 *         config side (which target names which pool) is `MainnetConfigCompleteness`, in the gate.
 *
 *         It also holds the reason MS2 is left unpinned: its only WETH V3 pool passes the probe but
 *         holds no liquidity. If that pool fills, this fails and the runbook's §7 is due a rewrite.
 *
 * @dev Fork-gated: `MAINNET_RPC_URL` unset -> `vm.skip(true)`. Not in the default gate.
 *      Run: MAINNET_RPC_URL=<url> forge test --mp test/fork/LaunchReferencePoolsFork.t.sol -vv
 */
contract LaunchReferencePoolsForkTest is Test {
    address internal constant MS2_ONLY_V3_POOL = 0xdC7e9E9808BB28aa4cbef08Fe604C4AB4CfE0402;

    AlignmentRegistryV1 internal registry;
    DeployCore.NetworkConfig internal cfg;
    bool internal skipped;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            skipped = true;
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        cfg = new LaunchReferencePoolsHarness().config();
        registry = new AlignmentRegistryV1(MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, address(0), address(0));
    }

    /// @dev Registers each target as `DeployCore` does and pins its pool the way `DeployCore` does.
    function test_everyConfiguredReferencePoolPassesTheProbe() public {
        if (skipped) return;
        uint256 pinned;
        for (uint256 i = 0; i < cfg.alignmentTargets.length; i++) {
            DeployCore.AlignmentTargetConfig memory t = cfg.alignmentTargets[i];
            uint256 targetId = _register(t);
            if (t.referencePool == address(0)) continue;

            registry.setReferencePool(
                targetId,
                t.token,
                IAlignmentRegistry.ReferencePool({ pool: t.referencePool, kind: 0, twapWindow: cfg.twapSeconds })
            );
            IAlignmentRegistry.ReferencePool memory ref = registry.getReferencePool(targetId, t.token);
            assertEq(ref.pool, t.referencePool, t.symbol);
            assertEq(ref.twapWindow, cfg.twapSeconds, t.symbol);
            assertGt(IUniswapV3PoolState(t.referencePool).liquidity(), 0, string.concat(t.symbol, ": no liquidity"));
            pinned++;
        }
        assertEq(pinned, 3, "CULT, SPX6900 and MOG are pinned at deploy");
    }

    /// @dev The probe checks origin and a working `observe`, not depth, so it accepts MS2's empty pool.
    ///      That is why the deploy, not the probe, has to be the one that leaves MS2 unpinned.
    function test_ms2sOnlyV3PoolPassesTheProbeAndHoldsNothing() public {
        if (skipped) return;
        DeployCore.AlignmentTargetConfig memory ms2 = cfg.alignmentTargets[1];
        assertEq(ms2.referencePool, address(0), "MS2 launches unpinned");
        uint256 targetId = _register(ms2);
        registry.setReferencePool(
            targetId,
            ms2.token,
            IAlignmentRegistry.ReferencePool({ pool: MS2_ONLY_V3_POOL, kind: 0, twapWindow: cfg.twapSeconds })
        );
        assertEq(
            IUniswapV3PoolState(MS2_ONLY_V3_POOL).liquidity(),
            0,
            "MS2's V3 pool has filled: revisit the runbook's section 7"
        );
    }

    function _register(DeployCore.AlignmentTargetConfig memory t) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({
            token: t.token, symbol: t.symbol, info: t.description, metadataURI: ""
        });
        return registry.registerAlignmentTarget(t.name, t.description, "", assets);
    }
}
