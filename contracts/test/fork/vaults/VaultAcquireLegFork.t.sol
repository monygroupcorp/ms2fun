// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { ForkTestBase } from "../helpers/ForkTestBase.sol";
import { UniAlignmentVault } from "src/vaults/uni/UniAlignmentVault.sol";
import { UniAlignmentVaultFactory } from "src/vaults/uni/UniAlignmentVaultFactory.sol";
import { ZAMMAlignmentVault, IZAMM } from "src/vaults/zamm/ZAMMAlignmentVault.sol";
import { ZAMMAlignmentVaultFactory } from "src/vaults/zamm/ZAMMAlignmentVaultFactory.sol";
import { UniswapVaultPriceValidator } from "src/peripherals/UniswapVaultPriceValidator.sol";
import { IVaultPriceValidator } from "src/interfaces/IVaultPriceValidator.sol";
import { zRouter } from "src/peripherals/zRouter.sol";
import { MockAlignmentRegistry } from "../../mocks/MockAlignmentRegistry.sol";
import { MockMasterRegistry } from "../../mocks/MockMasterRegistry.sol";
import { IAlignmentRegistry } from "src/master/interfaces/IAlignmentRegistry.sol";
import { CREATEX } from "src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { MainnetAddresses } from "script/MainnetAddresses.sol";
import { RouteAcquirer } from "src/shared/RouteAcquirer.sol";

/**
 * @title VaultAcquireLegFork
 * @notice CULT's first and second `convertAndAddLiquidity`, wired exactly as `DeployMainnet`/
 *         `DeployCore` wire it on mainnet (canonical `zQuoter` behind one `RouteAcquirer`; Uni factory
 *         fee/tickSpacing read straight from `DeployCore._uniVaultFee`/`_uniVaultTickSpacing`,
 *         10000/200). No route pin, no depth seed: every pool this file touches is read as mainnet
 *         actually holds it.
 *
 *         CULT is NOT thin on mainnet. The Uniswap V3 1% pool at `CULT_REFERENCE`
 *         (0xC4ce...926f2) — the exact pool the alignment registry already pins as CULT's price
 *         reference — holds over 1,000 WETH and prices a 3 ETH buy within ~2% of its 0.1 ETH
 *         price (`test_deepV3Pool_hasLowPriceImpactAtDemoSizes`). What used to stop the vault was
 *         reaching it:
 *
 *         - The canonical `zQuoter.getQuotes(ETH, CULT, ...)` reverts outright above ~0.001 ETH — a
 *           bug in the shared, third-party quoter's own V4 tick-walk (NOT the V3 leg, which quotes
 *           the deep pool fine on its own). That one bad V4 candidate kills the whole aggregate call
 *           (`test_canonicalQuoter_revertsForCult_butV3LegAloneQuotesFine`).
 *         - Without a way past that, acquisition fell back to the vault's OWN V4 pool (10000/200),
 *           which is real but comparatively thin, and the vault's 5% oracle floor (benchmarked
 *           against the deep V3 pool, correctly) refused the fill. The same swap through the deep V3
 *           pool clears that floor (`test_sameSwapThroughDeepV3Pool_wouldClearTheFloor`).
 *         - `RouteAcquirer` answers a failed aggregate with a per-venue sweep, each candidate quoted
 *           on its own, so the deep V3 pool is found and used. A demo-sized 0.05 ETH first convert
 *           and a second convert after it both complete, and both buy through the V3 1% pool
 *           (`test_uni_demoSizedFirstConvert_succeeds`, `test_uni_secondConvert_succeeds`).
 *         - The ZAMM vault reaches the same pool: its first convert buys through the V3 1% pool and
 *           seeds the vault's own fee-30 ZAMM pool, which held no reserves before
 *           (`test_zamm_firstConvert_buysThroughV3AndSeedsItsPool`).
 *
 * @dev Fork-gated: `ForkTestBase.loadAddresses()` skips without `--fork-url`.
 *      Run: forge test --mp test/fork/vaults/VaultAcquireLegFork.t.sol --fork-url $MAINNET_RPC_URL -vv
 */
