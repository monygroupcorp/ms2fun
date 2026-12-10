// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { AlignmentRegistryV1 } from "../../src/master/AlignmentRegistryV1.sol";
import { IAlignmentRegistry } from "../../src/master/interfaces/IAlignmentRegistry.sol";
import { IVaultPriceValidator } from "../../src/interfaces/IVaultPriceValidator.sol";
import { V4PriceCheckpoint } from "../../src/peripherals/V4PriceCheckpoint.sol";
import { ReferenceQuote } from "../../src/shared/libraries/ReferenceQuote.sol";
import { MockSlot0Manager } from "../mocks/MockSlot0Manager.sol";
import { MockUniV3RefPool, MockUniV3RefFactory } from "./AlignmentRegistryReferencePool.t.sol";

/// @notice Prices one token at 3 wei per unit through one pool, and refuses to be asked about anything else.
contract RecordingValidator {
    address public immutable pool;
    address public immutable token;

    constructor(address _pool, address _token) {
        pool = _pool;
        token = _token;
    }

    function quoteEthForTokensVia(address p, uint8 kind, uint32, address t, uint256 amount)
        external
        view
        returns (uint256)
    {
        require(p == pool && t == token && kind == 0, "asked the wrong reference");
        return amount * 3;
    }
}

/// @notice Exposes the vaults' floor read.
contract ReferenceQuoteHarness {
    function ethFor(IAlignmentRegistry registry, address validator, uint256 targetId, address token, uint256 amount)
        external
        view
        returns (uint256)
    {
        return ReferenceQuote.ethFor(registry, IVaultPriceValidator(validator), targetId, token, amount);
    }
}

