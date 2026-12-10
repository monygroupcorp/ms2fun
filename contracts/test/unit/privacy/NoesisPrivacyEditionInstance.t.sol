// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { NoesisPrivacyEditionInstance } from "../../../src/factories/privacy/NoesisPrivacyEditionInstance.sol";
import { CdpLeg } from "../../../src/interfaces/privacy/ITacitConfidentialPool.sol";
import { MockTacitPool } from "../../mocks/MockTacitPool.sol";
import { MockVault } from "../../mocks/MockVault.sol";
import { MockRevertingVault } from "../../mocks/MockRevertingVault.sol";
import { MockMasterRegistry } from "../../mocks/MockMasterRegistry.sol";

/**
 * @title NoesisPrivacyEditionInstanceTest
 * @notice Drives the controller hooks the way MockTacitPool (standing in for the real
 *         ConfidentialPool) would, proving the standard's own accounting — the mint-time split
 *         (RevenueSplitLib, taken from the ticket price, never the collateral), the hold window, the
 *         collateral-amount gate, and pinned-CID fee-growth tiering — independent of any live chain.
 *         The real pool's ABI/interface compatibility is proved separately, against mainnet state,
 *         by test/fork/privacy/NoesisPrivacyEditionConfidentialPoolFork.t.sol.
 */
