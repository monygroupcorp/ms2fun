// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Vm } from "forge-std/Vm.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { FullMath } from "v4-core/libraries/FullMath.sol";
import { FixedPoint128 } from "v4-core/libraries/FixedPoint128.sol";
import { ForkTestBase } from "./helpers/ForkTestBase.sol";
import { LiquidityDeployerModule } from "../../src/factories/erc404/LiquidityDeployerModule.sol";
import { ILiquidityDeployerModule } from "../../src/interfaces/ILiquidityDeployerModule.sol";
import { UniTitheHookFactory } from "../../src/factories/erc404/hooks/UniTitheHookFactory.sol";
import { AlignmentHookSwapRouter } from "../../src/peripherals/AlignmentHookSwapRouter.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { MockVault } from "../mocks/MockVault.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";

/**
 * @title GraduationLpFeeFork
 * @notice Where the LP fee charged in a graduated, hooked Uni V4 pool goes. Graduates into the real
 *         mainnet PoolManager with the tithe hook wired, trades the pool both ways through
 *         `AlignmentHookSwapRouter`, and reads the graduation position's owed fees out of the manager.
 * @dev Fork-gated: `ForkTestBase.loadAddresses()` skips when WETH has no code (no `--fork-url`).
 *      Run: forge test --fork-url "$MAINNET_RPC_URL" --match-path test/fork/GraduationLpFeeFork.t.sol -vvv
 */
contract GraduationLpFeeForkTest is ForkTestBase {
    using StateLibrary for IPoolManager;

    /// @dev This contract stands in for the graduating ERC404 instance.
    function markGraduationSkipNFT(address) external { }

    uint24 internal constant POOL_FEE = 3000;
    int24 internal constant TICK_SPACING = 60;
    uint256 internal constant HOOK_FEE_BIPS = 100; // the mainnet launch tithe
    uint24 internal constant LP_FEE_RATE = 3000; // the mainnet launch LP fee

    uint256 internal constant ETH_RESERVE = 10 ether;
    uint256 internal constant TOKEN_RESERVE = 1_000_000e18;

    IPoolManager internal pm;
    LiquidityDeployerModule internal module;
    UniTitheHookFactory internal hookFactory;
    AlignmentHookSwapRouter internal router;
    MockMasterRegistry internal registry;
    MockERC20 internal token;
    MockVault internal vault;

    address internal treasury = makeAddr("treasury");
    address internal trader = makeAddr("trader");

    PoolKey internal key;
    bytes32 internal salt;

    function setUp() public {
        loadAddresses(); // vm.skip(true) when not on a fork
        pm = IPoolManager(UNISWAP_V4_POOL_MANAGER);
        registry = new MockMasterRegistry();
        token = new MockERC20("Grad Token", "GRAD");
        vault = new MockVault();
        registry.setVaultRegistered(address(vault), true);

        module = new LiquidityDeployerModule(address(pm), WETH, POOL_FEE, TICK_SPACING, address(registry));
        hookFactory = new UniTitheHookFactory(pm, WETH, address(this), address(registry));
        module.setAlignmentHookFactory(address(hookFactory));
        module.setHookFeeBips(HOOK_FEE_BIPS);
        module.setLpFeeRate(LP_FEE_RATE);
        router = new AlignmentHookSwapRouter(address(pm));

        _graduate();
    }

    function _graduate() internal {
        token.mint(address(module), TOKEN_RESERVE);
        vm.deal(address(this), ETH_RESERVE);
        vm.recordLogs();
        module.deployLiquidity{ value: ETH_RESERVE }(
            ILiquidityDeployerModule.DeployParams({
                ethReserve: ETH_RESERVE,
                tokenReserve: TOKEN_RESERVE,
                protocolTreasury: treasury,
                vault: address(vault),
                token: address(token),
                instance: address(this),
                creator: address(0),
                carveEth: 0,
                excessEth: 0
            })
        );

        address hook = module.graduationHook(address(this));
        assertTrue(hook != address(0), "graduation took the hooked path");
        key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(hook)
        });

        // The graduation position's salt is not stored by the module; the manager's ModifyLiquidity
        // event is the only place it is recorded.
        bytes32 sig = keccak256("ModifyLiquidity(bytes32,address,int24,int24,int256,bytes32)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(pm) && logs[i].topics[0] == sig) {
                (,,, salt) = abi.decode(logs[i].data, (int24, int24, int256, bytes32));
            }
        }
        assertTrue(salt != bytes32(0), "graduation position salt found");
    }

    function _trade() internal {
        vm.deal(trader, 2 ether);
        vm.startPrank(trader);
        router.swap{ value: 1 ether }(key, true, false, 1 ether, 0, trader, block.timestamp);
        uint256 bought = token.balanceOf(trader);
        token.approve(address(router), bought);
        router.swap(key, false, false, bought, 0, trader, block.timestamp);
        vm.stopPrank();
    }

    /// @dev Fees owed to the graduation position, as `Pool.modifyLiquidity` would credit them on a poke.
    function _owedFees() internal view returns (uint128 liquidity, uint256 owed0, uint256 owed1) {
        int24 lower = TickMath.minUsableTick(TICK_SPACING);
        int24 upper = TickMath.maxUsableTick(TICK_SPACING);
        PoolId id = key.toId();
        uint256 last0;
        uint256 last1;
        (liquidity, last0, last1) = pm.getPositionInfo(id, address(module), lower, upper, salt);
        (uint256 inside0, uint256 inside1) = pm.getFeeGrowthInside(id, lower, upper);
        unchecked {
            owed0 = FullMath.mulDiv(inside0 - last0, liquidity, FixedPoint128.Q128);
            owed1 = FullMath.mulDiv(inside1 - last1, liquidity, FixedPoint128.Q128);
        }
    }

    /// @notice Today: every LP fee the pool charges is credited to the graduation position, which is
    ///         owned by the deployer module. Nothing the trade touches receives it: the module's own
    ///         balances, the vault and the treasury are unmoved by the LP fee (the vault takes only the
    ///         hook's tithe).
    function test_lpFeeAccruesToTheModulePosition() public {
        uint256 moduleEth = address(module).balance;
        uint256 moduleCoin = token.balanceOf(address(module));
        uint256 treasuryEth = treasury.balance;

        (uint128 liqBefore, uint256 owed0Before, uint256 owed1Before) = _owedFees();
        assertGt(liqBefore, 0, "graduation position exists, owned by the module");
        assertEq(owed0Before, 0, "no ETH fee owed before trading");
        assertEq(owed1Before, 0, "no coin fee owed before trading");

        _trade();

        (uint128 liqAfter, uint256 owed0, uint256 owed1) = _owedFees();
        assertEq(liqAfter, liqBefore, "liquidity untouched");
        // A 1 ETH buy at 0.3% LP fee owes the position ~0.003 ETH, the sell back ~0.3% of the coin sold.
        assertApproxEqRel(owed0, 0.003 ether, 0.02e18, "ETH-side LP fee owed to the module position");
        assertGt(owed1, 0, "coin-side LP fee owed to the module position");

        assertEq(address(module).balance, moduleEth, "module ETH balance did not receive the fee");
        assertEq(token.balanceOf(address(module)), moduleCoin, "module coin balance did not receive the fee");
        assertEq(treasury.balance, treasuryEth, "treasury did not receive the fee");

        emit log_named_uint("ETH LP fee owed to module position (wei)", owed0);
        emit log_named_uint("coin LP fee owed to module position (wei)", owed1);
    }
}
