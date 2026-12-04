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
 *         today — the canonical `zQuoter`, and the Uni factory's fee/tickSpacing read straight from
 *         `DeployCore._uniVaultFee`/`_uniVaultTickSpacing` (10000/200, CULT's own live pool; there is
 *         no separate "network tier" fallback for the acquire leg post uni-vault-repeat-conversion-
 *         reverts — that pair now feeds the factory directly). No route pin, no depth seed: every
 *         pool this file touches is read as mainnet actually holds it.
 *
 *         `VaultSellLegFork` pins the SELL leg (collected fee tokens → ETH) and keeps the acquire leg
 *         out as "a separate matter". This file is that separate matter, and the finding is NOT a
 *         routing bug:
 *
 *         - The canonical `zQuoter.getQuotes(ETH, CULT, ...)` reverts outright above ~0.001 ETH —
 *           a bug in the shared, third-party quoter's own V4 tick-walk, not in anything this repo
 *           owns. `BestRouteAcquirer` correctly degrades a reverting quoter to the vault's FIXED
 *           fallback leg, which is wired to the vault's OWN pool (10000/200) — the one with real
 *           liquidity, confirmed by a direct `swapV4` filling cleanly.
 *         - So the fallback swap DOES fill. The blocker is downstream of that: the vault's own
 *           oracle floor (`UniswapVaultPriceValidator`, 5% max deviation from the canonical TWAP
 *           reference) rejects the fill once the swap is large enough to move the pool's price, or
 *           the reference and the pool have simply diverged, past that band. Measured directly
 *           against the pool: a 0.001 ETH swap prices ~2.8% under the reference (passes); 0.005 ETH
 *           prices ~6.9% under (fails); 0.025 ETH prices ~25% under (fails hard). This is a real
 *           depth/price problem, not a wiring defect — the oracle floor is doing exactly its job of
 *           refusing a fill it cannot trust.
 *         - A FIRST convert at a small-enough size clears the floor and completes
 *           (`test_uni_smallContribution_firstConvertSucceeds`). A SECOND convert at the same small
 *           size does not: `calculateSwapProportion` runs its real (non-stale-tick) path once the
 *           first convert stamps nonzero ticks, which changes how much ETH the second swap offers,
 *           and that is enough added price impact to trip the same floor again
 *           (`test_uni_secondConvert_stillReverts`). CULT's Uni-V4 pool does not have enough depth
 *           today for two demo-sized converts back to back, at any contribution size tried.
 *         - ZAMM: the quoter finds no route (ZAMM's own fee-30 CULT pool quotes zero, cleanly), and
 *           the fallback IS that same fee-30 pool — which holds no reserves at all, so the swap
 *           against it reverts `InsufficientOutputAmount()`, bubbled up as `SwapExactInFail()`.
 *           There is no fixed pool for this family to fall back to that isn't already empty, and no
 *           contribution size clears it.
 *
 * @dev Fork-gated: `ForkTestBase.loadAddresses()` skips without `--fork-url`.
 *      Run: forge test --mp test/fork/vaults/VaultAcquireLegFork.t.sol --fork-url $MAINNET_RPC_URL -vv
 */
contract VaultAcquireLegForkTest is ForkTestBase {
    address constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    // CULT's canonical reference: the WETH/CULT V3 1% pool, as the registry pins it for target CULT.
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

    /// @notice The quoter is broken for CULT, but that is not why the vault fails: its fallback
    ///         already lands on the pool with real liquidity.
    function test_canonicalQuoter_revertsForCult_eventhoughThePoolHasLiquidity() public {
        (bool quoterOk,) = MainnetAddresses.ZQUOTER
            .staticcall(
                abi.encodeWithSignature("getQuotes(bool,address,address,uint256)", false, address(0), CULT, 0.03 ether)
            );
        assertFalse(quoterOk, "zQuoter.getQuotes(ETH, CULT, 0.03 ether) must revert on mainnet today");

        uint256 before = IERC20Like(CULT).balanceOf(address(this));
        router.swapV4{ value: 0.03 ether }(
            address(this), false, POOL_FEE, POOL_TICK_SPACING, address(0), CULT, 0.03 ether, 0, type(uint256).max
        );
        assertGt(IERC20Like(CULT).balanceOf(address(this)) - before, 0, "the pool itself fills a direct swap");
    }

    /// @notice A demo-sized contribution (0.05 ETH) moves CULT's V4 pool price far enough from the
    ///         canonical TWAP reference that the vault's own 5% oracle floor correctly refuses the
    ///         fill. Depth, not code, is what is missing.
    function test_uni_demoSizedFirstConvert_revertsSlippage() public {
        _contribute(address(uni), 0.05 ether);
        vm.expectRevert(zRouter.Slippage.selector);
        uni.convertAndAddLiquidity(1);
    }

    /// @notice A small-enough contribution DOES clear the floor and complete end to end.
    function test_uni_smallContribution_firstConvertSucceeds() public {
        _contribute(address(uni), 0.004 ether);
        uni.convertAndAddLiquidity(1);
        assertGt(uni.totalLPUnits(), 0, "first convert must book a live LP position");
    }

    /// @notice The same small size fails on the SECOND convert: `calculateSwapProportion`'s real
    ///         (non-stale-tick) path offers more ETH to the swap once the first convert stamps
    ///         nonzero ticks, and that added price impact trips the floor again. No contribution
    ///         size tried clears both converts back to back.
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
