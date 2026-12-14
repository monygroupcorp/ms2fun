// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Ownable } from "solady/auth/Ownable.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { BondingCurveMath } from "./libraries/BondingCurveMath.sol";
import { ICurveComputer } from "../../interfaces/ICurveComputer.sol";

/// @title CurveParamsComputer
/// @notice Computes bonding curve parameters from a graduation profile and NFT count.
///
/// @dev Note:
/// - Separate from ERC404Factory for bytecode size; it owns the curve weights and has no storage
///   dependency on the factory.
/// - The pole is solved per collection from `liquidityReserveBps`, so the curve ends where the pool
///   opens: at `0.8 * (1 - r) / r` times the curve's average price, `r = liquidityReserveBps / 1e4`.
/// - The stored `poleWad` is only a starting probe; the post-solve parity assertion governs the result.
contract CurveParamsComputer is Ownable, ICurveComputer {
    using FixedPointMathLib for uint256;

    error InvalidAddress();
    error ReferenceAreaZero();
    error PoleOutOfBand();
    error KWeightZero();
    error ParityTargetUnreachable();
    error ParityToleranceExceeded();

    /// @dev LP share of the raise (80%, beside 19% vault and 1% protocol), WAD.
    uint256 internal constant LP_SHARE_WAD = 0.8e18;

    /// @dev Lower bound of the pole band.
    ///
    ///      Note: `> 1e18` alone is not enough: a pole just above 1e18 puts the graduation price far
    ///      beyond reach, so the bond could never complete.
    uint256 public constant MIN_POLE_WAD = 1.02e18;
    /// @dev Upper bound of the pole band.
    uint256 public constant MAX_POLE_WAD = 2e18;

    /// @dev Maximum relative deviation of the achieved graduation multiple from the target, WAD.
    uint256 public constant PARITY_TOLERANCE_WAD = 1e12; // 1e-6 relative

    /// @dev Maximum bisection steps.
    uint256 internal constant MAX_SOLVE_ITERATIONS = 128;

    /// @dev Amplitude weight. Cancels out of the result, which is rescaled to hit `targetETH`; non-zero
    ///      so the reference area is well defined.
    uint256 public kWeight = 0.025 ether;

    /// @dev Starting probe for {solvePole}. Economically inert: the solve accepts it only within
    ///      `PARITY_TOLERANCE_WAD` of the target.
    uint256 public poleWad = 1.0438e18;

    event CurveWeightsUpdated();

    constructor(address _protocol) {
        if (_protocol == address(0)) revert InvalidAddress();
        _initializeOwner(_protocol);
    }

    /// @dev Sets `kWeight` and `poleWad`. Owner-only. Reverts {KWeightZero} on a zero `_kWeight`,
    ///      {PoleOutOfBand} outside `[MIN_POLE_WAD, MAX_POLE_WAD]`. Emits a {CurveWeightsUpdated} event.
    function setCurveWeights(uint256 _kWeight, uint256 _poleWad) external onlyOwner {
        if (_kWeight == 0) revert KWeightZero();
        if (_poleWad < MIN_POLE_WAD || _poleWad > MAX_POLE_WAD) revert PoleOutOfBand();
        kWeight = _kWeight;
        poleWad = _poleWad;
        emit CurveWeightsUpdated();
    }

    /// @dev Returns the cost to buy `amount` tokens at `currentSupply`.
    function calculateCost(BondingCurveMath.Params calldata params, uint256 currentSupply, uint256 amount)
        external
        pure
        returns (uint256)
    {
        return BondingCurveMath.calculateCost(params, currentSupply, amount);
    }

    /// @dev Returns the refund for selling `amount` tokens at `currentSupply`.
    function calculateRefund(BondingCurveMath.Params calldata params, uint256 currentSupply, uint256 amount)
        external
        pure
        returns (uint256)
    {
        return BondingCurveMath.calculateRefund(params, currentSupply, amount);
    }

    /// @dev Returns `G = 0.8 * (1 - r) / r`, `r = liquidityReserveBps / 1e4`, in WAD: the pool's
    ///      opening price over the curve's average price.
    ///
    ///      Note: A creator carve comes out of the LP share, so it can only open the pool below the
    ///      curve's end price.
    function targetGraduationMultiple(uint256 liquidityReserveBps) public pure returns (uint256 targetG) {
        targetG = (LP_SHARE_WAD * (10000 - liquidityReserveBps)) / liquidityReserveBps;
    }

    /// @dev Returns `G = (R - 1) / ln R`, `R = poleWad_ / (poleWad_ - 1e18)`, in WAD. Strictly
    ///      decreasing in `poleWad_` over the band.
    function graduationMultipleAt(uint256 poleWad_) public pure returns (uint256 g) {
        uint256 eps = poleWad_ - 1e18;
        uint256 r = poleWad_.divWad(eps);
        uint256 lnR = uint256(FixedPointMathLib.lnWad(int256(r)));
        g = (r - 1e18).divWad(lnR);
    }

    /// @dev Returns whether {solvePole} can reach the parity target of `liquidityReserveBps` within the
    ///      pole band, the same predicate it reverts on. Never reverts.
    function isReserveBpsAdmissible(uint256 liquidityReserveBps) external pure returns (bool admissible) {
        if (liquidityReserveBps == 0 || liquidityReserveBps >= 10000) return false;
        uint256 targetG = targetGraduationMultiple(liquidityReserveBps);
        return targetG <= graduationMultipleAt(MIN_POLE_WAD) && targetG >= graduationMultipleAt(MAX_POLE_WAD);
    }

    /// @dev Returns the pole whose graduation multiple is `targetG`, by bisection over the band.
    ///      Reverts {ParityTargetUnreachable} rather than clamping a target outside the band.
    function solvePole(uint256 targetG) public view returns (uint256 pole) {
        uint256 lo = MIN_POLE_WAD;
        uint256 hi = MAX_POLE_WAD;

        // Monotone decreasing: G(lo) is the largest reachable multiple, G(hi) the smallest.
        if (targetG > graduationMultipleAt(lo) || targetG < graduationMultipleAt(hi)) {
            revert ParityTargetUnreachable();
        }

        // The owner-set probe can shorten the solve but cannot change what it may return.
        uint256 probe = poleWad;
        if (probe >= lo && probe <= hi && _withinTolerance(graduationMultipleAt(probe), targetG)) {
            return probe;
        }

        for (uint256 i = 0; i < MAX_SOLVE_ITERATIONS; i++) {
            if (hi - lo <= 1) break;
            uint256 mid = (lo + hi) / 2;
            if (graduationMultipleAt(mid) > targetG) {
                lo = mid;
            } else {
                hi = mid;
            }
        }

        pole = _withinTolerance(graduationMultipleAt(lo), targetG) ? lo : hi;
    }

    /// @dev Returns curve params raising `targetETH` over `nftCount * unitPerNFT * 1e18` tokens less the
    ///      `liquidityReserveBps` reserve.
    function computeCurveParams(uint256 nftCount, uint256 targetETH, uint256 unitPerNFT, uint256 liquidityReserveBps)
        public
        view
        returns (BondingCurveMath.Params memory params)
    {
        uint256 totalSupply = nftCount * unitPerNFT * 1e18;
        uint256 liquidityReserve = (totalSupply * liquidityReserveBps) / 10000; // round down: slightly more for bonding
        uint256 maxBondingSupply = totalSupply - liquidityReserve;
        return _paramsForBondingSupply(maxBondingSupply, targetETH, liquidityReserveBps);
    }

    /// @dev Returns curve params raising `targetETH` over exactly `maxBondingSupply`, the pole solved from
    ///      `liquidityReserveBps`. The factory passes the instance's own bonding cap, so the curve ends
    ///      exactly where buys stop.
    function computeCurveParamsFromBondingSupply(
        uint256 maxBondingSupply,
        uint256 targetETH,
        uint256 liquidityReserveBps
    ) public view returns (BondingCurveMath.Params memory params) {
        return _paramsForBondingSupply(maxBondingSupply, targetETH, liquidityReserveBps);
    }

    /// @dev Solves the pole from `liquidityReserveBps` and scales `kCoeff` to raise `targetETH` over
    ///      `maxBondingSupply`. Reverts {ParityToleranceExceeded} or {ReferenceAreaZero}.
    function _paramsForBondingSupply(uint256 maxBondingSupply, uint256 targetETH, uint256 liquidityReserveBps)
        internal
        view
        returns (BondingCurveMath.Params memory params)
    {
        // Normalization: the bonding cap maps to ~1e18 (one WAD) of normalized supply.
        uint256 normFactor = maxBondingSupply / 1e18; // round down, guarded by != 0 below
        if (normFactor == 0) normFactor = 1;

        // Shape: solved from this collection's own LP reserve, then asserted.
        uint256 targetG = targetGraduationMultiple(liquidityReserveBps);
        uint256 solvedPole = solvePole(targetG);
        if (solvedPole < MIN_POLE_WAD || solvedPole > MAX_POLE_WAD) revert PoleOutOfBand();
        if (!_withinTolerance(graduationMultipleAt(solvedPole), targetG)) revert ParityToleranceExceeded();

        // Reference integral at the unit amplitude weight.
        BondingCurveMath.Params memory refParams =
            BondingCurveMath.Params({ kCoeff: kWeight, poleWad: solvedPole, normalizationFactor: normFactor });

        uint256 referenceArea = BondingCurveMath.calculateCost(refParams, 0, maxBondingSupply);
        if (referenceArea == 0) revert ReferenceAreaZero();

        // Scale factor: targetETH / referenceArea (in wad)
        uint256 scaleFactor = targetETH.divWad(referenceArea);

        params = BondingCurveMath.Params({
            kCoeff: kWeight.mulWad(scaleFactor), poleWad: solvedPole, normalizationFactor: normFactor
        });
    }

    /// @dev |achieved - target| <= target * PARITY_TOLERANCE_WAD / 1e18
    function _withinTolerance(uint256 achieved, uint256 target) internal pure returns (bool) {
        uint256 diff = achieved > target ? achieved - target : target - achieved;
        return diff <= target.mulWad(PARITY_TOLERANCE_WAD);
    }
}
