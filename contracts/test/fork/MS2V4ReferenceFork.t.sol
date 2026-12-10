// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test, console } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { UniswapVaultPriceValidator } from "../../src/peripherals/UniswapVaultPriceValidator.sol";
import { V4PriceCheckpoint } from "../../src/peripherals/V4PriceCheckpoint.sol";
import { ReferenceQuote } from "../../src/shared/libraries/ReferenceQuote.sol";
import { MainnetAddresses } from "../../script/MainnetAddresses.sol";
import { PinLaunchReferences } from "../../script/PinLaunchReferences.s.sol";

interface IUniswapV3PoolFee {
    function fee() external view returns (uint24);
}

contract FloorReader {
    function ethFor(IAlignmentRegistry registry, IVaultPriceValidator validator, uint256 targetId, address token)
        external
        view
        returns (uint256)
    {
        return ReferenceQuote.ethFor(registry, validator, targetId, token, 1e18);
    }
}

/**
 * @title MS2V4ReferenceForkTest
 * @notice MS2 priced from its canonical market, the hookless CULT/MS2 1% / 200 V4 pool, through the checkpoint
 *         and CULT's V3 reference, and what it costs to move that price 5% against the pool's real depth.
 * @dev Fork-gated: `MAINNET_RPC_URL` unset -> skipped. Run:
 *      MAINNET_RPC_URL=<url> forge test --mp test/fork/MS2V4ReferenceFork.t.sol -vv
 *
 *      The attack is the one the checkpoint cannot prevent: in one transaction, swap the pool's price away,
 *      `record`, and swap back. The attacker keeps the tokens and loses the pool's fee on both legs. What it
 *      buys depends on how long the bad record stands; here a sweeper marks every five minutes before it
 *      converts, so a bad record stands five minutes and is a sixth of the 30-minute average. Moving the
 *      average 5% then takes moving the pool about 6 x 5% in log-price for one record, or 5% on every record
 *      in the window. A sweeper that marks for itself controls every record, so the second is its cost.
 */
