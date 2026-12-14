// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

/// @title BondingCurveMath
/// @notice Bonding curve costs and refunds for the hyperbolic price `P(s) = kCoeff / (poleWad - s)`.
///
/// @dev Note:
/// - Integrated in closed form as `I(s) = -kCoeff * ln(1 - s / poleWad)`, where `s` is the WAD-normalized
///   supply `supply / normalizationFactor`.
/// - `poleWad` sits strictly beyond the top of the bonding range (`s` reaches ~1e18 at the bonding cap).
/// - Integrals round down, so buyers pay slightly less than the exact curve.
library BondingCurveMath {
    using FixedPointMathLib for uint256;

    error InvalidBounds();
    error NormalizationFactorZero();
    error AmountExceedsSupply();
    error SupplyAtOrBeyondPole();

    /// @dev Curve parameters. `kCoeff` is the amplitude in wei, scaled so the integral over the bonding
    /// range equals the preset's target ETH. `poleWad` is the asymptote in normalized supply, WAD; the gap
    /// `poleWad - 1e18` is the shape, solved from `liquidityReserveBps` by `CurveParamsComputer`.
    /// `normalizationFactor` maps supply to `s = supply / normalizationFactor`.
    struct Params {
        uint256 kCoeff;
        uint256 poleWad;
        uint256 normalizationFactor;
    }

    /// @dev Returns the ETH integral of the price from `lowerBound` to `upperBound` supply.
    /// Reverts {InvalidBounds} if `upperBound < lowerBound`.
    function calculateIntegral(Params memory params, uint256 lowerBound, uint256 upperBound)
        internal
        pure
        returns (uint256)
    {
        if (upperBound < lowerBound) revert InvalidBounds();
        return _calculateIntegralFromZero(params, upperBound) - _calculateIntegralFromZero(params, lowerBound);
    }

    /// @dev Returns the ETH integral of the price from zero to `supply`. Reverts {NormalizationFactorZero},
    /// or {SupplyAtOrBeyondPole} when the normalized supply reaches `poleWad`.
    function _calculateIntegralFromZero(Params memory params, uint256 supply) private pure returns (uint256) {
        if (params.normalizationFactor == 0) revert NormalizationFactorZero();
        // Floors, so a purchase under `normalizationFactor` base units costs 0; the instance rejects
        // one (`PurchaseTooSmall`).
        uint256 scaledSupplyWad = supply / params.normalizationFactor;

        // Unreachable through the instance, whose buy cap stays inside the pole; refused rather than
        // underflow.
        if (scaledSupplyWad >= params.poleWad) revert SupplyAtOrBeyondPole();

        // `divWad` floors, so `arg` rounds up and the integral rounds down. The check above puts `arg`
        // in [1, 1e18], outside `lnWad`'s revert domain.
        uint256 arg = 1e18 - scaledSupplyWad.divWad(params.poleWad);

        // ln(arg) <= 0 over [1, 1e18]; the integral is its negation, scaled by kCoeff.
        uint256 negLn = uint256(-FixedPointMathLib.lnWad(int256(arg)));

        return params.kCoeff.mulWad(negLn);
    }

    /// @dev Returns the ETH cost of buying `amount` tokens at `currentSupply`.
    function calculateCost(Params memory params, uint256 currentSupply, uint256 amount)
        internal
        pure
        returns (uint256)
    {
        return calculateIntegral(params, currentSupply, currentSupply + amount);
    }

    /// @dev Returns the ETH refund for selling `amount` tokens at `currentSupply`.
    /// Reverts {AmountExceedsSupply} if `amount > currentSupply`.
    function calculateRefund(Params memory params, uint256 currentSupply, uint256 amount)
        internal
        pure
        returns (uint256)
    {
        if (amount > currentSupply) revert AmountExceedsSupply();
        return calculateIntegral(params, currentSupply - amount, currentSupply);
    }
}
