// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { ReferralSplitLib } from "../../../src/shared/libraries/ReferralSplitLib.sol";

/// @title ReferralSplitLibTest
/// @notice Conservation against the creator's remainder, the cap, and the two passthrough cases
///         (no referrer, zero bps) that must cost the creator nothing.
contract ReferralSplitLibTest is Test {
    /// @dev A direct internal-library call inlines, so `vm.expectRevert` sees no call depth to
    ///      match against. Routed through `this.` (an external call) so the revert test below
    ///      actually exercises the depth `vm.expectRevert` checks.
    function externalSplit(uint256 remainder, address referrer, uint16 referralBps)
        external
        pure
        returns (ReferralSplitLib.Split memory)
    {
        return ReferralSplitLib.split(remainder, referrer, referralBps);
    }

    function test_zeroReferrer_paysCreatorWhole() public pure {
        ReferralSplitLib.Split memory s = ReferralSplitLib.split(1 ether, address(0), 2500);
        assertEq(s.referrerCut, 0, "referrerCut");
        assertEq(s.creatorCut, 1 ether, "creatorCut");
    }

    function test_zeroBps_paysCreatorWhole() public pure {
        ReferralSplitLib.Split memory s = ReferralSplitLib.split(1 ether, address(0xBEEF), 0);
        assertEq(s.referrerCut, 0, "referrerCut");
        assertEq(s.creatorCut, 1 ether, "creatorCut");
    }

    function test_workedPoints() public pure {
        // 25% cap, round numbers.
        ReferralSplitLib.Split memory s = ReferralSplitLib.split(100, address(0xBEEF), 2500);
        assertEq(s.referrerCut, 25, "referrerCut at cap");
        assertEq(s.creatorCut, 75, "creatorCut at cap");

        // 5%, objkt's own observed live default.
        s = ReferralSplitLib.split(1 ether, address(0xBEEF), 500);
        assertEq(s.referrerCut, 0.05 ether, "referrerCut at 5%");
        assertEq(s.creatorCut, 0.95 ether, "creatorCut at 5%");
    }

    function test_revertsPastCap() public {
        vm.expectRevert(abi.encodeWithSelector(ReferralSplitLib.ReferralBpsTooHigh.selector, 2501));
        this.externalSplit(1 ether, address(0xBEEF), 2501);
    }

    function test_atCap_doesNotRevert() public pure {
        ReferralSplitLib.split(1 ether, address(0xBEEF), ReferralSplitLib.MAX_REFERRAL_BPS);
    }

    /// @notice referrerCut + creatorCut == remainder, for any remainder and any bps up to the cap —
    ///         the referral leg can only move value within the creator's own share, never create or
    ///         destroy it.
    function testFuzz_conservesRemainder(uint256 remainder, address referrer, uint16 referralBps) public pure {
        remainder = bound(remainder, 0, type(uint256).max / 10000);
        referralBps = uint16(bound(referralBps, 0, ReferralSplitLib.MAX_REFERRAL_BPS));
        ReferralSplitLib.Split memory s = ReferralSplitLib.split(remainder, referrer, referralBps);
        assertEq(s.referrerCut + s.creatorCut, remainder, "conserves remainder");
    }

    /// @notice A real referrer's cut only grows with the rate: raising `referralBps` never pays the
    ///         referrer less off the same remainder.
    function testFuzz_referrerCutMonotonicInBps(uint256 remainder, uint16 loBps, uint16 hiBps) public pure {
        remainder = bound(remainder, 0, type(uint256).max / 10000);
        loBps = uint16(bound(loBps, 0, ReferralSplitLib.MAX_REFERRAL_BPS));
        hiBps = uint16(bound(hiBps, loBps, ReferralSplitLib.MAX_REFERRAL_BPS));
        ReferralSplitLib.Split memory lo = ReferralSplitLib.split(remainder, address(0xBEEF), loBps);
        ReferralSplitLib.Split memory hi = ReferralSplitLib.split(remainder, address(0xBEEF), hiBps);
        assertLe(lo.referrerCut, hi.referrerCut, "referrerCut monotonic in bps");
    }
}
