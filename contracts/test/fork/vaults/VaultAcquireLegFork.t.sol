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
 * @notice Exit #1 of noesis/mainnet-vault-cannot-acquire-cult: a FIRST convertAndAddLiquidity for CULT,
 *         wired exactly as `DeployMainnet` wires it on mainnet today — the canonical `zQuoter`
 *         (`MainnetAddresses.ZQUOTER`), the network-wide 3000/60 fallback tier, the vault's own
 *         10000/200 pool, and ZAMM's fee-30 pool. No route pin, no depth seed: every pool this file
 *         touches is read as mainnet actually holds it.
 *
 *         `VaultSellLegFork` pins the SELL leg (collected fee tokens → ETH) and says the acquire leg
 *         is "a separate matter" it deliberately keeps out, seeding depth and pinning the route to get
 *         there. This file is that separate matter.
 *
 *         Both vaults currently revert on the first conversion:
 *         - Uni-V4: `zQuoter.getQuotes(ETH, CULT, ethToSwap)` itself reverts for a demo-sized amount —
 *           not because CULT's 1% pool lacks liquidity (it holds a live position and a direct
 *           `zRouter.swapV4` against it fills fine) but because the quoter's own V4 tick-walk reverts
 *           for this pool. `BestRouteAcquirer` degrades a reverting quoter to the vault's FALLBACK leg,
 *           which is wired to `zRouterFee`/`zRouterTickSpacing` — the network-wide 3000/60 tier, not
 *           the vault's own 10000/200 tier — and that tier holds zero CULT liquidity. The fallback
 *           swap's exact-in sale against that empty tier fills nothing, which is below the vault's
 *           own oracle-floored `amountLimit`: `Slippage()`.
 *         - ZAMM: the quoter finds no route either (ZAMM's own fee-30 CULT pool quotes zero), and the
 *           fallback IS that same fee-30 pool — which holds no reserves at all, so the swap against
 *           it reverts `InsufficientOutputAmount()`, bubbled up as `SwapExactInFail()`. There is no
 *           fixed pool for this family to fall back to that isn't already empty.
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
    uint24 constant ROUTER_FEE = 3000; // DeployMainnet's network-wide tier (zrouterFee/zrouterTickSpacing)
    int24 constant ROUTER_TICK_SPACING = 60;
    uint24 constant POOL_FEE = 10000; // CULT's live V4 pool (uniVaultFee/uniVaultTickSpacing)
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

        UniAlignmentVaultFactory uniFactory = new UniAlignmentVaultFactory(
            WETH,
            UNISWAP_V4_POOL_MANAGER,
            address(router),
            ROUTER_FEE,
            ROUTER_TICK_SPACING,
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

    /// @notice Confirms the quoter itself is the first break: `getQuotes` reverts outright for a
    ///         demo-sized ETH->CULT amount, even though CULT's own 1% pool has real, swappable
    ///         liquidity (proven by the direct `swapV4` below). The vault cannot tell "quoter is
    ///         broken for this pool" apart from "no route exists" — both degrade to the same fallback.
    function test_canonicalQuoter_revertsForCult_eventhoughThePoolHasLiquidity() public {
        (bool quoterOk,) = MainnetAddresses.ZQUOTER
            .staticcall(
                abi.encodeWithSignature("getQuotes(bool,address,address,uint256)", false, address(0), CULT, 0.03 ether)
            );
        assertFalse(quoterOk, "zQuoter.getQuotes(ETH, CULT, 0.03 ether) must revert on mainnet today");

        // The pool it was trying to quote is not the problem: a direct swap against it fills.
        uint256 before = IERC20Like(CULT).balanceOf(address(this));
        router.swapV4{ value: 0.03 ether }(
            address(this), false, POOL_FEE, POOL_TICK_SPACING, address(0), CULT, 0.03 ether, 0, type(uint256).max
        );
        assertGt(IERC20Like(CULT).balanceOf(address(this)) - before, 0, "the pool itself fills a direct swap");
    }

    function test_uni_firstConvert_revertsSlippage() public {
        _contribute(address(uni), 0.05 ether);
        // The reverting quoter degrades acquisition to the fixed fallback leg, which is wired to the
        // network-wide 3000/60 tier — a V4 pool for CULT that is initialized but holds zero liquidity,
        // so the fallback swap fills nothing against the vault's own oracle-floored amountLimit.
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
