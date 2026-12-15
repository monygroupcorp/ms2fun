// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolManager } from "v4-core/PoolManager.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolModifyLiquidityTest } from "../../../lib/v4-core/src/test/PoolModifyLiquidityTest.sol";

import { LiquidityDeployerModule } from "../../../src/factories/erc404/LiquidityDeployerModule.sol";
import { ILiquidityDeployerModule } from "../../../src/interfaces/ILiquidityDeployerModule.sol";
import { UniTitheHookFactory } from "../../../src/factories/erc404/hooks/UniTitheHookFactory.sol";
import { IAlignmentVault } from "../../../src/interfaces/IAlignmentVault.sol";
import { MockMasterRegistry } from "../../mocks/MockMasterRegistry.sol";
import { MockVault, TestToken } from "../../hooks/UniAlignmentV4Hook_RealSettlement.t.sol";

/**
 * @title GraduationRecoversReSkewedEmptyPoolTest
 * @notice `graduation-restores-a-skewed-empty-pool`: a graduation into a Uniswap v4 pool a third party
 *         pre-initialized at a wrong price, with no liquidity resting in it, succeeds in one
 *         transaction — the module resets the empty pool's price inside its own unlock
 *         (`PreInitRecoverableRealV4.t.sol` proved the swap mechanics in isolation; this drives the
 *         same recovery through a REAL `LiquidityDeployerModule.deployLiquidity` call against a REAL
 *         in-memory v4-core `PoolManager`, on both the hookless key and the hooked key). A pool that
 *         already holds liquidity at a skewed price is untouched: that is audit M-1's guard, and it
 *         still reverts `PoolPriceMismatch`.
 *
 *         Runs ONLY under `FOUNDRY_CONFIG=foundry.v4.toml` (skip-excluded from the default 0.8.28
 *         profile in foundry.toml, reached by scripts/real-v4-gate.sh, same as the other real-v4
 *         hunt proofs).
 */
