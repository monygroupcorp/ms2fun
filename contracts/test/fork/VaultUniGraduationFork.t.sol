// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { ForkTestBase } from "./helpers/ForkTestBase.sol";
import { UniAlignmentVault } from "src/vaults/uni/UniAlignmentVault.sol";
import { UniAlignmentVaultFactory } from "src/vaults/uni/UniAlignmentVaultFactory.sol";
import { UniswapVaultPriceValidator } from "src/peripherals/UniswapVaultPriceValidator.sol";
import { IVaultPriceValidator } from "src/interfaces/IVaultPriceValidator.sol";
import { zRouter } from "src/peripherals/zRouter.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { IAlignmentRegistry } from "src/master/interfaces/IAlignmentRegistry.sol";
import { CREATEX } from "src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { RouteAcquirer } from "src/shared/RouteAcquirer.sol";

// The canonical mainnet zRouter singleton that production pins (mirrors `DeployMainnet.ZROUTER`,
// which `DeployCore` casts to the local `zRouter` type rather than deploying a copy). Declared once
// here and imported by the rest of the fork suite so the fork tests exercise the deployed router
// instead of a locally deployed copy of it.
address constant CANONICAL_ZROUTER = 0x000000000000FB114709235f1ccBFfb925F600e4;

/**
 * @title VaultUniGraduationFork
 * @notice Exit #2 of the vault-flavors task: prove a wired UniswapV4LP vault adds a REAL on-chain V4
 *         liquidity position when its accumulated alignment ETH is converted — the full graduation/LP
 *         round-trip through the actual zRouter + the actual mainnet V4 PoolManager (not a stub).
 * @dev Uses the real Native ETH/USDC V4 0.3% pool (fee 3000 / tickSpacing 60), which exists with deep
 *      liquidity on the fork (see test/fork/v4/V4SwapRouting.t.sol), so no pool seeding is needed. The
 *      vault swaps ~50% of its pending ETH → USDC via the real zRouter, then adds full-range liquidity
 *      to that pool via PoolManager.modifyLiquidity. We assert the position exists on-chain.
 *
 *      Fork-gated: ForkTestBase.loadAddresses() calls vm.skip(true) when WETH has no code (i.e. no
 *      --fork-url), so this is inert in the default `forge test` run.
 *      Run: forge test --mp test/fork/VaultUniGraduationFork.t.sol --fork-url $MAINNET_RPC_URL -vv
 */