contract VaultAcquireLegForkTest is ForkTestBase {
    address constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    // CULT's canonical reference: the deep WETH/CULT V3 1% pool, as the registry pins it for CULT.
    address constant CULT_REFERENCE = 0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2;
    address constant ZAMM_V1 = 0x000000000000040470635EB91b7CE4D132D616eD;
    uint256 constant TARGET_ID = 2;
    address constant TREASURY = address(0xFEE);
    uint24 constant POOL_FEE = 10000; // CULT's live V4 pool == DeployCore._uniVaultFee(cfg) on mainnet
    int24 constant POOL_TICK_SPACING = 200;
    uint256 constant ZAMM_FEE = 30; // DeployMainnet's zammFeeOrHook

    zRouter router;
    UniAlignmentVault uni;
    ZAMMAlignmentVault zv;
    address alice;

    function setUp() public {
        loadAddresses();
        alice = makeAddr("alice");
        vm.etch(alice, "");
        vm.deal(alice, 10 ether);
        vm.etch(CREATEX, CREATEX_BYTECODE);

        // The canonical mainnet zQuoter DeployMainnet wires in (`cfg.zQuoter`). No route pin, no
        // depth seed: this is the real, deployed, immutable quoter against real mainnet pool state.
        address quoter = MainnetAddresses.ZQUOTER;
        require(quoter.code.length > 0, "canonical zQuoter has no code at this fork block");

        router = zRouter(payable(MainnetAddresses.ZROUTER));
        UniswapVaultPriceValidator validator =
            new UniswapVaultPriceValidator(WETH, UNISWAP_V3_FACTORY, UNISWAP_V4_POOL_MANAGER, 1000, 1800);
        MockAlignmentRegistry registry = new MockAlignmentRegistry();
        registry.setTargetActive(TARGET_ID, true);
        registry.setTokenInTarget(TARGET_ID, CULT, true);
        registry.setReferencePool(
            TARGET_ID, CULT, IAlignmentRegistry.ReferencePool({ pool: CULT_REFERENCE, kind: 0, twapWindow: 1800 })
        );
        MockMasterRegistry masterRegistry = new MockMasterRegistry();

        // The factory's fee/tickSpacing args ARE DeployCore._uniVaultFee/_uniVaultTickSpacing on
        // mainnet (10000/200) — not DeployMainnet's zrouterFee/zrouterTickSpacing (3000/60), which
        // post uni-vault-repeat-conversion-reverts feeds only the graduation pool, a different
        // contract entirely. Verified against a real `DeployCore.deploy()` run on this fork.
        UniAlignmentVaultFactory uniFactory = new UniAlignmentVaultFactory(
            WETH,
            UNISWAP_V4_POOL_MANAGER,
            address(router),
            POOL_FEE,
            POOL_TICK_SPACING,
            TREASURY,
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(registry)),
            address(masterRegistry),
            address(new RouteAcquirer(address(router), quoter, new RouteAcquirer.KnownVenue[](0)))
        );
        uni = UniAlignmentVault(
            payable(uniFactory.deployVault(
                    keccak256("acquire-leg-uni"), CULT, TARGET_ID, IVaultPriceValidator(address(0))
                ))
        );
        uniFactory.setVaultPoolKey(
            address(uni),
            PoolKey({
                currency0: Currency.wrap(address(0)),
                currency1: Currency.wrap(CULT),
                fee: POOL_FEE,
                tickSpacing: POOL_TICK_SPACING,
                hooks: IHooks(address(0))
            })
        );

        ZAMMAlignmentVaultFactory zammFactory = new ZAMMAlignmentVaultFactory(
            ZAMM_V1,
            address(router),
            WETH,
            TREASURY,
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(registry)),
            address(masterRegistry),
            address(new RouteAcquirer(address(router), quoter, new RouteAcquirer.KnownVenue[](0)))
        );
        zv = ZAMMAlignmentVault(
            payable(zammFactory.deployVault(
                    keccak256("acquire-leg-zamm"),
                    CULT,
                    TARGET_ID,
                    IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: CULT, feeOrHook: ZAMM_FEE })
                ))
        );
    }

    function _contribute(address vault, uint256 amount) internal {
        vm.prank(alice);
        (bool ok,) = vault.call{ value: amount }("");
        require(ok, "contribution failed");
    }

    /// @notice CULT's deep pool really is deep: holds over 1,000 WETH, and a 3 ETH buy prices within
    ///         ~2% of a 0.1 ETH buy.
    function test_deepV3Pool_hasLowPriceImpactAtDemoSizes() public {
        assertGt(IERC20Like(WETH).balanceOf(CULT_REFERENCE), 1000 ether, "CULT's V3 1% pool holds real depth");

        uint256 before = IERC20Like(CULT).balanceOf(address(this));
        router.swapV3{ value: 3 ether }(address(this), false, POOL_FEE, address(0), CULT, 3 ether, 0, type(uint256).max);
        uint256 got3 = IERC20Like(CULT).balanceOf(address(this)) - before;

        before = IERC20Like(CULT).balanceOf(address(this));
        router.swapV3{ value: 0.1 ether }(
            address(this), false, POOL_FEE, address(0), CULT, 0.1 ether, 0, type(uint256).max
        );
        uint256 got01 = IERC20Like(CULT).balanceOf(address(this)) - before;

        // Linear would be got3 == 30 * got01. Allow real price impact but it must stay small.
        assertApproxEq(got3, got01 * 30, 200, "3 ETH prices within 2% of linear vs 0.1 ETH on the deep pool");
    }

    /// @notice The quoter's aggregate call reverts for CULT, but the V3 leg it would have picked —
    ///         the deep pool — quotes fine in isolation. The aggregate's own bug, not thin liquidity,
    ///         is what loses the route.
    function test_canonicalQuoter_revertsForCult_butV3LegAloneQuotesFine() public {
        (bool quoterOk,) = MainnetAddresses.ZQUOTER
            .staticcall(
                abi.encodeWithSignature("getQuotes(bool,address,address,uint256)", false, address(0), CULT, 0.03 ether)
            );
        assertFalse(quoterOk, "zQuoter.getQuotes(ETH, CULT, 0.03 ether) must revert on mainnet today");

        (bool v3Ok, bytes memory ret) = MainnetAddresses.ZQUOTER
            .staticcall(
                abi.encodeWithSignature(
                    "quoteV3(bool,address,address,uint24,uint256)", false, address(0), CULT, POOL_FEE, 0.03 ether
                )
            );
        assertTrue(v3Ok, "the V3 leg alone must quote successfully");
        (, uint256 v3Out) = abi.decode(ret, (uint256, uint256));
        assertGt(v3Out, 0, "and it must find real output on the deep pool");
    }

    /// @notice Proof the defect is routing: the exact 0.025 ETH swap the vault's V4-only fallback fails
    ///         on clears the vault's own floor easily when sent through the deep V3 pool instead.
    function test_sameSwapThroughDeepV3Pool_wouldClearTheFloor() public {
        uint256 v4Out = _quote(POOL_FEE, false, 0.025 ether); // what the V4-only fallback got (see below)
        uint256 before = IERC20Like(CULT).balanceOf(address(this));
        router.swapV3{ value: 0.025 ether }(
            address(this), false, POOL_FEE, address(0), CULT, 0.025 ether, 0, type(uint256).max
        );
        uint256 v3Out = IERC20Like(CULT).balanceOf(address(this)) - before;

        // Measured on mainnet: the vault's floor on this exact trade demanded >= 409500.79 CULT; the
        // V4-only fallback delivered 328264.93 (fails). V3 delivers enough to clear it with margin.
        assertGt(v3Out, 409_500e18, "V3 alone clears the floor the V4-only fallback failed");
        assertLt(v4Out, v3Out, "V4's fallback genuinely delivers less than the deep V3 route would");
    }

    function _quote(uint24 fee, bool exactOut, uint256 amount) internal returns (uint256 out) {
        uint256 before = IERC20Like(CULT).balanceOf(address(this));
        router.swapV4{ value: amount }(
            address(this), exactOut, fee, POOL_TICK_SPACING, address(0), CULT, amount, 0, type(uint256).max
        );
        out = IERC20Like(CULT).balanceOf(address(this)) - before;
    }

    /// @notice A demo-sized contribution (0.05 ETH) converts on the first try, and the CULT comes
    ///         out of the deep V3 1% pool, not the vault's own thin V4 pool.
    function test_uni_demoSizedFirstConvert_succeeds() public {
        _contribute(address(uni), 0.05 ether);
        uint256 deepPoolCult = IERC20Like(CULT).balanceOf(CULT_REFERENCE);

        uni.convertAndAddLiquidity(1);

        assertGt(uni.totalLPUnits(), 0, "first convert must book a live LP position");
        assertLt(IERC20Like(CULT).balanceOf(CULT_REFERENCE), deepPoolCult, "CULT bought from the deep V3 pool");
        assertEq(address(uni.acquirer()).balance, 0, "acquirer holds no ETH after the convert");
        assertEq(IERC20Like(CULT).balanceOf(address(uni.acquirer())), 0, "acquirer holds no CULT after the convert");
    }

    /// @notice A small contribution completes end to end too.
    function test_uni_smallContribution_firstConvertSucceeds() public {
        _contribute(address(uni), 0.004 ether);
        uni.convertAndAddLiquidity(1);
        assertGt(uni.totalLPUnits(), 0, "first convert must book a live LP position");
    }

    /// @notice The SECOND convert succeeds as well. Once the first convert stamps nonzero ticks,
    ///         `calculateSwapProportion` offers more ETH to the swap; through the deep V3 pool that
    ///         larger buy still clears the oracle floor.
    function test_uni_secondConvert_succeeds() public {
        _contribute(address(uni), 0.05 ether);
        uni.convertAndAddLiquidity(1);
        uint256 lpAfterFirst = uni.totalLPUnits();
        assertGt(lpAfterFirst, 0, "first convert succeeds");

        _contribute(address(uni), 0.05 ether);
        uint256 deepPoolCult = IERC20Like(CULT).balanceOf(CULT_REFERENCE);
        uni.convertAndAddLiquidity(1);

        assertGt(uni.totalLPUnits(), lpAfterFirst, "second convert adds to the LP position");
        assertLt(IERC20Like(CULT).balanceOf(CULT_REFERENCE), deepPoolCult, "CULT bought from the deep V3 pool");
        // What stays pending is the LP add's rounding residual, re-credited for the next convert.
        assertLt(uni.totalPendingETH(), 0.05 ether / 100, "nearly all of the second contribution deployed");
    }

    /// @notice The ZAMM vault buys its CULT the same way, through the deep V3 pool, and its first
    ///         convert seeds the vault's own fee-30 ZAMM pool, which held nothing before.
    function test_zamm_firstConvert_buysThroughV3AndSeedsItsPool() public {
        _contribute(address(zv), 0.01 ether);
        uint256 deepPoolCult = IERC20Like(CULT).balanceOf(CULT_REFERENCE);

        zv.convertAndAddLiquidity(1, 0, 0);

        assertLt(IERC20Like(CULT).balanceOf(CULT_REFERENCE), deepPoolCult, "CULT bought from the deep V3 pool");
        assertGt(zv.totalContributions(), 0, "the contribution converted");
        assertGt(zv.lpBalance(), 0, "the vault holds LP in its own ZAMM pool");
        assertEq(zv.pendingContribution(alice), 0, "nothing left pending for the contributor");
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