contract GraduationRecoversReSkewedEmptyPoolTest is Test {
    /// @dev Stands in for the graduating ERC404 instance; the module handshakes this at graduation.
    function markGraduationSkipNFT(address) external { }

    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    PoolManager internal manager;
    PoolModifyLiquidityTest internal modifyLiquidityRouter;
    UniTitheHookFactory internal factory;
    LiquidityDeployerModule internal module;
    MockMasterRegistry internal registry;
    MockVault internal vault;
    TestToken internal token;

    Currency internal ethCurrency;
    Currency internal tokenCurrency;

    address internal constant WETH = address(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    address internal owner = address(0xB055);
    address internal attacker = address(0xA77AC4);

    uint256 internal constant HOOK_FEE_BIPS = 100;
    uint24 internal constant LP_FEE_RATE = 3000;
    uint24 internal constant POOL_FEE = 3000;
    int24 internal constant TICK_SPACING = 60;

    uint256 internal constant ETH_RESERVE = 100 ether;
    uint256 internal constant TOKEN_RESERVE = 1_000_000 ether;

    /// @dev A round price far outside MAX_INIT_PRICE_DEVIATION_BPS (100 bps) in either direction from
    ///      whatever ratio the real graduation below settles at — the module derives its own intended
    ///      price from the reserve ratio, so this need not (and does not try to) match it.
    uint160 internal constant SKEWED = 79_228_162_514_264_337_593_543_950_336 * 1000;

    function setUp() public {
        manager = new PoolManager(address(this));
        modifyLiquidityRouter = new PoolModifyLiquidityTest(manager);
        token = new TestToken();
        tokenCurrency = Currency.wrap(address(token));
        ethCurrency = CurrencyLibrary.ADDRESS_ZERO;
        vault = new MockVault();
        registry = new MockMasterRegistry();
        factory = new UniTitheHookFactory(IPoolManager(address(manager)), WETH, owner, address(registry));
        module = new LiquidityDeployerModule(address(manager), WETH, POOL_FEE, TICK_SPACING, address(registry));
    }

    function _hooklessKey() internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: ethCurrency,
            currency1: tokenCurrency,
            fee: POOL_FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(0))
        });
    }

    /// @dev The hooked graduation key, at the exact hook address the module will deploy at graduation
    ///      (same factory call, same arguments — deterministic by init-code hash, so an attacker can
    ///      mine and deploy it ahead of time, as `PreInitRecoverableRealV4Test` already demonstrates).
    function _hookedKey() internal returns (PoolKey memory) {
        address hookAddr = factory.deployHook(
            IAlignmentVault(payable(address(vault))),
            address(this),
            HOOK_FEE_BIPS,
            LP_FEE_RATE,
            address(token),
            TICK_SPACING
        );
        return PoolKey({
            currency0: ethCurrency,
            currency1: tokenCurrency,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(hookAddr)
        });
    }

    /// @dev `vm.expectRevert` arms only the very next call, so minting and dealing (which themselves
    ///      make calls) must happen before it is set — callers that need it call this to prepare, then
    ///      invoke `deployLiquidity` themselves as their own next call.
    function _prepareGraduation() internal {
        token.mint(address(module), TOKEN_RESERVE);
        vm.deal(address(this), ETH_RESERVE);
    }

    function _deployParams() internal view returns (ILiquidityDeployerModule.DeployParams memory) {
        return ILiquidityDeployerModule.DeployParams({
            ethReserve: ETH_RESERVE,
            tokenReserve: TOKEN_RESERVE,
            protocolTreasury: address(0),
            vault: address(vault),
            token: address(token),
            instance: address(this),
            creator: address(0),
            carveEth: 0,
            excessEth: 0
        });
    }

    function _graduate() internal {
        _prepareGraduation();
        module.deployLiquidity{ value: ETH_RESERVE }(_deployParams());
    }

    /// @notice Hookless key: a front-runner pre-initializes the empty pool at ~1000x the eventual
    ///         graduation price. Graduation still succeeds, the price is no longer the skewed one, and
    ///         real liquidity lands in the pool.
    function test_graduatesThroughReSkewedEmptyPool_hookless() public {
        PoolKey memory key = _hooklessKey();

        vm.prank(attacker);
        manager.initialize(key, SKEWED);

        _graduate(); // must not revert

        (uint160 finalPrice,,,) = StateLibrary.getSlot0(IPoolManager(address(manager)), key.toId());
        assertTrue(finalPrice != SKEWED, "the attacker's price did not survive graduation");
        assertGt(
            StateLibrary.getLiquidity(IPoolManager(address(manager)), key.toId()),
            0,
            "real liquidity was added to the recovered pool"
        );
    }

    /// @notice Hooked key: the same recovery, through the pool the hook factory lets anyone deploy
    ///         ahead of graduation.
    function test_graduatesThroughReSkewedEmptyPool_hooked() public {
        module.setAlignmentHookFactory(address(factory));
        module.setHookFeeBips(HOOK_FEE_BIPS);
        module.setLpFeeRate(LP_FEE_RATE);

        PoolKey memory key = _hookedKey();

        vm.prank(attacker);
        manager.initialize(key, SKEWED);

        _graduate(); // must not revert

        (uint160 finalPrice,,,) = StateLibrary.getSlot0(IPoolManager(address(manager)), key.toId());
        assertTrue(finalPrice != SKEWED, "the attacker's price did not survive graduation");
        assertGt(
            StateLibrary.getLiquidity(IPoolManager(address(manager)), key.toId()),
            0,
            "real liquidity was added to the recovered hooked pool"
        );
    }

    /// @notice M-1 unchanged: a pool already holding liquidity at a skewed price is left alone —
    ///         graduation reverts `PoolPriceMismatch` rather than adding into it or disturbing it.
    function test_graduationStillRevertsWhenPoolAlreadyHoldsLiquidity() public {
        PoolKey memory key = _hooklessKey();

        vm.prank(attacker);
        manager.initialize(key, SKEWED);

        // A real, tiny LP position at the skewed price — not merely an initialized price.
        token.mint(address(this), TOKEN_RESERVE);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.deal(address(this), 10 ether);
        IPoolManager.ModifyLiquidityParams memory lp = IPoolManager.ModifyLiquidityParams({
            tickLower: TickMath.minUsableTick(TICK_SPACING),
            tickUpper: TickMath.maxUsableTick(TICK_SPACING),
            liquidityDelta: 1000,
            salt: 0
        });
        modifyLiquidityRouter.modifyLiquidity{ value: 10 ether }(key, lp, "");

        assertGt(
            StateLibrary.getLiquidity(IPoolManager(address(manager)), key.toId()),
            0,
            "precondition: real liquidity now rests in the pool"
        );

        _prepareGraduation();
        vm.expectRevert(LiquidityDeployerModule.PoolPriceMismatch.selector);
        module.deployLiquidity{ value: ETH_RESERVE }(_deployParams());
    }

    receive() external payable { }
}
