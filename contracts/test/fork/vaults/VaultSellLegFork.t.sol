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
import { CANONICAL_ZROUTER } from "../VaultUniGraduationFork.t.sol";
import { AnvilFixedRouteQuoter, AnvilV4DepthSeeder, IUniswapV3PoolMinimal } from "script/SeedAnvilShared.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { RouteAcquirer } from "src/shared/RouteAcquirer.sol";

/**
 * @title VaultSellLegFork
 * @notice Both vault families sell the alignment token back to ETH whenever they collect fees and before
 *         every conversion after the first. Configured as mainnet deploys them (canonical zRouter, the
 *         network-wide 3000/60 router tier, CULT on its real pools), that sale used to revert:
 *         - Uni-V4: it went to the factory-wide 3000/60 tier, which holds no ETH/CULT liquidity, while
 *           the vault's position sits in the 1% pool. The second convert and every claim reverted
 *           CurrencyNotSettled.
 *         - ZAMM: it went through zRouter's `swapVZ`, where ZAMM pulls the token from the router, which
 *           has no approval to ZAMM for CULT. Every harvest, and every convert after the pool's first
 *           trade, reverted SwapExactInFail.
 *         These pin the fixed paths: repeat conversions, and real swap fees reaching benefactors and the
 *         protocol and target cuts.
 *
 * @dev Fork-gated: ForkTestBase.loadAddresses() skips without --fork-url.
 *      Run: forge test --mp test/fork/vaults/VaultSellLegFork.t.sol --fork-url $MAINNET_RPC_URL -vv
 */