contract MS2V4ReferenceForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    address internal constant MS2 = 0x98Ed411B8cf8536657c660Db8aA55D9D4bAAf820;
    address internal constant CULT_V3_POOL = 0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2;
    bytes32 internal constant MS2_POOL_ID = 0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33;

    /// @dev Just past log(1.05) / log(1.0001) = 487.9: a tick shift a little over a 5% price move, so rounding in
    ///      the mean tick and the pool's post-trip drift cannot leave the floor a hair short of 5%.
    int24 internal constant FIVE_PERCENT_TICKS = 490;
    uint256 internal constant MARK_INTERVAL = 300;
    /// @dev `PinLaunchReferences.MS2_REFERENCE_WINDOW`.
    uint32 internal constant WINDOW = 1800;
    /// @dev Full-weight records in the window: a bad record's share is one of these.
    uint256 internal constant RECORDS = WINDOW / MARK_INTERVAL;

    IPoolManager internal manager = IPoolManager(MainnetAddresses.V4_POOL_MANAGER);
    PoolKey internal key;
    V4PriceCheckpoint internal checkpoint;
    AlignmentRegistryV1 internal registry;
    UniswapVaultPriceValidator internal validator;
    PoolSwapTest internal swapper;
    FloorReader internal reader;
    uint256 internal cultTarget;
    uint256 internal ms2Target;
    address internal owner = makeAddr("timelock");

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);

        key = PoolKey({
            currency0: Currency.wrap(CULT),
            currency1: Currency.wrap(MS2),
            fee: 10_000,
            tickSpacing: 200,
            hooks: IHooks(address(0))
        });
        checkpoint = new V4PriceCheckpoint(manager);
        validator = new UniswapVaultPriceValidator(
            MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, address(manager), 500, 1800
        );
        swapper = new PoolSwapTest(manager);
        reader = new FloorReader();

        AlignmentRegistryV1 impl = new AlignmentRegistryV1(
            MainnetAddresses.WETH, MainnetAddresses.V3_FACTORY, address(0), address(checkpoint)
        );
        registry = AlignmentRegistryV1(LibClone.deployERC1967(address(impl)));
        registry.initialize(owner);
        cultTarget = _target(CULT, "CULT");
        ms2Target = _target(MS2, "MS2");
    }

    function _target(address token, string memory symbol) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: token, symbol: symbol, info: "", metadataURI: "" });
        vm.prank(owner);
        return registry.registerAlignmentTarget(symbol, "", "", assets);
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(PoolId.wrap(MS2_POOL_ID));
    }

    /// @dev The sweeper's marks: a record now and every five minutes for `n` more.
    function _mark(uint256 n) internal {
        checkpoint.record(MS2_POOL_ID);
        for (uint256 i; i < n; i++) {
            vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
            checkpoint.record(MS2_POOL_ID);
        }
    }

    /// @dev Pin both references the way the launch batch does, as the registry's owner.
    function _pin() internal {
        PinLaunchReferences script = new PinLaunchReferences();
        PinLaunchReferences.Call[] memory calls = script.referenceCalls(address(registry), cultTarget, ms2Target);
        for (uint256 i; i < calls.length; i++) {
            vm.prank(owner);
            (bool ok, bytes memory ret) = calls[i].to.call(calls[i].data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    /// @dev Buy MS2 with CULT until the pool's tick is `shift` lower (MS2 dearer in CULT), record, then sell back
    ///      every MS2 bought. Returns the CULT the round trip lost.
    function _sandwichRecord(int24 shift) internal returns (uint256 cultLost) {
        deal(CULT, address(this), 1e36);
        IERC20(CULT).approve(address(swapper), type(uint256).max);
        IERC20(MS2).approve(address(swapper), type(uint256).max);
        uint256 cultBefore = IERC20(CULT).balanceOf(address(this));
        uint256 ms2Before = IERC20(MS2).balanceOf(address(this));

        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
        swapper.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(1e35),
                sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(_tick() - shift)
            }),
            settings,
            ""
        );
        assertTrue(checkpoint.record(MS2_POOL_ID), "the sandwiched record is written");
        uint256 ms2Bought = IERC20(MS2).balanceOf(address(this)) - ms2Before;
        swapper.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: false, amountSpecified: -int256(ms2Bought), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );
        cultLost = cultBefore - IERC20(CULT).balanceOf(address(this));
    }

    function _cultInEth(uint256 cultAmount) internal view returns (uint256) {
        return validator.quoteEthForTokensVia(CULT_V3_POOL, 0, 1800, CULT, cultAmount);
    }

    function test_TheMs2PoolIsTheHooklessCultPool() public view {
        assertEq(PoolId.unwrap(key.toId()), MS2_POOL_ID);
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(PoolId.wrap(MS2_POOL_ID));
        assertGt(sqrtPriceX96, 0, "initialised");
        assertGt(manager.getLiquidity(PoolId.wrap(MS2_POOL_ID)), 0, "in-range liquidity");
        assertEq(IUniswapV3PoolFee(CULT_V3_POOL).fee(), 10_000, "CULT's reference is its 1% V3 pool");
    }

    /// @notice The launch batch pins MS2 to the V4 pool through CULT, and the floor reads a price from it.
    function test_LaunchBatchPinsMs2AndTheFloorReads() public {
        _mark(RECORDS);
        _pin();
        IAlignmentRegistry.ReferencePool memory ref = registry.getReferencePool(ms2Target, MS2);
        assertEq(ref.kind, 2);
        assertEq(ref.pool, address(checkpoint));
        assertEq(registry.getV4ReferenceLeg(ms2Target, MS2).poolId, MS2_POOL_ID);

        uint256 ethPerMs2 = reader.ethFor(registry, validator, ms2Target, MS2);
        uint256 cultPerMs2 = checkpoint.quote(MS2_POOL_ID, WINDOW, false, 1e18);
        assertEq(ethPerMs2, _cultInEth(cultPerMs2), "MS2 in ETH is MS2 in CULT times CULT in ETH");
        assertGt(ethPerMs2, 0);
        // MS2 has 6 decimals, so the floor's 1e18-unit read is a trillion MS2.
        console.log("ETH per 1e12 MS2 (wei)  ", ethPerMs2);
        console.log("CULT per 1e12 MS2 (wei) ", cultPerMs2);
    }

    /// @notice One sandwiched record among honest marks five minutes apart: what moving the floor 5% costs.
    function test_CostOfMovingTheFloorFivePercent_OneRecord() public {
        _mark(RECORDS);
        _pin();
        uint256 before = reader.ethFor(registry, validator, ms2Target, MS2);

        // The bad record is a sixth of the half hour, so it must stand six 5% moves away.
        vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
        int24 tick0 = _tick();
        uint256 cultLost = _sandwichRecord(int24(int256(RECORDS)) * FIVE_PERCENT_TICKS);
        vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
        _mark(0);

        uint256 afterAttack = reader.ethFor(registry, validator, ms2Target, MS2);
        assertGe(afterAttack * 100, before * 105, "the floor moved 5%");

        uint256 costEth = _cultInEth(cultLost);
        console.log("pool tick before                        ", vm.toString(tick0));
        console.log("pool tick after the round trip          ", vm.toString(_tick()));
        console.log("in-range liquidity                      ", manager.getLiquidity(PoolId.wrap(MS2_POOL_ID)));
        console.log("one record, floor moved (bps)           ", (afterAttack - before) * 10_000 / before);
        console.log("one record, cost (CULT wei)             ", cultLost);
        console.log("one record, cost (ETH wei)              ", costEth);
        assertGt(costEth, 0);
    }

    /// @notice A 5% sandwich on every record in the window: the per-record round trip, six times over.
    function test_CostOfMovingTheFloorFivePercent_EveryRecord() public {
        _mark(RECORDS);
        _pin();
        uint256 before = reader.ethFor(registry, validator, ms2Target, MS2);

        uint256 cultLost;
        for (uint256 i; i < RECORDS; i++) {
            vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);
            cultLost += _sandwichRecord(FIVE_PERCENT_TICKS);
        }
        vm.warp(vm.getBlockTimestamp() + MARK_INTERVAL);

        uint256 afterAttack = reader.ethFor(registry, validator, ms2Target, MS2);
        assertGe(afterAttack * 100, before * 105, "the floor moved 5%");

        uint256 costEth = _cultInEth(cultLost);
        console.log("every record, floor moved (bps)         ", (afterAttack - before) * 10_000 / before);
        console.log("every record, cost (CULT wei)           ", cultLost);
        console.log("every record, cost (ETH wei)            ", costEth);
        assertGt(costEth, 0);
    }
}
