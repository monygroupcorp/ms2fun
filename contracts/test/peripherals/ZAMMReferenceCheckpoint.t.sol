// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { UniswapVaultPriceValidator } from "../../src/peripherals/UniswapVaultPriceValidator.sol";
import {
    ZAMMReferenceCheckpoint,
    ZAMMReferenceCheckpointFactory,
    ZAMMPoolKey
} from "../../src/peripherals/ZAMMReferenceCheckpoint.sol";

/// @notice A ZAMM pool store that accrues its cumulative prices exactly as `ZAMM._update` does: on the
///         first reserve change of a block, with the reserves that stood before it.
contract MockZAMMPools {
    struct P {
        uint112 r0;
        uint112 r1;
        uint32 last;
        uint256 c0;
        uint256 c1;
    }

    mapping(uint256 => P) internal _p;

    function setReserves(uint256 id, uint112 r0, uint112 r1) external {
        P storage p = _p[id];
        unchecked {
            uint32 nowTs = uint32(block.timestamp);
            uint32 elapsed = nowTs - p.last;
            if (elapsed > 0 && p.r0 != 0 && p.r1 != 0) {
                p.c0 += ((uint256(p.r1) << 112) / p.r0) * elapsed;
                p.c1 += ((uint256(p.r0) << 112) / p.r1) * elapsed;
            }
            p.last = nowTs;
        }
        p.r0 = r0;
        p.r1 = r1;
    }

    function pools(uint256 id) external view returns (uint112, uint112, uint32, uint256, uint256, uint256, uint256) {
        P storage p = _p[id];
        return (p.r0, p.r1, p.last, p.c0, p.c1, 0, 1);
    }
}

/// @notice A contract shaped like a checkpoint that the factory never deployed.
contract LookAlikeCheckpoint {
    address public token;
    uint32 public constant MAX_WINDOW = 6900;

    constructor(address t) {
        token = t;
    }

    function currentCumulative() external view returns (uint256, uint32) {
        return (0, uint32(block.timestamp));
    }

    function observationAtLeast(uint32) external pure returns (uint256, uint32) {
        return (0, 0);
    }
}