contract NoesisPrivacyEditionInstanceTest is Test {
    MockTacitPool pool;
    MockMasterRegistry registry;
    MockVault vault;
    NoesisPrivacyEditionInstance edition;

    address artist = address(0xA12715);
    address protocolTreasury = address(0xFEE7);
    address buyer = address(0xB0772);

    bytes32 constant COLLATERAL_ASSET = keccak256("test-collateral-asset");
    bytes32 constant FEE_POOL_ID = keccak256("test-fee-pool");
    uint256 constant COLLATERAL_PER_UNIT = 1e8; // 1 unit of the pool's in-system value per edition unit
    uint64 constant MIN_HOLD = 1 days;
    uint256 constant PRICE = 0.1 ether;
    uint256 constant BPS_PER_TIER = 500; // 5%

    function _deploy(uint64 maxSupply, uint256 price, uint256 bpsPerTier, bytes32 feePoolId)
        internal
        returns (NoesisPrivacyEditionInstance)
    {
        string[] memory cids = new string[](3);
        cids[0] = "bafy-seed";
        cids[1] = "bafy-tier1";
        cids[2] = "bafy-tier2";

        NoesisPrivacyEditionInstance.Config memory c = NoesisPrivacyEditionInstance.Config({
            artist: artist,
            protocolTreasury: protocolTreasury,
            vault: address(vault),
            masterRegistry: address(registry),
            maxSupply: maxSupply,
            collateralAsset: COLLATERAL_ASSET,
            collateralPerUnit: COLLATERAL_PER_UNIT,
            minHold: MIN_HOLD,
            price: price,
            bpsPerTier: bpsPerTier,
            feePoolId: feePoolId
        });
        return new NoesisPrivacyEditionInstance(address(pool), c, "Test Edition", "A privacy-native edition", cids);
    }

    function setUp() public {
        pool = new MockTacitPool();
        registry = new MockMasterRegistry();
        vault = new MockVault();
        edition = _deploy(10, PRICE, BPS_PER_TIER, FEE_POOL_ID);
        pool.setPool(FEE_POOL_ID, 100e18, 100e18, 100e18); // live pair so feeIndex() doesn't revert at mint
        vm.deal(buyer, 10 ether);
    }

    function _leg(uint256 value) internal pure returns (CdpLeg[] memory legs) {
        legs = new CdpLeg[](1);
        legs[0] = CdpLeg({ asset: COLLATERAL_ASSET, value: value });
    }

    // ───────────── mint-time split: ticket price, never the collateral ─────────────

    function test_buy_splitsTicketPrice_1_19_80() public {
        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);

        assertEq(protocolTreasury.balance, PRICE / 100, "protocol 1%");
        assertEq(
            vault.benefactorTotalETH(address(edition)),
            (PRICE * 19) / 100,
            "vault 19% - credited to the instance, matching every other noesis standard's convention"
        );
        assertEq(artist.balance, PRICE - PRICE / 100 - (PRICE * 19) / 100, "artist 80% remainder");
        assertEq(edition.pendingUnits(buyer), 1);
    }

    function test_buy_vaultDeCurated_routesToArtist() public {
        registry.setVaultRegistered(address(vault), false);
        uint256 artistBefore = artist.balance;

        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);

        assertEq(vault.benefactorTotalETH(address(edition)), 0, "de-curated vault gets nothing");
        assertEq(artist.balance - artistBefore, PRICE - PRICE / 100, "artist absorbs the vault cut too");
    }

    function test_buy_pastRemainingSupply_reverts() public {
        NoesisPrivacyEditionInstance small = _deploy(2, PRICE, 0, bytes32(0));
        vm.deal(address(0x1), 10 ether);
        vm.deal(address(0x2), 10 ether);

        vm.prank(address(0x1));
        small.buy{ value: PRICE * 2 }(2); // takes the whole supply

        vm.prank(address(0x2));
        vm.expectRevert(NoesisPrivacyEditionInstance.SoldOut.selector);
        small.buy{ value: PRICE }(1); // nothing left to reserve - must not take payment for it
    }

    function test_buy_vaultReverts_fallsBackToArtist() public {
        MockRevertingVault revertingVault = new MockRevertingVault();
        NoesisPrivacyEditionInstance e2;
        {
            string[] memory cids = new string[](1);
            cids[0] = "bafy-seed";
            NoesisPrivacyEditionInstance.Config memory c = NoesisPrivacyEditionInstance.Config({
                artist: artist,
                protocolTreasury: protocolTreasury,
                vault: address(revertingVault),
                masterRegistry: address(registry),
                maxSupply: 10,
                collateralAsset: bytes32(0),
                collateralPerUnit: 0,
                minHold: 0,
                price: PRICE,
                bpsPerTier: 0,
                feePoolId: bytes32(0)
            });
            e2 = new NoesisPrivacyEditionInstance(address(pool), c, "E2", "E2", cids);
        }
        uint256 artistBefore = artist.balance;
        vm.prank(buyer);
        e2.buy{ value: PRICE }(1);
        assertEq(artist.balance - artistBefore, PRICE - PRICE / 100, "reverting vault's cut falls to the artist");
    }

    function test_buy_wrongPayment_reverts() public {
        vm.prank(buyer);
        vm.expectRevert(NoesisPrivacyEditionInstance.WrongPayment.selector);
        edition.buy{ value: PRICE }(2); // paid for 1, claims 2
    }

    // ───────────── pool hooks: mint ─────────────

    function test_onCdpMint_requiresPaidUnits() public {
        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);

        vm.prank(buyer, buyer); // tx.origin == buyer
        pool.mint(address(edition), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);

        assertEq(edition.totalMinted(), 1);
        assertEq(edition.pendingUnits(buyer), 0);
    }

    function test_onCdpMint_unpaidBuyer_reverts() public {
        vm.prank(address(0xBAD), address(0xBAD));
        vm.expectRevert(NoesisPrivacyEditionInstance.NotYourUnits.selector);
        pool.mint(address(edition), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);
    }

    function test_onCdpMint_onlyPool() public {
        vm.expectRevert(NoesisPrivacyEditionInstance.OnlyPool.selector);
        edition.onCdpMint(_leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);
    }

    function test_onCdpMint_underCollateralized_reverts() public {
        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);
        vm.prank(buyer, buyer);
        vm.expectRevert(NoesisPrivacyEditionInstance.BadCollateral.selector);
        pool.mint(address(edition), _leg(COLLATERAL_PER_UNIT - 1), 1, bytes32(uint256(100)), 0);
    }

    function test_onCdpMint_soldOut_reverts() public {
        NoesisPrivacyEditionInstance small = _deploy(1, 0, 0, bytes32(0));
        vm.prank(address(this), address(this));
        pool.mint(address(small), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);
        vm.prank(address(this), address(this));
        vm.expectRevert(NoesisPrivacyEditionInstance.SoldOut.selector);
        pool.mint(address(small), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(101)), 0);
    }

    function test_onCdpMint_freeEdition_needsNoTicket() public {
        NoesisPrivacyEditionInstance free = _deploy(5, 0, 0, bytes32(0));
        vm.prank(address(0xCAFE), address(0xCAFE));
        pool.mint(address(free), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);
        assertEq(free.totalMinted(), 1);
    }

    // ───────────── pool hooks: redeem / hold window ─────────────

    function test_redeem_beforeHoldWindow_reverts() public {
        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);
        vm.prank(buyer, buyer);
        pool.mint(address(edition), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);

        bytes32 nullifier = edition.positionNullifier(bytes32(uint256(100)));
        vm.expectRevert(NoesisPrivacyEditionInstance.NotRedeemable.selector);
        pool.close(address(edition), 1, 1, 0, _leg(COLLATERAL_PER_UNIT), nullifier);
    }

    function test_redeem_afterHoldWindow_returnsFullCollateral() public {
        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);
        vm.prank(buyer, buyer);
        pool.mint(address(edition), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);

        vm.warp(block.timestamp + MIN_HOLD + 1);
        bytes32 nullifier = edition.positionNullifier(bytes32(uint256(100)));
        pool.close(address(edition), 1, 1, 0, _leg(COLLATERAL_PER_UNIT), nullifier);

        assertEq(edition.totalRedeemed(), 1);
        (, uint256 mintIndex,) = edition.positions(nullifier);
        assertEq(mintIndex, 0, "position deleted - the redeemed collateral is the holder's, untouched by this contract");
    }

    function test_redeem_unknownPosition_reverts() public {
        vm.expectRevert(NoesisPrivacyEditionInstance.UnknownPosition.selector);
        pool.close(address(edition), 1, 1, 0, _leg(COLLATERAL_PER_UNIT), bytes32(uint256(999)));
    }

    function test_liquidate_alwaysReverts() public {
        vm.expectRevert(NoesisPrivacyEditionInstance.NotLiquidatable.selector);
        vm.prank(address(pool));
        edition.onCdpLiquidate(_leg(COLLATERAL_PER_UNIT), 1, 1, 0, bytes32(uint256(100)));
    }

    function test_topup_alwaysReverts() public {
        vm.expectRevert(NoesisPrivacyEditionInstance.NoTopups.selector);
        vm.prank(address(pool));
        edition.onCdpTopup(
            _leg(COLLATERAL_PER_UNIT), _leg(COLLATERAL_PER_UNIT), 1, 0, bytes32(uint256(100)), bytes32(uint256(101))
        );
    }

    // ───────────── pinned-CID fee-growth tiering ─────────────

    function test_tierEarned_risesWithFeeGrowth_andTokenURI_pointsAtPinnedCID() public {
        pool.setPool(FEE_POOL_ID, 100e18, 100e18, 100e18); // feeIndex = sqrt(100e18*100e18)/100e18 = 1e18

        vm.prank(buyer);
        edition.buy{ value: PRICE }(1);
        vm.prank(buyer, buyer);
        pool.mint(address(edition), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);
        bytes32 nullifier = edition.positionNullifier(bytes32(uint256(100)));

        assertEq(edition.tierEarned(nullifier), 0, "no growth yet: seed tier");

        // Fees land in the reserves without moving totalShares: index rises ~10%.
        pool.setPool(FEE_POOL_ID, 110e18, 110e18, 100e18);
        assertEq(edition.growthBps(nullifier), 1000, "10% growth");
        assertEq(edition.tierEarned(nullifier), 2, "1000bps / 500bps-per-tier = tier 2 (clamped to the top tier)");

        string memory uri = edition.tokenURI(nullifier);
        assertTrue(bytes(uri).length > 0);
    }

    function test_tiering_disabled_staysOnSeedTier() public {
        NoesisPrivacyEditionInstance noTiering = _deploy(5, 0, 0, bytes32(0));
        vm.prank(address(0xD00D), address(0xD00D));
        pool.mint(address(noTiering), _leg(COLLATERAL_PER_UNIT), 1, bytes32(uint256(100)), 0);
        bytes32 nullifier = noTiering.positionNullifier(bytes32(uint256(100)));
        assertEq(noTiering.tierEarned(nullifier), 0);
        assertEq(noTiering.growthBps(nullifier), 0);
    }

    // ───────────── construction guards ─────────────

    function test_constructor_rejectsEmptyTierCID() public {
        string[] memory cids = new string[](2);
        cids[0] = "bafy-seed";
        cids[1] = "";
        NoesisPrivacyEditionInstance.Config memory c = NoesisPrivacyEditionInstance.Config({
            artist: artist,
            protocolTreasury: protocolTreasury,
            vault: address(vault),
            masterRegistry: address(registry),
            maxSupply: 1,
            collateralAsset: bytes32(0),
            collateralPerUnit: 0,
            minHold: 0,
            price: 0,
            bpsPerTier: 0,
            feePoolId: bytes32(0)
        });
        vm.expectRevert(NoesisPrivacyEditionInstance.BadTiers.selector);
        new NoesisPrivacyEditionInstance(address(pool), c, "N", "N", cids);
    }

    function test_constructor_rejectsTieringWithoutFeePool() public {
        string[] memory cids = new string[](1);
        cids[0] = "bafy-seed";
        NoesisPrivacyEditionInstance.Config memory c = NoesisPrivacyEditionInstance.Config({
            artist: artist,
            protocolTreasury: protocolTreasury,
            vault: address(vault),
            masterRegistry: address(registry),
            maxSupply: 1,
            collateralAsset: bytes32(0),
            collateralPerUnit: 0,
            minHold: 0,
            price: 0,
            bpsPerTier: 500,
            feePoolId: bytes32(0)
        });
        vm.expectRevert(NoesisPrivacyEditionInstance.BadTierConfig.selector);
        new NoesisPrivacyEditionInstance(address(pool), c, "N", "N", cids);
    }
}