contract VaultUniGraduationForkTest is ForkTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint24 constant FEE = 3000;
    int24 constant TICK_SPACING = 60;
    uint256 constant TARGET_ID = 1;
    address constant TREASURY = address(0xFEE);

    UniAlignmentVault vault;
    zRouter router;
    IPoolManager poolManager;
    address alignmentToken;
    address alice;

    function setUp() public {
        loadAddresses(); // vm.skip(true) when not on a fork

        alignmentToken = USDC; // real token with a Native ETH/USDC V4 0.3% pool on mainnet
        alice = makeAddr("alice");
        vm.etch(alice, "");
        poolManager = IPoolManager(UNISWAP_V4_POOL_MANAGER);

        // CreateX is needed by the factory's CREATE3 deploy path.
        vm.etch(CREATEX, CREATEX_BYTECODE);

        // Real routing + price validator (as production deploys wire them): the router is the
        // canonical deployed singleton production pins, not a fresh local copy of it.
        require(CANONICAL_ZROUTER.code.length > 0, "canonical zRouter has no code at this fork block");
        router = zRouter(payable(CANONICAL_ZROUTER));
        UniswapVaultPriceValidator priceValidator =
            new UniswapVaultPriceValidator(WETH, UNISWAP_V3_FACTORY, UNISWAP_V4_POOL_MANAGER, 1000, 1800);

        MockAlignmentRegistry registry = new MockAlignmentRegistry();
        registry.setTargetActive(TARGET_ID, true);
        registry.setTokenInTarget(TARGET_ID, alignmentToken, true);
        // Canonical reference pool: the vault's swap floor reads the pinned
        // ReferencePool for (target, token) and reverts NoReferencePool when it is unset, so a fork run
        // needs it wired to a real pool. The WETH/USDC V3 0.05% pool is the deepest mainnet reference
        // for this alignment token and carries the observation history the TWAP path requires.
        registry.setReferencePool(
            TARGET_ID,
            alignmentToken,
            IAlignmentRegistry.ReferencePool({ pool: WETH_USDC_V3_005, kind: 0, twapWindow: 1800 })
        );

        // Deploy the vault through the real factory (matches DeployCore) and wire the pool key the way
        // DeployCore now does — via the factory (the factory owns the vault).
        MockMasterRegistry masterRegistry = new MockMasterRegistry();
        UniAlignmentVaultFactory factory = new UniAlignmentVaultFactory(
            WETH,
            UNISWAP_V4_POOL_MANAGER,
            address(router),
            FEE,
            TICK_SPACING,
            TREASURY,
            IVaultPriceValidator(address(priceValidator)),
            IAlignmentRegistry(address(registry)),
            address(masterRegistry),
            address(new RouteAcquirer(address(router), address(0), new RouteAcquirer.KnownVenue[](0)))
        );
        vault = UniAlignmentVault(
            payable(factory.deployVault(
                    keccak256("uni-grad-fork"), alignmentToken, TARGET_ID, IVaultPriceValidator(address(0))
                ))
        );
        factory.setVaultPoolKey(
            address(vault),
            PoolKey({
                currency0: Currency.wrap(address(0)), // native ETH < USDC → currency0
                currency1: Currency.wrap(alignmentToken),
                fee: FEE,
                tickSpacing: TICK_SPACING,
                hooks: IHooks(address(0))
            })
        );

        vm.label(address(vault), "UniAlignmentVault");
        vm.label(address(router), "zRouter");
    }

    /// @notice Full graduation/LP round-trip: contributions → convert → a live V4 position exists.
    function test_uniVaultGraduation_addsLiveV4Position() public {
        // Precondition sanity: the vault reports itself operationally liquidity-ready (O2 gate).
        assertTrue(vault.isLiquidityReady(), "vault must be liquidity-ready");
        assertEq(vault.totalLPUnits(), 0, "no LP position before conversion");

        // Alice routes alignment ETH into the vault (as an instance's alignment tax would).
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        (bool ok,) = address(vault).call{ value: 5 ether }("");
        require(ok, "contribution failed");
        assertEq(vault.totalPendingETH(), 5 ether, "pending ETH tracked");

        // Convert: swap ~50% ETH → USDC via the real zRouter, add full-range liquidity to the real
        // Native ETH/USDC 0.3% V4 pool via PoolManager.modifyLiquidity.
        vault.convertAndAddLiquidity(1);

        // ── The vault booked LP units and Alice earned all the shares. ──
        uint256 lpUnits = vault.totalLPUnits();
        assertGt(lpUnits, 0, "vault must book LP units");
        assertGt(vault.benefactorShares(alice), 0, "contributor earns shares");
        // Since the swap-proportion fix the dragnet clears down to at most a rounding residual, not exactly 0:
        // ETH offered to the position but not pulled by modifyLiquidity is re-credited to
        // totalPendingETH (never stranded). On convert #1 the stale-tick guard swaps ~50%, so the
        // residual is tiny relative to the 5 ETH deployed.
        assertLt(vault.totalPendingETH(), 0.05 ether, "dragnet cleared to at most a rounding residual");

        // ── The position is REAL: read it back from the V4 PoolManager. ──
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(alignmentToken),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(0))
        });
        int24 tickLower = TickMath.minUsableTick(TICK_SPACING);
        int24 tickUpper = TickMath.maxUsableTick(TICK_SPACING);
        // Owner of the position is the vault (it calls modifyLiquidity in its own unlock callback);
        // salt 0, matching _addToLpPosition.
        (uint128 posLiquidity,,) =
            poolManager.getPositionInfo(key.toId(), address(vault), tickLower, tickUpper, bytes32(0));
        assertGt(posLiquidity, 0, "a live V4 position must exist on-chain for the vault");
        assertEq(uint256(posLiquidity), lpUnits, "on-chain position matches the vault's booked LP units");

        emit log_named_uint("Live V4 position liquidity", posLiquidity);
    }

    /// @notice REGRESSION (swap proportion) — THE TWO-CONVERT TEST THAT NEVER EXISTED.
    /// @dev The swap-proportion defect does NOT fire on convert #1: stale lastTickLower/Upper == 0
    ///      short-circuits calculateSwapProportion to 5e17. It fires on convert #2+, once #1 stamps
    ///      nonzero full-range ticks and the real _computeProportionFromSqrtPrice path runs against the
    ///      pool's actual price (USDC is a P ≫ 1 tokens-per-ETH target — CULT-like). A SINGLE-convert
    ///      test is structurally incapable of catching this; that is precisely why the bug shipped.
    ///      DO NOT "simplify" this back to one convert.
    ///
    ///      With the pre-fix formula the second convert would swap a sliver, LP a sliver, and strand
    ///      ~all of the 5 ETH as raw balance while booking the full 5 ETH as totalEthLocked. With the
    ///      fix it deploys ~all of the pending ETH and books only what it deployed.
    function test_uniVault_secondConvert_deploysNearlyAllPendingETH() public {
        vm.deal(alice, 20 ether);

        // Convert #1 — stamps full-range lastTickLower/Upper; proportion is the stale-tick 5e17.
        vm.prank(alice);
        (bool ok1,) = address(vault).call{ value: 5 ether }("");
        require(ok1, "contribution #1 failed");
        vault.convertAndAddLiquidity(1);
        assertTrue(vault.lastTickUpper() != 0, "convert #1 must stamp nonzero ticks (arms the defect)");

        // Convert #2 — nonzero ticks ⇒ the real proportion path runs. This is the guarded convert.
        // (pendingBefore is ~5 ETH; convert #1 may have re-credited a tiny ETH residual, so read it
        // rather than assuming exactly 5 ether.)
        vm.prank(alice);
        (bool ok2,) = address(vault).call{ value: 5 ether }("");
        require(ok2, "contribution #2 failed");
        uint256 pendingBefore = vault.totalPendingETH();
        assertGt(pendingBefore, 4.95 ether, "second dragnet ~= 5 ETH");
        uint256 lockedBefore = vault.totalEthLocked();

        vault.convertAndAddLiquidity(1);

        // The second convert must deploy ≈ all pending ETH; only a rounding residual is re-credited.
        uint256 residual = vault.totalPendingETH();
        assertLt(residual, 0.05 ether, "convert #2 must deploy ~all pending ETH (defect stranded ~all of it)");

        // Accounting identity: ethDeployed + ethUnabsorbed == ethToAdd. totalEthLocked credits ETH
        // ACTUALLY deployed, NOT the amount offered — the false-accounting half of the defect.
        uint256 deployed = vault.totalEthLocked() - lockedBefore;
        assertEq(deployed, pendingBefore - residual, "totalEthLocked == ETH actually deployed");
        assertGt(deployed, 4.9 ether, "nearly all pending ETH is deployed on convert #2");

        emit log_named_uint("Convert #2 residual re-credited (wei)", residual);
        emit log_named_uint("Convert #2 ETH deployed (wei)", deployed);
    }

    /// @notice The 1% protocol leg, end to end on real V4: LP fees are earned by the vault's live
    ///         position, collected into `accumulatedProtocolFees` by the production collection path,
    ///         and paid out by `withdrawProtocolFees()` to the destination the FACTORY threaded in.
    /// @dev No test seam anywhere in this path — the vault is a plain factory-deployed clone and the
    ///      accrual is real swap fees. Fork-gated (see the contract doc): this does NOT run in CI.
    function test_protocolCut_realAccrual_paysOutToFactoryTreasury() public {
        assertEq(vault.protocolTreasury(), TREASURY, "factory threaded its treasury into the vault");

        // Alice funds the vault and converts, giving it a live full-range V4 position.
        vm.deal(alice, 60 ether);
        vm.prank(alice);
        (bool ok,) = address(vault).call{ value: 10 ether }("");
        require(ok, "contribution failed");
        vault.convertAndAddLiquidity(1);
        assertGt(vault.totalLPUnits(), 0, "vault must hold a live position to earn fees");

        // Generate real swap volume across that pool so the position earns fees.
        address trader = makeAddr("trader");
        vm.etch(trader, "");
        vm.deal(trader, 500 ether);
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(trader);
            (, uint256 usdcOut) = router.swapV4{ value: 50 ether }(
                trader, false, FEE, TICK_SPACING, address(0), alignmentToken, 50 ether, 0, block.timestamp + 1
            );
            vm.startPrank(trader);
            IERC20(alignmentToken).approve(address(router), usdcOut);
            router.swapV4(trader, false, FEE, TICK_SPACING, alignmentToken, address(0), usdcOut, 0, block.timestamp + 1);
            vm.stopPrank();
        }

        // Collection is interval-gated; move past it so the claim triggers a fresh collection.
        vm.warp(block.timestamp + 2 days);

        vm.prank(alice);
        vault.claimFees(); // production path: collect → 80/19/1 split → pay the benefactor leg

        uint256 protocolAccrued = vault.accumulatedProtocolFees();
        assertGt(protocolAccrued, 0, "real LP fees must accrue the 1% protocol leg");

        uint256 treasuryBefore = TREASURY.balance;
        vault.withdrawProtocolFees(); // permissionless
        assertEq(TREASURY.balance - treasuryBefore, protocolAccrued, "protocol cut lands in the treasury");
        assertEq(vault.accumulatedProtocolFees(), 0, "protocol bucket cleared");
    }
}
