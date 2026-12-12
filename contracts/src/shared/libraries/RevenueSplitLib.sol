// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title RevenueSplitLib
/// @notice Revenue splits: `split` = 1/19/80, the one split every vault family takes, for graduation
///         and for mint settlement alike; `carveAllowance` + `splitGraduation` = graduation with an
///         optional tithed creator carve.
library RevenueSplitLib {
    /// @dev `vaultType` is in neither the liquidity nor the yield set.
    error UnknownVaultFamily(string vaultType);

    // Hashes of the recognized vaultType() literals, matched by `isLiquidityFamily`.
    bytes32 private constant _HASH_UNISWAP_V4_LP = keccak256(bytes("UniswapV4LP"));
    bytes32 private constant _HASH_ZAMM_LP = keccak256(bytes("ZAMMLP"));
    bytes32 private constant _HASH_AAVE_ENDOWMENT = keccak256(bytes("AaveEndowment"));

    struct Split {
        uint256 protocolCut; // 1%
        uint256 vaultCut; // vault share
        uint256 remainder; // creator/LP share
    }

    /// @dev Splits `amount` 1/19/80: protocol = amount / 100, vault = amount * 19 / 100 (both floored),
    ///      remainder = amount - protocol - vault (absorbs rounding dust).
    function split(uint256 amount) internal pure returns (Split memory s) {
        s.protocolCut = amount / 100;
        s.vaultCut = (amount * 19) / 100;
        s.remainder = amount - s.protocolCut - s.vaultCut;
    }

    /// @dev Returns true if `vaultType` is in the liquidity set {"UniswapV4LP","ZAMMLP"}, false if in the
    ///      yield set {"AaveEndowment"}. Reverts {UnknownVaultFamily} otherwise, never defaulting.
    function isLiquidityFamily(string memory vaultType) internal pure returns (bool liquidityFamily) {
        bytes32 h = keccak256(bytes(vaultType));
        if (h == _HASH_UNISWAP_V4_LP || h == _HASH_ZAMM_LP) {
            return true;
        }
        if (h == _HASH_AAVE_ENDOWMENT) {
            return false;
        }
        revert UnknownVaultFamily(vaultType);
    }

    // ── Graduation carve-out ───────────────────────────────────────────────────

    /// @dev Bracket parameters for the creator carve allowance; the rate falls as the raise grows.
    struct BracketParams {
        uint256 b1; // first bracket upper bound (wei), e.g. 4 ether
        uint256 b2; // second bracket upper bound (wei), >= b1, e.g. 20 ether
        uint16 r1; // bps rate on raise in [0, b1], e.g. 5000
        uint16 r2; // bps rate on raise in (b1, b2], e.g. 2500
        uint16 r3; // bps rate on raise beyond b2, e.g. 1000
    }

    /// @notice Graduation payout with an optional creator carve. All parts sum to the raise exactly.
    struct GraduationSplit {
        uint256 protocolCut; // 1% of raise + 1% of carve
        uint256 vaultCut; // 19% of raise + 19% of carve
        uint256 creatorCut; // 80% of carve (absorbs carve rounding dust)
        uint256 ethForPool; // remainder → LP
        uint256 carveApplied; // effective (clamped) gross carve; creator+vault+protocol carve parts sum to this
    }

    /// @notice Protocol carve allowance for a given raise: progressive brackets, marginal-rate style.
    /// @dev allowance(R) = r1·min(R,b1) + r2·(min(R,b2)-b1)⁺ + r3·(R-b2)⁺, each term in bps.
    ///      Continuous at breakpoints and monotonically non-decreasing in R by construction.
    ///      Assumes b1 <= b2 (factory-validated).
    function carveAllowance(uint256 raise, BracketParams memory p) internal pure returns (uint256 allowance) {
        uint256 tier1 = raise < p.b1 ? raise : p.b1;
        allowance = (tier1 * p.r1) / 10000;
        if (raise > p.b1) {
            uint256 tier2 = (raise < p.b2 ? raise : p.b2) - p.b1;
            allowance += (tier2 * p.r2) / 10000;
        }
        if (raise > p.b2) {
            allowance += ((raise - p.b2) * p.r3) / 10000;
        }
    }

    /// @dev Splits `raise` 1/19/80, then carves up to `carveEth` out of the LP 80, leaving at least
    ///      `minPoolEth` for the pool, and tithes the carve 80 creator / 19 vault / 1 protocol. Never reverts:
    ///      a thin raise squeezes the carve, to zero if needed.
    ///
    ///      Note: With `minPoolEth = 0` the carve can take the whole LP 80, so `carveEth` MUST already be
    ///      clamped by the caller (as `ERC404Factory.effectiveCarveEth` does) or a real floor passed.
    function splitGraduation(uint256 raise, uint256 carveEth, uint256 minPoolEth)
        internal
        pure
        returns (GraduationSplit memory g)
    {
        Split memory base = split(raise);
        uint256 lp = base.remainder; // the 80
        uint256 headroom = lp > minPoolEth ? lp - minPoolEth : 0;
        uint256 carve = carveEth > headroom ? headroom : carveEth;

        // Tithe on the carved amount itself: even extraction feeds alignment.
        uint256 carveProtocol = carve / 100;
        uint256 carveVault = (carve * 19) / 100;

        g.protocolCut = base.protocolCut + carveProtocol;
        g.vaultCut = base.vaultCut + carveVault;
        g.creatorCut = carve - carveProtocol - carveVault;
        g.ethForPool = lp - carve;
        g.carveApplied = carve;
    }
}
