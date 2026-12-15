// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";

import { LiquidityDeployerModule } from "../../src/factories/erc404/LiquidityDeployerModule.sol";
import { ZAMMLiquidityDeployerModule } from "../../src/factories/erc404zamm/ZAMMLiquidityDeployerModule.sol";
import { ILiquidityDeployerModule } from "../../src/interfaces/ILiquidityDeployerModule.sol";

import { MockZAMM } from "../mocks/MockZAMM.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { MockVault } from "../mocks/MockVault.sol";
import { MockWETH } from "../mocks/MockWETH.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { MockAlignmentRegistry } from "../mocks/MockAlignmentRegistry.sol";
import { LibClone } from "solady/utils/LibClone.sol";

/**
 * @title GraduationFrontRunGuard
 * @notice Finding 2 regressions: the graduation LP pool is at a publicly computable address, so an
 *         attacker can pre-initialize/pre-seed it. Every LP module must (a) tolerate a benign
 *         pre-init at the correct price (idempotent — graduation still succeeds, no permanent DoS)
 *         and (b) REVERT rather than add liquidity into an attacker-skewed pool. Each test
 *         demonstrates the DoS/skew is blocked by the fix; without the idempotent-init the correct-
 *         price case would revert (permanent DoS), and without the price guard the skewed case would
 *         silently seed LP at the attacker's price.
 */

// ── V4: exposed-helper harness over a minimal slot0 pool manager ──────────────
// The full V4 add-liquidity path is fork-tested (LiquidityDeployerModuleGraduationFork); here we
// drive the front-run-safe init helper directly against a mock that mimics getSlot0/initialize so
// the guard is exercised in the default (non-fork) suite.
contract V4InitGuardHarness is LiquidityDeployerModule {
    constructor(address pm) LiquidityDeployerModule(pm, address(0x3), 3000, 60, address(0)) { }

    function initOrValidate(PoolKey memory key, uint160 intendedSqrtPriceX96)
        external
        returns (bool needsPriceReset, bool zeroForOne)
    {
        return _initOrValidatePool(key, intendedSqrtPriceX96);
    }

    function requireTol(uint160 existing, uint160 intended) external pure {
        if (!_isSqrtPriceWithinTolerance(existing, intended)) revert PoolPriceMismatch();
    }
}

/// @dev Minimal V4 PoolManager: getSlot0 and getLiquidity read real per-pool slots (keyed exactly as
///      `StateLibrary` computes them), so the two are independently seedable; initialize mimics V4's
///      revert-on-already-initialized. seed()/setLiquidity() stand in for a front-runner / a real LP.
contract MockV4Slot0Manager {
    using PoolIdLibrary for PoolKey;

    bytes32 private constant POOLS_SLOT = bytes32(uint256(6));
    uint256 private constant LIQUIDITY_OFFSET = 3;

    mapping(bytes32 => bytes32) private _store;
    bool public initializeCalled;

    function extsload(bytes32 slot) external view returns (bytes32) {
        return _store[slot];
    }

    function _stateSlot(PoolKey calldata key) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(PoolId.unwrap(key.toId()), POOLS_SLOT));
    }

    function initialize(PoolKey calldata key, uint160 sqrtPriceX96) external returns (int24) {
        bytes32 slot = _stateSlot(key);
        require(uint160(uint256(_store[slot])) == 0, "AlreadyInitialized");
        _store[slot] = bytes32(uint256(sqrtPriceX96));
        initializeCalled = true;
        return 0;
    }

    function seed(PoolKey calldata key, uint160 sqrtPriceX96) external {
        _store[_stateSlot(key)] = bytes32(uint256(sqrtPriceX96));
    }

    function setLiquidity(PoolKey calldata key, uint128 liquidity) external {
        _store[bytes32(uint256(_stateSlot(key)) + LIQUIDITY_OFFSET)] = bytes32(uint256(liquidity));
    }
}

