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
import { IAlignmentRegistry } from "src/master/interfaces/IAlignmentRegistry.sol";
import { CREATEX } from "src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { MainnetAddresses } from "script/MainnetAddresses.sol";

/**
 * @title VaultAcquireLegFork
 * @notice Exit #1 of noesis/mainnet-vault-cannot-acquire-cult: CULT's first and second
 *         `convertAndAddLiquidity`, wired exactly as `DeployMainnet`/`DeployCore` wire it on mainnet
 *         today (canonical `zQuoter`; Uni factory fee/tickSpacing read straight from
 *         `DeployCore._uniVaultFee`/`_uniVaultTickSpacing`, 10000/200). No route pin, no depth seed:
 *         every pool this file touches is read as mainnet actually holds it.
 *
 *         CULT is NOT thin on mainnet. The Uniswap V3 1% pool at `CULT_REFERENCE`
 *         (0xC4ce...926f2) — the exact pool the alignment registry already pins as CULT's price
 *         reference — holds over 1,090 WETH and prices a 3 ETH buy within ~0.6% of its 0.1 ETH
 *         price (`test_deepV3Pool_hasLowPriceImpactAtDemoSizes`). The problem is that the vault
 *         cannot REACH that pool when it needs to:
 *
 *         - The canonical `zQuoter.getQuotes(ETH, CULT, ...)` reverts outright above ~0.001 ETH — a
 *           bug in the shared, third-party quoter's own V4 tick-walk (NOT the V3 leg, which quotes
 *           the deep pool fine on its own). That one bad V4 candidate kills the whole aggregate call
 *           before `_pickBest` ever runs, so the vault loses the V3 route it would otherwise have
 *           picked (`test_canonicalQuoter_revertsForCult_butV3LegAloneQuotesFine`).
 *         - `BestRouteAcquirer`'s FIXED fallback — engaged whenever the quoter call reverts — only
 *           knows how to retry via V4 (`swapV4`, hardcoded). It has no V3 leg, so it swaps against
 *           the vault's OWN V4 pool (10000/200) instead — a pool that is real but comparatively thin:
 *           a 0.025 ETH buy moves its price ~25% off the reference. The vault's own 5% oracle floor
 *           (benchmarked against the DEEP V3 pool, correctly) then refuses the fill.
 *         - Proof the fix is routing, not liquidity: the EXACT SAME 0.025 ETH swapped through the
 *           deep V3 pool instead delivers enough CULT to comfortably clear that same floor
 *           (`test_sameSwapThroughDeepV3Pool_wouldClearTheFloor`). `UniAlignmentVault` even carries a
 *           `v3PreferredFee` field (default 3000) that looks built for exactly this — a V3 fallback
 *           leg — but nothing in `_doSwapAndLP`/`BestRouteAcquirer` ever reads it.
 *         - A small-enough contribution (demo-sized but not "withdraw 0.001 ETH" sized) still clears
 *           the V4-only path's floor on a FIRST convert; the SECOND convert at the same size does
 *           not, because `calculateSwapProportion`'s real (non-stale-tick) path offers more ETH once
 *           the first convert stamps nonzero ticks, adding enough price impact to trip the floor
 *           again (`test_uni_smallContribution_firstConvertSucceeds`,
 *           `test_uni_secondConvert_stillReverts`).
 *         - ZAMM is the one family genuinely short of liquidity: the quoter finds no route (ZAMM's
 *           own fee-30 CULT pool quotes zero, cleanly), and the fallback IS that same fee-30 pool,
 *           which holds no reserves at all (`test_zamm_firstConvert_reverts`). No routing fix reaches
 *           a pool that holds nothing.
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
            quoter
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
            quoter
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

    /// @notice CULT's deep pool really is deep: holds over 1,090 WETH, and a 3 ETH buy prices within
    ///         ~1% of a 0.1 ETH buy. Not the pool the vault's fallback can reach.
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

    /// @notice Proof the fix is routing: the exact 0.025 ETH swap the vault's V4-only fallback fails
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

    /// @notice A demo-sized contribution (0.05 ETH) moves CULT's V4 pool price far enough from the
    ///         canonical TWAP reference that the vault's own 5% oracle floor correctly refuses the
    ///         fill — because the fallback cannot reach the deep pool, not because CULT lacks depth.
    function test_uni_demoSizedFirstConvert_revertsSlippage() public {
        _contribute(address(uni), 0.05 ether);
        vm.expectRevert(zRouter.Slippage.selector);
        uni.convertAndAddLiquidity(1);
    }

    /// @notice A small-enough contribution DOES clear the V4-only path's floor and completes end to end.
    function test_uni_smallContribution_firstConvertSucceeds() public {
        _contribute(address(uni), 0.004 ether);
        uni.convertAndAddLiquidity(1);
        assertGt(uni.totalLPUnits(), 0, "first convert must book a live LP position");
    }

    /// @notice The same small size fails on the SECOND convert: `calculateSwapProportion`'s real
    ///         (non-stale-tick) path offers more ETH to the swap once the first convert stamps
    ///         nonzero ticks, and that added price impact trips the V4-only path's floor again.
    function test_uni_secondConvert_stillReverts() public {
        _contribute(address(uni), 0.004 ether);
        uni.convertAndAddLiquidity(1);
        assertGt(uni.totalLPUnits(), 0, "first convert succeeds");

        _contribute(address(uni), 0.004 ether);
        vm.expectRevert(zRouter.Slippage.selector);
        uni.convertAndAddLiquidity(1);
    }

    function test_zamm_firstConvert_reverts() public {
        _contribute(address(zv), 0.01 ether);
        // No usable route anywhere: the quoter finds none, and the fixed fallback IS the vault's own
        // fee-30 ZAMM pool, which holds no reserves at all — the swap against it reverts
        // InsufficientOutputAmount(), which zRouter's own swapVZ leg bubbles up as SwapExactInFail().
        vm.expectRevert(zRouter.SwapExactInFail.selector);
        zv.convertAndAddLiquidity(1, 0, 0);
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
