// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title ReferralSplitLib
/// @notice Carves a sharer's cut out of the creator's remainder of `RevenueSplitLib.split`, at a rate
///         the creator sets per drop. Protocol and vault cuts are computed on the full amount before
///         this runs and never shrink: a referral is funded by the creator's own share alone.
/// @dev Note: `referralBps` is creator-set and bounded by `MAX_REFERRAL_BPS`; a value past the cap is a
///      deploy-config error and reverts loud rather than being clamped silently.
library ReferralSplitLib {
    /// @dev `referralBps` exceeds `MAX_REFERRAL_BPS`.
    error ReferralBpsTooHigh(uint16 referralBps);

    /// @dev Ceiling on the referral share of the creator's remainder: 2,500 bps (25%), the highest
    ///      creator-set bonus objkt's own fee-sharing pays a sharer.
    uint16 internal constant MAX_REFERRAL_BPS = 2500;

    struct Split {
        uint256 referrerCut;
        uint256 creatorCut; // absorbs rounding dust
    }

    /// @dev Splits `remainder` (the creator's 80% leg of `RevenueSplitLib.split`, or a graduation
    ///      carve's creator leg) between `referrer` and the creator, `referralBps` of `remainder` going
    ///      to the referrer. A zero `referrer` or a zero `referralBps` pays the creator the whole
    ///      remainder — unattributed mints cost the creator nothing. Reverts {ReferralBpsTooHigh} past
    ///      `MAX_REFERRAL_BPS`.
    function split(uint256 remainder, address referrer, uint16 referralBps) internal pure returns (Split memory s) {
        if (referralBps > MAX_REFERRAL_BPS) revert ReferralBpsTooHigh(referralBps);
        if (referrer == address(0) || referralBps == 0) {
            s.creatorCut = remainder;
            return s;
        }
        s.referrerCut = (remainder * referralBps) / 10000;
        s.creatorCut = remainder - s.referrerCut;
    }
}