contract V4FrontRunGuardTest is Test {
    V4InitGuardHarness harness;
    MockV4Slot0Manager pm;

    uint160 constant INTENDED = 79_228_162_514_264_337_593_543_950_336; // sqrtPriceX96 for a 1:1 pool

    function setUp() public {
        pm = new MockV4Slot0Manager();
        harness = new V4InitGuardHarness(address(pm));
    }

    function _key() internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(0xC0FFEE)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });
    }

    /// @notice Fresh pool (slot0 == 0) is initialized at the intended price.
    function test_v4_freshPool_initializes() public {
        harness.initOrValidate(_key(), INTENDED);
        assertTrue(pm.initializeCalled(), "fresh pool must be initialized");
    }

    /// @notice Pre-initialized at the correct price: idempotent — no re-init, no revert (no DoS).
    function test_v4_preInitCorrectPrice_idempotent() public {
        pm.seed(_key(), INTENDED);
        harness.initOrValidate(_key(), INTENDED); // must not revert
        assertFalse(pm.initializeCalled(), "already-initialized pool must not be re-initialized");
    }

    /// @notice Pre-initialized at a skewed price (~2x) with no liquidity resting in it: not a revert —
    ///         the caller is told to swap the empty pool back onto the intended price, price-down since
    ///         the skew sits above it (audit M-1's griefing leftover, not the guard itself).
    function test_v4_preInitSkewedPrice_emptyPool_needsReset() public {
        pm.seed(_key(), uint160(uint256(INTENDED) * 2)); // ~4x price — far outside tolerance
        (bool needsPriceReset, bool zeroForOne) = harness.initOrValidate(_key(), INTENDED);
        assertTrue(needsPriceReset, "an empty, skewed pool is recoverable, not a dead end");
        assertTrue(zeroForOne, "existing price is above intended, so the reset swap moves price down");
        assertFalse(pm.initializeCalled(), "an already-initialized pool is never re-initialized");
    }

    /// @notice Pre-initialized at a skewed price AND already holding liquidity: still reverts — the
    ///         M-1 guard is unchanged, since restoring the price would take value from its owner.
    function test_v4_preInitSkewedPrice_withLiquidity_reverts() public {
        pm.seed(_key(), uint160(uint256(INTENDED) * 2));
        pm.setLiquidity(_key(), 1);
        vm.expectRevert(LiquidityDeployerModule.PoolPriceMismatch.selector);
        harness.initOrValidate(_key(), INTENDED);
    }

    /// @dev `sqrtPriceX96` at `bps` basis points of deviation ON PRICE — the axis the band measures.
    ///      Price is the square of the root, so the root moves by `sqrt(1 + bps/10000)`.
    function _atPriceDeviationBps(int256 bps) internal pure returns (uint160) {
        uint256 ratioWad = uint256(int256(1e18) + bps * 1e18 / 10_000);
        return uint160(uint256(INTENDED) * FixedPointMathLib.sqrt(ratioWad * 1e18) / 1e18);
    }

    /// @notice Tolerance boundary, ON PRICE: just inside 1% passes, just outside reverts.
    function test_v4_toleranceBoundary() public view {
        harness.requireTol(_atPriceDeviationBps(99), INTENDED); // must not revert
        harness.requireTol(_atPriceDeviationBps(-99), INTENDED); // must not revert
    }

    function test_v4_toleranceJustOver_reverts() public {
        vm.expectRevert(LiquidityDeployerModule.PoolPriceMismatch.selector);
        harness.requireTol(_atPriceDeviationBps(101), INTENDED);
    }

    function test_v4_toleranceJustUnder_reverts() public {
        vm.expectRevert(LiquidityDeployerModule.PoolPriceMismatch.selector);
        harness.requireTol(_atPriceDeviationBps(-101), INTENDED);
    }

    /// @notice THE REGRESSION. The band used to be measured on `sqrtPriceX96`, so +1% on the ROOT —
    ///         which is +2.01% on price — sat exactly on the accepted edge. It is now refused, which is
    ///         what makes `MAX_INIT_PRICE_DEVIATION_BPS = 100` mean what its name says (audit M-1).
    function test_v4_onePercentOnTheRootIsNowRefused() public {
        vm.expectRevert(LiquidityDeployerModule.PoolPriceMismatch.selector);
        harness.requireTol(uint160(uint256(INTENDED) * 101 / 100), INTENDED);
    }
}