contract VaultSellLegForkTest is ForkTestBase {
    address constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    // CULT's canonical reference: the WETH/CULT V3 1% pool, as the registry pins it for target CULT.
    address constant CULT_REFERENCE = 0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2;
    address constant ZAMM_V1 = 0x000000000000040470635EB91b7CE4D132D616eD;
    uint256 constant TARGET_ID = 2;
    address constant TREASURY = address(0xFEE);
    uint24 constant ROUTER_FEE = 3000; // DeployMainnet's network-wide tier
    int24 constant ROUTER_TICK_SPACING = 60;
    uint24 constant POOL_FEE = 10000; // CULT's live V4 pool
    int24 constant POOL_TICK_SPACING = 200;
    // CULT's ZAMM pool, keyed as DeployMainnet keys it (0.3%). It holds nothing on mainnet today; the vault's first
    // conversion buys through best-route and seeds it at the market's ratio.
    uint256 constant ZAMM_FEE = 30;

    zRouter router;
    UniAlignmentVault uni;
    ZAMMAlignmentVault zv;
    address alice;
    address trader;

    function setUp() public {
        loadAddresses();
        alice = makeAddr("alice");
        trader = makeAddr("trader");
        vm.etch(alice, "");
        vm.etch(trader, "");
        vm.deal(alice, 10 ether);
        vm.deal(trader, 100 ether);
        vm.etch(CREATEX, CREATEX_BYTECODE);
        // The acquire leg is set up exactly as the dev fork sets it up: a route pin to CULT's 1% pool
        // and depth in that pool, so a buy clears the vault's oracle floor. This file pins the SELL
        // leg; how mainnet acquires CULT (the canonical quoter's CULT quote, the 1% pool's depth) is
        // a separate matter and is kept out of it.
        address quoter = address(new AnvilFixedRouteQuoter(CULT));
        AnvilV4DepthSeeder seeder = new AnvilV4DepthSeeder(
            IPoolManager(UNISWAP_V4_POOL_MANAGER), IUniswapV3PoolMinimal(CULT_REFERENCE), WETH, CULT
        );
        vm.deal(address(this), 24 ether);
        seeder.seedDepth{ value: 24 ether }(
            PoolKey({
                currency0: Currency.wrap(address(0)),
                currency1: Currency.wrap(CULT),
                fee: POOL_FEE,
                tickSpacing: POOL_TICK_SPACING,
                hooks: IHooks(address(0))
            }),
            1800
        );

        router = zRouter(payable(CANONICAL_ZROUTER));
        UniswapVaultPriceValidator validator =
            new UniswapVaultPriceValidator(WETH, UNISWAP_V3_FACTORY, UNISWAP_V4_POOL_MANAGER, 1000, 1800);
        MockAlignmentRegistry registry = new MockAlignmentRegistry();
        registry.setTargetActive(TARGET_ID, true);
        registry.setTokenInTarget(TARGET_ID, CULT, true);
        registry.setReferencePool(
            TARGET_ID, CULT, IAlignmentRegistry.ReferencePool({ pool: CULT_REFERENCE, kind: 0, twapWindow: 1800 })
        );
        MockMasterRegistry masterRegistry = new MockMasterRegistry();

        UniAlignmentVaultFactory uniFactory = new UniAlignmentVaultFactory(
            WETH,
            UNISWAP_V4_POOL_MANAGER,
            address(router),
            ROUTER_FEE,
            ROUTER_TICK_SPACING,
            TREASURY,
            IVaultPriceValidator(address(validator)),
            IAlignmentRegistry(address(registry)),
            address(masterRegistry),
            address(new RouteAcquirer(address(router), quoter, new RouteAcquirer.KnownVenue[](0)))
        );
        uni = UniAlignmentVault(
            payable(uniFactory.deployVault(
                    keccak256("sell-leg-uni"), CULT, TARGET_ID, IVaultPriceValidator(address(0))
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
                    keccak256("sell-leg-zamm"),
                    CULT,
                    TARGET_ID,
                    IZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: CULT, feeOrHook: ZAMM_FEE })
                ))
        );
    }

    /// @dev The depth seeder refunds the ETH it did not place.
    receive() external payable { }

    function _contribute(address vault, uint256 amount) internal {
        vm.prank(alice);
        (bool ok,) = vault.call{ value: amount }("");
        require(ok, "contribution failed");
    }

    // ── Uni-V4 ────────────────────────────────────────────────────────────────────────────────

    function test_uni_routerTier_holdsNoCultLiquidity() public {
        // The premise: a sale on the router tier cannot fill, which is why the vault must not use it.
        vm.prank(trader);
        vm.expectRevert();
        router.swapV4{ value: 0.1 ether }(
            trader, false, ROUTER_FEE, ROUTER_TICK_SPACING, address(0), CULT, 0.1 ether, 0, type(uint256).max
        );
    }

    function test_uni_secondConvert_succeeds() public {
        _contribute(address(uni), 0.05 ether);
        uni.convertAndAddLiquidity(1);
        // The first LP add leaves token dust behind; the second convert sells it before minting.
        assertGt(IERC20Like(CULT).balanceOf(address(uni)), 0, "LP add left token residue to sell");

        _contribute(address(uni), 0.03 ether);
        uni.convertAndAddLiquidity(1);
        assertEq(IERC20Like(CULT).balanceOf(address(uni)) <= 1e15, true, "residue sold, not stranded");
    }

    function test_uni_realSwapFees_payBenefactorAndCuts() public {
        _contribute(address(uni), 0.05 ether);
        uni.convertAndAddLiquidity(1);

        // Volume through the vault's own pool. Buys only: on this fork the 1% pool prices CULT a few
        // percent under the reference TWAP, so a round trip would leave the vault's CULT sale below its
        // oracle floor — the floor doing its job, not the leg failing. Buying lifts the pool toward the
        // reference; the fees land in ETH and the vault still sells its LP-add residue.
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(trader);
            router.swapV4{ value: 2 ether }(
                trader, false, POOL_FEE, POOL_TICK_SPACING, address(0), CULT, 2 ether, 0, type(uint256).max
            );
        }
        vm.warp(block.timestamp + 2 days);

        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 claimed = uni.claimFees();
        assertGt(claimed, 0, "benefactor paid from real fees");
        assertEq(alice.balance - before, claimed, "paid in ETH");
        assertGt(uni.accumulatedProtocolFees(), 0, "protocol cut accrued");
        assertGt(uni.accumulatedTargetFees(), 0, "target cut accrued");

        uint256 treasuryBefore = TREASURY.balance;
        uint256 protocol = uni.accumulatedProtocolFees();
        uni.withdrawProtocolFees();
        assertEq(TREASURY.balance - treasuryBefore, protocol, "protocol cut withdrawn");
    }

    // ── ZAMM ──────────────────────────────────────────────────────────────────────────────────

    function _tradeZamm() internal {
        // ETH in needs no router approval, so a trader can always buy through zRouter.
        vm.prank(trader);
        router.swapVZ{ value: 0.002 ether }(
            trader, false, ZAMM_FEE, address(0), CULT, 0, 0, 0.002 ether, 0, type(uint256).max - 1
        );
        vm.roll(block.number + 1);
    }

    function test_zamm_canonicalRouter_cannotSellCult() public {
        // The premise: a CULT sale through the canonical router's swapVZ reverts, approval or not.
        _contribute(address(zv), 0.01 ether);
        zv.convertAndAddLiquidity(1, 0, 0);
        _tradeZamm();
        uint256 bal = IERC20Like(CULT).balanceOf(trader);
        vm.startPrank(trader);
        IERC20Like(CULT).approve(address(router), bal);
        vm.expectRevert();
        router.swapVZ(trader, false, ZAMM_FEE, CULT, address(0), 0, 0, bal, 0, type(uint256).max - 1);
        vm.stopPrank();
    }

    function test_zamm_harvestAfterTrade_paysBenefactorAndCuts() public {
        _contribute(address(zv), 0.01 ether);
        zv.convertAndAddLiquidity(1, 0, 0);
        _tradeZamm();

        uint256 collected = zv.harvest(0);
        assertGt(collected, 0, "real fees harvested");
        assertGt(zv.accumulatedProtocolFees(), 0, "protocol cut accrued");
        assertGt(zv.accumulatedTargetFees(), 0, "target cut accrued");

        uint256 owed = zv.calculateClaimableAmount(alice);
        assertGt(owed, 0, "benefactor has fees to claim");
        uint256 before = alice.balance;
        vm.prank(alice);
        zv.claimFees();
        assertEq(alice.balance - before, owed, "benefactor paid");

        uint256 treasuryBefore = TREASURY.balance;
        uint256 protocol = zv.accumulatedProtocolFees();
        zv.withdrawProtocolFees();
        assertEq(TREASURY.balance - treasuryBefore, protocol, "protocol cut withdrawn");
    }

    function test_zamm_secondConvertAfterTrade_succeeds() public {
        _contribute(address(zv), 0.01 ether);
        zv.convertAndAddLiquidity(1, 0, 0);
        _tradeZamm();

        _contribute(address(zv), 0.01 ether);
        zv.convertAndAddLiquidity(1, 0, 0);
        assertGt(zv.accumulatedProtocolFees(), 0, "the convert crystallized the trade's fees first");
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}
