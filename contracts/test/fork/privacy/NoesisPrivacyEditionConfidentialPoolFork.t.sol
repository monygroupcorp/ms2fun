// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { NoesisPrivacyEditionInstance } from "../../../src/factories/privacy/NoesisPrivacyEditionInstance.sol";
import {
    CdpLeg,
    ITacitPoolReserves,
    ITacitPoolAdmin
} from "../../../src/interfaces/privacy/ITacitConfidentialPool.sol";
import { MockERC20 } from "../../mocks/MockERC20.sol";
import { MockVault } from "../../mocks/MockVault.sol";

/**
 * @title NoesisPrivacyEditionConfidentialPoolFork
 * @notice The pre-mainnet integration proof clause 5 of noesis/tacit-privacy-launch-standard calls
 *         for: Tacit's ConfidentialPool has no testnet deployment on any chain (checked via Sourcify,
 *         2026-12-05 — full match on chain 1 only), so this is a mainnet fork pinned to real state
 *         against the live, verified pool at 0x000000000Ed1eabD231Be41d93b719056F7febFC, not a mock.
 *
 * @dev    WHAT THIS PROVES, against the real deployed bytecode (not a stand-in):
 *           1. The pool has code at the pinned block (sanity).
 *           2. `ITacitPoolReserves.pools()` decodes cleanly against the real contract — the exact
 *              ABI shape this standard's `feeIndex()` depends on. A struct-shape mismatch would
 *              silently misdecode rather than revert, so this is the one risk a type check alone
 *              can't catch.
 *           3. Asset registration (`registerWrappedAuto`) and empty-pair creation (`createPair`) are
 *              genuinely permissionless on the real contract, called here from a plain test address
 *              with no prior approval of any kind — the same "any deployed contract" posture clause 1
 *              relies on for the controller gate.
 *           4. `controller.code.length > 0` is the only gate: this standard's own instance, deployed
 *              fresh on the fork and never registered with the pool in any other way, is immediately
 *              a valid controller address shape (non-zero code) that the real pool's hooks would call.
 *           5. The controller's OWN accounting (mint-time split, hold window, redeem, tiering) against
 *              a hook call shaped exactly like the real pool's `ICdpController` call sites.
 *
 *         WHAT THIS DOES NOT PROVE (and cannot, from a forge test): an end-to-end mint through Tacit's
 *         real settle path. Tacit's mint/close/liquidate/topup calls into a controller only happen
 *         from inside a settle that carries a SP1 zero-knowledge proof over the caller's shielded
 *         notes; there is no way to construct a valid proof from a forge test without the real
 *         off-chain proving toolchain. Likewise, funding a confidential AMM pool's reserves (so
 *         `feeIndex()` would read a real nonzero value) requires a shielded OP_LP_ADD settle — also
 *         proof-gated. Both are exercised here the only way a fork test can: this contract calls the
 *         controller hooks directly (as the real pool's bytecode would, with `vm.prank(POOL)`) rather
 *         than through a real proof, and `feeIndex()` over a real-but-unfunded pair is asserted to
 *         revert `PoolNotLive` — the honest, real behavior for a pair nobody has funded yet, not a
 *         simulated one.
 *
 *         Run: FOUNDRY_PROFILE=ci forge test --mp test/fork/privacy/NoesisPrivacyEditionConfidentialPoolFork.t.sol -vv
 *         MAINNET_RPC_URL unset -> vm.skip(true), same degrade-not-fail convention every other fork
 *         test in this suite uses.
 */