contract ZAMMReferenceCheckpointTest is Test {
    MockZAMMPools internal zamm;
    MockZAMMPools internal otherZamm;
    ZAMMReferenceCheckpointFactory internal factory;
    UniswapVaultPriceValidator internal validator;
    AlignmentRegistryV1 internal registry;

    address internal weth = makeAddr("WETH");
    address internal coins = makeAddr("COINS");
    address internal token = makeAddr("TOKEN");
    address internal dao = makeAddr("dao");

    uint8 internal constant KIND_ZAMM = 1;
    // 2 ETH : 4000 tokens, so 1 token = 0.0005 ETH.
    uint112 internal constant R_ETH = 2 ether;
    uint112 internal constant R_TOKEN = 4000 ether;
    uint256 internal constant PRICE = 0.0005 ether;

    /// @dev The test's clock. Under via-IR a test reads `block.timestamp` once, so time is tracked here
    ///      rather than re-read after each warp.
    uint256 internal _now = 1_700_000_000;

    function _skip(uint256 dt) internal {
        _now += dt;
        vm.warp(_now);
    }

    function setUp() public {
        vm.warp(_now);
        zamm = new MockZAMMPools();
        otherZamm = new MockZAMMPools();
        factory = new ZAMMReferenceCheckpointFactory(weth, coins, address(0), address(zamm));
        validator = new UniswapVaultPriceValidator(weth, address(0), address(0), 500, 1800);
        AlignmentRegistryV1 impl = new AlignmentRegistryV1(weth, address(0), address(factory), address(0));
        registry = AlignmentRegistryV1(LibClone.deployERC1967(address(impl)));
        registry.initialize(dao);
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    function _ethErc20Key() internal view returns (ZAMMPoolKey memory) {
        return ZAMMPoolKey({ id0: 0, id1: 0, token0: address(0), token1: token, feeOrHook: 30 });
    }

    function _coinsKey() internal view returns (ZAMMPoolKey memory) {
        return ZAMMPoolKey({ id0: 0, id1: uint256(uint160(token)), token0: address(0), token1: coins, feeOrHook: 100 });
    }

    function _id(ZAMMPoolKey memory key) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(key)));
    }

    function _seeded(ZAMMPoolKey memory key) internal returns (ZAMMReferenceCheckpoint) {
        zamm.setReserves(_id(key), R_ETH, R_TOKEN);
        _skip(12);
        return ZAMMReferenceCheckpoint(factory.create(address(zamm), key));
    }

    function _registerTarget() internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: token, symbol: "TKN", info: "", metadataURI: "" });
        vm.prank(dao);
        return registry.registerAlignmentTarget("Target", "", "", assets);
    }

    function _ref(address pool, uint32 window) internal pure returns (IAlignmentRegistry.ReferencePool memory) {
        return IAlignmentRegistry.ReferencePool({ pool: pool, kind: KIND_ZAMM, twapWindow: window });
    }

    // ── factory: origin and pair ─────────────────────────────────────────────

    function test_Factory_ResolvesErc20AndCoinsKeyedPools() public {
        ZAMMReferenceCheckpoint a = _seeded(_ethErc20Key());
        ZAMMReferenceCheckpoint b = _seeded(_coinsKey());
        assertEq(a.token(), token);
        assertEq(b.token(), token);
        assertTrue(a.ethIsToken0());
        assertTrue(factory.isCheckpoint(address(a)));
        assertTrue(factory.isCheckpoint(address(b)));
        assertEq(factory.checkpointOf(address(zamm), _id(_coinsKey())), address(b));
        // Idempotent: a second create returns the same checkpoint.
        assertEq(factory.create(address(zamm), _coinsKey()), address(b));
    }

    function test_Factory_WethAsToken1() public {
        address low = address(0x1000);
        ZAMMPoolKey memory key = ZAMMPoolKey({ id0: 0, id1: 0, token0: low, token1: weth, feeOrHook: 30 });
        zamm.setReserves(_id(key), R_TOKEN, R_ETH);
        ZAMMReferenceCheckpoint cp = ZAMMReferenceCheckpoint(factory.create(address(zamm), key));
        assertEq(cp.token(), low);
        assertFalse(cp.ethIsToken0());
    }

    function test_Factory_RejectsUnknownZAMM() public {
        vm.expectRevert(ZAMMReferenceCheckpointFactory.UnknownZAMM.selector);
        factory.create(address(otherZamm), _ethErc20Key());
        vm.expectRevert(ZAMMReferenceCheckpointFactory.UnknownZAMM.selector);
        factory.create(address(0), _ethErc20Key());
    }

    function test_Factory_RejectsNonEthPair() public {
        ZAMMPoolKey memory key = ZAMMPoolKey({ id0: 0, id1: 0, token0: makeAddr("A"), token1: token, feeOrHook: 30 });
        zamm.setReserves(_id(key), 1 ether, 1 ether);
        vm.expectRevert(ZAMMReferenceCheckpointFactory.NotAnEthPair.selector);
        factory.create(address(zamm), key);
    }

    /// A coin keyed in some other ERC-6909 ledger is not the token, whatever id it carries.
    function test_Factory_RejectsCoinFromAnotherLedger() public {
        ZAMMPoolKey memory key = _coinsKey();
        key.token1 = makeAddr("FAKE_COINS");
        zamm.setReserves(_id(key), R_ETH, R_TOKEN);
        vm.expectRevert(ZAMMReferenceCheckpointFactory.NotAnEthPair.selector);
        factory.create(address(zamm), key);
    }

    function test_Factory_RejectsEmptyPool() public {
        vm.expectRevert(ZAMMReferenceCheckpointFactory.PoolEmpty.selector);
        factory.create(address(zamm), _ethErc20Key());
    }

    // ── checkpoint: history ──────────────────────────────────────────────────

    function test_Checkpoint_RecordsAtMostOncePerPeriod() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        assertEq(cp.count(), 1);
        assertFalse(cp.checkpoint());
        _skip(cp.PERIOD() - 1);
        assertFalse(cp.checkpoint());
        _skip(1);
        assertTrue(cp.checkpoint());
        assertEq(cp.count(), 2);
    }

    function test_Checkpoint_NoObservationOldEnoughReverts() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        _skip(1799);
        vm.expectRevert(abi.encodeWithSelector(ZAMMReferenceCheckpoint.NoObservationOldEnough.selector, uint32(1800)));
        cp.observationAtLeast(1800);
        _skip(1);
        (, uint32 ts) = cp.observationAtLeast(1800);
        assertEq(_now - ts, 1800);
    }

    function test_Checkpoint_PicksNewestOldEnough() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        uint256 start = _now;
        for (uint256 i = 1; i <= 10; i++) {
            _skip(300);
            cp.checkpoint();
        }
        // Observations at start + 0, 300, ..., 3000; now = start + 3000.
        (, uint32 ts) = cp.observationAtLeast(1000);
        assertEq(ts, start + 1800);
        (, ts) = cp.observationAtLeast(300);
        assertEq(ts, start + 2700);
        (, ts) = cp.observationAtLeast(3000);
        assertEq(ts, start);
    }

    /// Calling `checkpoint` as often as possible cannot push out history faster than one slot per
    /// `PERIOD`, so the longest window stays servable however hard the ring is spammed.
    function test_Checkpoint_SpamKeepsMaxWindowServable() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        uint32 maxWindow = cp.MAX_WINDOW();
        for (uint256 i = 0; i < 400; i++) {
            _skip(37);
            cp.checkpoint();
        }
        assertEq(cp.count(), cp.CAPACITY());
        (, uint32 ts) = cp.observationAtLeast(maxWindow);
        assertGe(_now - ts, maxWindow);
        vm.expectRevert(
            abi.encodeWithSelector(ZAMMReferenceCheckpoint.WindowTooLong.selector, maxWindow + 1, maxWindow)
        );
        cp.observationAtLeast(maxWindow + 1);
    }

    // ── registry: kind 1 ────────────────────────────────────────────────────

    function test_Registry_PinsFactoryCheckpoint() public {
        uint256 targetId = _registerTarget();
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        vm.prank(dao);
        vm.expectEmit(true, true, false, true);
        emit IAlignmentRegistry.ReferencePoolSet(targetId, token, address(cp), KIND_ZAMM);
        registry.setReferencePool(targetId, token, _ref(address(cp), 0));
        IAlignmentRegistry.ReferencePool memory got = registry.getReferencePool(targetId, token);
        assertEq(got.pool, address(cp));
        assertEq(uint256(got.kind), KIND_ZAMM);
        assertEq(uint256(got.twapWindow), 1800);
    }

    function test_Registry_RejectsLookAlike() public {
        uint256 targetId = _registerTarget();
        LookAlikeCheckpoint fake = new LookAlikeCheckpoint(token);
        vm.prank(dao);
        vm.expectRevert(AlignmentRegistryV1.ReferencePoolNotCanonical.selector);
        registry.setReferencePool(targetId, token, _ref(address(fake), 1800));
    }

    function test_Registry_RejectsCheckpointForAnotherToken() public {
        uint256 targetId = _registerTarget();
        ZAMMPoolKey memory key =
            ZAMMPoolKey({ id0: 0, id1: 0, token0: address(0), token1: makeAddr("OTHER"), feeOrHook: 30 });
        zamm.setReserves(_id(key), R_ETH, R_TOKEN);
        address cp = factory.create(address(zamm), key);
        vm.prank(dao);
        vm.expectRevert(AlignmentRegistryV1.ReferencePoolTokenMismatch.selector);
        registry.setReferencePool(targetId, token, _ref(cp, 1800));
    }

    function test_Registry_WindowBounds() public {
        uint256 targetId = _registerTarget();
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        uint32 maxWindow = cp.MAX_WINDOW();
        vm.startPrank(dao);
        vm.expectRevert(
            abi.encodeWithSelector(AlignmentRegistryV1.ReferenceTwapWindowTooLong.selector, maxWindow + 1, maxWindow)
        );
        registry.setReferencePool(targetId, token, _ref(address(cp), maxWindow + 1));
        vm.expectRevert(abi.encodeWithSelector(AlignmentRegistryV1.ReferenceTwapWindowTooShort.selector, 299, 300));
        registry.setReferencePool(targetId, token, _ref(address(cp), 299));
        registry.setReferencePool(targetId, token, _ref(address(cp), maxWindow));
        vm.stopPrank();
    }

    function test_Registry_KindTwoStillRefused() public {
        uint256 targetId = _registerTarget();
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        vm.prank(dao);
        vm.expectRevert(AlignmentRegistryV1.InvalidReferenceKind.selector);
        registry.setReferencePool(
            targetId, token, IAlignmentRegistry.ReferencePool({ pool: address(cp), kind: 2, twapWindow: 1800 })
        );
    }

    function test_Registry_ExposesCheckpointFactory() public view {
        assertEq(registry.zammCheckpointFactory(), address(factory));
    }

    // ── validator: kind 1 ───────────────────────────────────────────────────

    function test_Validator_QuotesTheTwap() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        _skip(1800);
        uint256 quote = validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, token, 1000 ether);
        assertApproxEqRel(quote, 1000 * PRICE, 1e9);
    }

    /// The average is time-weighted: a price that stood for a quarter of the window moves the quote by a
    /// quarter of its change.
    function test_Validator_TimeWeightsAPriceChange() public {
        ZAMMPoolKey memory key = _coinsKey();
        ZAMMReferenceCheckpoint cp = _seeded(key);
        _skip(1350);
        zamm.setReserves(_id(key), R_ETH * 2, R_TOKEN); // price doubles for the last 450s
        _skip(450);
        uint256 quote = validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, token, 1 ether);
        assertApproxEqRel(quote, PRICE * 5 / 4, 1e9);
    }

    /// The property the reference exists for: a reserve change in the reading block carries no weight.
    function test_Validator_SameBlockSwapDoesNotMoveTheQuote() public {
        ZAMMPoolKey memory key = _coinsKey();
        ZAMMReferenceCheckpoint cp = _seeded(key);
        _skip(1800);
        uint256 before = validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, token, 1 ether);
        zamm.setReserves(_id(key), R_ETH * 100, R_TOKEN / 100);
        assertEq(validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, token, 1 ether), before);
        // A poke in the same block records the same value and changes nothing either.
        cp.checkpoint();
        assertEq(validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, token, 1 ether), before);
    }

    function test_Validator_UnavailableBeforeTheWindow() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        _skip(1000);
        vm.expectRevert(UniswapVaultPriceValidator.ReferenceTwapUnavailable.selector);
        validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, token, 1 ether);
    }

    function test_Validator_WrongTokenOrNoCodeIsUnavailable() public {
        ZAMMReferenceCheckpoint cp = _seeded(_coinsKey());
        _skip(1800);
        vm.expectRevert(UniswapVaultPriceValidator.ReferenceTwapUnavailable.selector);
        validator.quoteEthForTokensVia(address(cp), KIND_ZAMM, 1800, makeAddr("OTHER"), 1 ether);
        vm.expectRevert(UniswapVaultPriceValidator.ReferenceTwapUnavailable.selector);
        validator.quoteEthForTokensVia(makeAddr("nocode"), KIND_ZAMM, 1800, token, 1 ether);
    }

    function test_Validator_KindTwoUnsupported() public {
        vm.expectRevert(abi.encodeWithSelector(UniswapVaultPriceValidator.UnsupportedPoolKind.selector, uint8(2)));
        validator.quoteEthForTokensVia(address(1), 2, 1800, token, 1 ether);
    }
}