contract AlignmentRegistryV4ReferenceTest is Test {
    AlignmentRegistryV1 internal registry;
    MockUniV3RefFactory internal uniFactory;
    MockSlot0Manager internal manager;
    V4PriceCheckpoint internal checkpoint;

    address internal daoOwner = makeAddr("dao");
    address internal weth = makeAddr("WETH");
    // Mainnet's, so the pool id the registry derives can be checked against the real pool's.
    address internal constant CULT = 0x0000000000c5dc95539589fbD24BE07c6C14eCa4;
    address internal constant MS2 = 0x98Ed411B8cf8536657c660Db8aA55D9D4bAAf820;
    bytes32 internal constant MS2_CULT_POOL_ID = 0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33;

    uint8 internal constant V4_REFERENCE = 2;

    uint256 internal cultTarget;
    uint256 internal ms2Target;
    MockUniV3RefPool internal cultPool;

    function setUp() public {
        vm.warp(1_700_000_000);
        uniFactory = new MockUniV3RefFactory();
        manager = new MockSlot0Manager();
        checkpoint = new V4PriceCheckpoint(IPoolManager(address(manager)));
        registry = _registry(address(checkpoint));

        cultTarget = _target(registry, CULT, "CULT");
        ms2Target = _target(registry, MS2, "MS2");
        cultPool = new MockUniV3RefPool(CULT, weth);
        uniFactory.register(CULT, weth, cultPool.fee(), address(cultPool));
    }

    function _registry(address cp) internal returns (AlignmentRegistryV1 r) {
        AlignmentRegistryV1 impl = new AlignmentRegistryV1(weth, address(uniFactory), address(0), cp);
        r = AlignmentRegistryV1(LibClone.deployERC1967(address(impl)));
        r.initialize(daoOwner);
    }

    function _target(AlignmentRegistryV1 r, address token, string memory symbol) internal returns (uint256) {
        IAlignmentRegistry.AlignmentAsset[] memory assets = new IAlignmentRegistry.AlignmentAsset[](1);
        assets[0] = IAlignmentRegistry.AlignmentAsset({ token: token, symbol: symbol, info: "", metadataURI: "" });
        vm.prank(daoOwner);
        return r.registerAlignmentTarget(symbol, "", "", assets);
    }

    function _pinCult(AlignmentRegistryV1 r, uint256 targetId) internal {
        vm.prank(daoOwner);
        r.setReferencePool(
            targetId, CULT, IAlignmentRegistry.ReferencePool({ pool: address(cultPool), kind: 0, twapWindow: 1800 })
        );
    }

    function _ms2Ref(uint32 window) internal view returns (IAlignmentRegistry.V4Reference memory) {
        return IAlignmentRegistry.V4Reference({
            pairToken: CULT, pairTargetId: cultTarget, fee: 10_000, tickSpacing: 200, twapWindow: window
        });
    }

    /// @dev An hour of records every five minutes, at `tick`.
    function _warmCheckpoint(int24 tick) internal {
        manager.setTick(tick);
        checkpoint.record(MS2_CULT_POOL_ID);
        for (uint256 i; i < 13; i++) {
            vm.warp(vm.getBlockTimestamp() + 300);
            checkpoint.record(MS2_CULT_POOL_ID);
        }
    }

    function test_SetV4Reference_PinsTheHooklessPoolThroughThePair() public {
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);

        vm.expectEmit(true, true, false, true);
        emit IAlignmentRegistry.ReferencePoolSet(ms2Target, MS2, address(checkpoint), V4_REFERENCE);
        vm.expectEmit(true, true, false, true);
        emit IAlignmentRegistry.V4ReferenceSet(ms2Target, MS2, MS2_CULT_POOL_ID, cultTarget, CULT);
        vm.prank(daoOwner);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));

        IAlignmentRegistry.ReferencePool memory ref = registry.getReferencePool(ms2Target, MS2);
        assertEq(ref.pool, address(checkpoint));
        assertEq(ref.kind, V4_REFERENCE);
        assertEq(ref.twapWindow, 3600);
        IAlignmentRegistry.V4ReferenceLeg memory leg = registry.getV4ReferenceLeg(ms2Target, MS2);
        assertEq(leg.poolId, MS2_CULT_POOL_ID, "the derived id is the real CULT/MS2 1%/200 hookless pool's");
        assertEq(leg.pairToken, CULT);
        assertEq(leg.pairTargetId, cultTarget);
    }

    function test_SetV4Reference_ZeroWindowStoresTheDefault() public {
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);
        vm.prank(daoOwner);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(0));
        assertEq(registry.getReferencePool(ms2Target, MS2).twapWindow, 1800);
    }

    function test_SetV4Reference_OnlyOwner() public {
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));
    }

    function test_SetV4Reference_RefusesAPairWithNoReferenceOfItsOwn() public {
        _warmCheckpoint(0);
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.ReferencePairUnpinned.selector);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));
    }

    function test_SetV4Reference_RefusesAComposedPair() public {
        // CULT priced through MS2 cannot then carry MS2's price: a read stays two oracles deep.
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);
        vm.prank(daoOwner);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));
        IAlignmentRegistry.V4Reference memory back = IAlignmentRegistry.V4Reference({
            pairToken: MS2, pairTargetId: ms2Target, fee: 10_000, tickSpacing: 200, twapWindow: 3600
        });
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.ReferencePairUnpinned.selector);
        registry.setV4Reference(cultTarget, CULT, back);
    }

    function test_SetV4Reference_RefusesAPairOutsideItsTarget() public {
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);
        IAlignmentRegistry.V4Reference memory ref = _ms2Ref(3600);
        ref.pairTargetId = ms2Target;
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.TokenNotInTarget.selector);
        registry.setV4Reference(ms2Target, MS2, ref);
    }

    function test_SetV4Reference_RefusesTheTokenAsItsOwnPair() public {
        IAlignmentRegistry.V4Reference memory ref = _ms2Ref(3600);
        ref.pairToken = MS2;
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.ReferencePoolTokenMismatch.selector);
        registry.setV4Reference(ms2Target, MS2, ref);
    }

    function test_SetV4Reference_RefusesAPoolTheCheckpointCannotPrice() public {
        _pinCult(registry, cultTarget);
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.ReferencePoolUnusable.selector);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600)); // never recorded

        _warmCheckpoint(0);
        IAlignmentRegistry.V4Reference memory otherTier = _ms2Ref(3600);
        otherTier.fee = 3000;
        otherTier.tickSpacing = 60;
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.ReferencePoolUnusable.selector);
        registry.setV4Reference(ms2Target, MS2, otherTier); // a different pool, never recorded
    }

    function test_SetV4Reference_UnavailableWithoutACheckpoint() public {
        AlignmentRegistryV1 bare = _registry(address(0));
        uint256 c = _target(bare, CULT, "CULT");
        uint256 m = _target(bare, MS2, "MS2");
        _pinCult(bare, c);
        IAlignmentRegistry.V4Reference memory ref = _ms2Ref(3600);
        ref.pairTargetId = c;
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.ReferenceKindUnavailable.selector);
        bare.setV4Reference(m, MS2, ref);
    }

    function test_SetReferencePool_RefusesKindTwo() public {
        vm.prank(daoOwner);
        vm.expectRevert(AlignmentRegistryV1.InvalidReferenceKind.selector);
        registry.setReferencePool(
            ms2Target,
            MS2,
            IAlignmentRegistry.ReferencePool({ pool: address(checkpoint), kind: V4_REFERENCE, twapWindow: 3600 })
        );
    }

    function test_AKindZeroPinClearsTheLeg() public {
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);
        vm.prank(daoOwner);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));

        MockUniV3RefPool ms2Weth = new MockUniV3RefPool(MS2, weth);
        uniFactory.register(MS2, weth, ms2Weth.fee(), address(ms2Weth));
        vm.prank(daoOwner);
        registry.setReferencePool(
            ms2Target, MS2, IAlignmentRegistry.ReferencePool({ pool: address(ms2Weth), kind: 0, twapWindow: 0 })
        );
        assertEq(registry.getReferencePool(ms2Target, MS2).kind, 0);
        assertEq(registry.getV4ReferenceLeg(ms2Target, MS2).poolId, bytes32(0));
    }

    /// @notice The floor prices MS2 in CULT at the checkpoint, then that CULT in ETH at CULT's own reference.
    function test_Floor_ComposesThroughThePairsReference() public {
        _pinCult(registry, cultTarget);
        // CULT is currency0, MS2 currency1, so the tick is log(MS2 per CULT): -6932 makes one MS2 two CULT.
        _warmCheckpoint(-6932);
        vm.prank(daoOwner);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));

        // The validator answers only for CULT through CULT's pool: MS2 never reaches it directly.
        RecordingValidator validator = new RecordingValidator(address(cultPool), CULT);
        ReferenceQuoteHarness harness = new ReferenceQuoteHarness();
        uint256 eth = harness.ethFor(registry, address(validator), ms2Target, MS2, 1e18);
        assertApproxEqRel(eth, 3 * 2e18, 1e14, "1 MS2 = 2 CULT at the checkpoint, at 3 wei per CULT");
        assertEq(eth, checkpoint.quote(MS2_CULT_POOL_ID, 3600, false, 1e18) * 3);
    }

    function test_Floor_KindZeroIsUnchanged() public {
        _pinCult(registry, cultTarget);
        RecordingValidator validator = new RecordingValidator(address(cultPool), CULT);
        ReferenceQuoteHarness harness = new ReferenceQuoteHarness();
        assertEq(harness.ethFor(registry, address(validator), cultTarget, CULT, 5), 15);
    }

    function test_Floor_UnsetReferenceReverts() public {
        ReferenceQuoteHarness harness = new ReferenceQuoteHarness();
        address validator = address(new RecordingValidator(address(cultPool), CULT));
        vm.expectRevert(ReferenceQuote.NoReferencePool.selector);
        harness.ethFor(registry, validator, ms2Target, MS2, 1e18);
    }

    function test_Floor_StaleCheckpointFailsClosed() public {
        _pinCult(registry, cultTarget);
        _warmCheckpoint(0);
        vm.prank(daoOwner);
        registry.setV4Reference(ms2Target, MS2, _ms2Ref(3600));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        ReferenceQuoteHarness harness = new ReferenceQuoteHarness();
        address validator = address(new RecordingValidator(address(cultPool), CULT));
        vm.expectRevert();
        harness.ethFor(registry, validator, ms2Target, MS2, 1e18);
    }
}