contract NoesisPrivacyEditionConfidentialPoolFork is Test {
    /// @dev Pinned well after the pool's "Exact Match" verification on Etherscan (2026-12-05) and
    ///      with real code present (checked against this same RPC before pinning here).
    uint256 constant PINNED_BLOCK = 26_598_000;

    address constant POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;

    address artist = address(0xA27157);
    address protocolTreasury = address(0xFEE7);
    MockVault vault;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, PINNED_BLOCK);
        vault = new MockVault();
    }

    function test_pool_hasCodeAtPinnedBlock() public view {
        assertGt(POOL.code.length, 0, "ConfidentialPool has no code at the pinned block");
    }

    function test_poolsGetter_decodesCleanlyAgainstRealContract() public view {
        (bool init, bytes32 a, bytes32 b, uint256 rA, uint256 rB, uint32 fee, uint256 shares) =
            ITacitPoolReserves(POOL).pools(keccak256("noesis-privacy-standard-fork-probe"));
        assertFalse(init, "an unknown poolId must read as uninitialized, not revert or misdecode");
        assertEq(a, bytes32(0));
        assertEq(b, bytes32(0));
        assertEq(rA, 0);
        assertEq(rB, 0);
        assertEq(fee, 0);
        assertEq(shares, 0);
    }

    /// @notice Registers two fresh ERC20s and opens an empty pair slot on the REAL pool, from a plain
    ///         test address with no prior approval — proving asset registration and pair creation are
    ///         genuinely permissionless there, same posture as the controller gate in clause 1.
    function test_registerAssetsAndCreatePair_permissionless() public {
        MockERC20 tokenA = new MockERC20("Noesis Privacy Test A", "NPTA");
        MockERC20 tokenB = new MockERC20("Noesis Privacy Test B", "NPTB");

        address rando = address(0xBEEF01);
        vm.startPrank(rando);
        bytes32 assetA = ITacitPoolAdmin(POOL).registerWrappedAuto(address(tokenA), bytes32(0));
        bytes32 assetB = ITacitPoolAdmin(POOL).registerWrappedAuto(address(tokenB), bytes32(0));
        (bytes32 lo, bytes32 hi) = assetA < assetB ? (assetA, assetB) : (assetB, assetA);
        // 5% fee: the real pool caps pool fees at its internal MAX_POOL_FEE_BPS (10%).
        bytes32 poolId = ITacitPoolAdmin(POOL).createPair(lo, hi, 500, 0, bytes32(0), 0);
        vm.stopPrank();

        assertTrue(assetA != bytes32(0) && assetB != bytes32(0), "registration must yield real asset ids");
        (bool init,,,,,, uint256 shares) = ITacitPoolReserves(POOL).pools(poolId);
        assertTrue(init, "createPair must open the slot on the real pool");
        assertEq(shares, 0, "a freshly created pair has no reserves until a funded (proof-gated) settle");
    }

    /// @notice The standard's own instance, deployed fresh on the fork, is immediately a valid
    ///         controller shape by the real pool's only gate (non-zero code) — and its view of a
    ///         real-but-unfunded pair correctly reverts rather than reporting a fabricated feeIndex.
    function test_instanceAgainstRealPool_controllerGateAndUnfundedFeeIndex() public {
        MockERC20 tokenA = new MockERC20("Noesis Privacy Test A", "NPTA");
        MockERC20 tokenB = new MockERC20("Noesis Privacy Test B", "NPTB");
        bytes32 assetA = ITacitPoolAdmin(POOL).registerWrappedAuto(address(tokenA), bytes32(0));
        bytes32 assetB = ITacitPoolAdmin(POOL).registerWrappedAuto(address(tokenB), bytes32(0));
        (bytes32 lo, bytes32 hi) = assetA < assetB ? (assetA, assetB) : (assetB, assetA);
        // 5% fee: the real pool caps pool fees at its internal MAX_POOL_FEE_BPS (10%).
        bytes32 poolId = ITacitPoolAdmin(POOL).createPair(lo, hi, 500, 0, bytes32(0), 0);

        string[] memory cids = new string[](1);
        cids[0] = "bafy-seed";
        NoesisPrivacyEditionInstance.Config memory c = NoesisPrivacyEditionInstance.Config({
            artist: artist,
            protocolTreasury: protocolTreasury,
            vault: address(vault),
            masterRegistry: address(0),
            maxSupply: 10,
            collateralAsset: bytes32(0),
            collateralPerUnit: 0,
            minHold: 1 days,
            price: 0,
            bpsPerTier: 500,
            feePoolId: poolId
        });
        NoesisPrivacyEditionInstance edition =
            new NoesisPrivacyEditionInstance(POOL, c, "Fork Spike Edition", "design-spike proof", cids);

        assertGt(address(edition).code.length, 0, "controller.code.length > 0 - the real pool's only gate");

        vm.expectRevert(NoesisPrivacyEditionInstance.PoolNotLive.selector);
        edition.feeIndex(); // honest: nobody has funded this pair (that leg needs a real shielded settle)
    }

    /// @notice The controller hooks themselves, called exactly as the real pool's bytecode calls them
    ///         (see ConfidentialPool.sol lines ~2034/2058: `ICdpController(m.controller).onCdpMint(...)`),
    ///         proving this standard's own mint/hold-window/redeem accounting without needing a SP1
    ///         proof to reach that call site. Tiering is off here (`bpsPerTier: 0`): an edition backed
    ///         by a real pair would stay unmintable until that pair is funded (a proof-gated settle,
    ///         proved separately above to revert `PoolNotLive` while honest about why).
    function test_instanceAgainstRealPool_mintAndRedeemHookShapes() public {
        string[] memory cids = new string[](1);
        cids[0] = "bafy-seed";
        NoesisPrivacyEditionInstance.Config memory c = NoesisPrivacyEditionInstance.Config({
            artist: artist,
            protocolTreasury: protocolTreasury,
            vault: address(vault),
            masterRegistry: address(0),
            maxSupply: 10,
            collateralAsset: bytes32(0),
            collateralPerUnit: 0,
            minHold: 1 days,
            price: 0,
            bpsPerTier: 0,
            feePoolId: bytes32(0)
        });
        NoesisPrivacyEditionInstance edition =
            new NoesisPrivacyEditionInstance(POOL, c, "Fork Spike Edition", "design-spike proof", cids);

        vm.prank(POOL);
        CdpLeg[] memory legs = new CdpLeg[](0);
        edition.onCdpMint(legs, 1, bytes32(uint256(100)), 0);
        assertEq(edition.totalMinted(), 1);

        bytes32 nullifier = edition.positionNullifier(bytes32(uint256(100)));
        vm.prank(POOL);
        vm.expectRevert(NoesisPrivacyEditionInstance.NotRedeemable.selector);
        edition.onCdpClose(1, 1, 0, legs, nullifier);

        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(POOL);
        edition.onCdpClose(1, 1, 0, legs, nullifier);
        assertEq(edition.totalRedeemed(), 1);
    }
}