// ── ZAMM ──────────────────────────────────────────────────────────────────────
contract ZAMMFrontRunGuardTest is Test {
    /// @dev This contract stands in for the graduating ERC404 instance, so it must answer the
    ///      deployer module's `IGraduationSkipNFTTarget` handshake. The real instance flags the
    ///      counterparty NFT-skipping; nothing here holds ids, so recording is enough.
    function markGraduationSkipNFT(address) external { }

    ZAMMLiquidityDeployerModule module;
    MockZAMM zamm;
    MockERC20 token;
    MockVault vault;
    MockMasterRegistry registry;

    address treasury = address(0xBEEF);
    address instance;

    uint256 constant FEE_OR_HOOK = 30;
    uint256 constant ETH_RESERVE = 10 ether;
    uint256 constant TOKEN_RESERVE = 1000 ether;

    function setUp() public {
        zamm = new MockZAMM();
        token = new MockERC20("Test", "TST");
        vault = new MockVault();
        registry = new MockMasterRegistry();
        module = new ZAMMLiquidityDeployerModule(address(zamm), FEE_OR_HOOK, address(registry));
        instance = address(this);
    }

    /// @dev Recompute the module's poolId for the ETH/token pair (ETH is token0, address(0) < token).
    function _poolId() internal view returns (uint256) {
        MockZAMM.PoolKey memory key =
            MockZAMM.PoolKey({ id0: 0, id1: 0, token0: address(0), token1: address(token), feeOrHook: FEE_OR_HOOK });
        return uint256(keccak256(abi.encode(key)));
    }

    function _params() internal view returns (ILiquidityDeployerModule.DeployParams memory p) {
        p = ILiquidityDeployerModule.DeployParams({
            ethReserve: ETH_RESERVE,
            tokenReserve: TOKEN_RESERVE,
            protocolTreasury: treasury,
            vault: address(vault),
            token: address(token),
            instance: instance,
            creator: address(0),
            carveEth: 0,
            excessEth: 0
        });
    }

    // Intended ratio a1/a0 = tokenReserve / ethForPool, ethForPool = 80% of raise = 8 ether.
    uint112 constant ETH_FOR_POOL = 8 ether;

    /// @notice Attacker pre-seeds the pool at a skewed reserve ratio → graduation REVERTS.
    function test_zamm_frontRun_skewedRatio_reverts() public {
        // reserve ratio = 2000/8 = 250 vs intended 1000/8 = 125 → ~2x skew, far outside tolerance.
        zamm.setPool(_poolId(), ETH_FOR_POOL, 2000 ether, 1000 ether);

        token.mint(address(module), TOKEN_RESERVE);
        vm.deal(address(this), ETH_RESERVE);
        vm.expectRevert(ZAMMLiquidityDeployerModule.PoolPriceMismatch.selector);
        module.deployLiquidity{ value: ETH_RESERVE }(_params());
    }

    /// @notice Attacker pre-seeds at the CORRECT ratio → graduation still SUCCEEDS (idempotent).
    function test_zamm_frontRun_correctRatio_success() public {
        zamm.setPool(_poolId(), ETH_FOR_POOL, uint112(TOKEN_RESERVE), 1000 ether);

        token.mint(address(module), TOKEN_RESERVE);
        vm.deal(address(this), ETH_RESERVE);
        module.deployLiquidity{ value: ETH_RESERVE }(_params());

        assertEq(treasury.balance, ETH_RESERVE / 100, "graduation completes: protocol paid 1%");
    }

    /// @notice Fresh pool (no reserves) is created at our ratio by addLiquidity — success.
    function test_zamm_freshPool_success() public {
        token.mint(address(module), TOKEN_RESERVE);
        vm.deal(address(this), ETH_RESERVE);
        module.deployLiquidity{ value: ETH_RESERVE }(_params());
        assertEq(address(vault).balance, (ETH_RESERVE * 19) / 100, "vault paid 19% on fresh-pool graduation");
    }
}
