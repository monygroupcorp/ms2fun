// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { BondingCurveMath } from "../factories/erc404/libraries/BondingCurveMath.sol";

/// @notice Interface for bonding curve parameter computers, registered in ComponentRegistry under
///         `keccak256("curve")` and called once at instance creation.
interface ICurveComputer {
    /// @dev Returns curve params from graduation preset inputs.
    function computeCurveParams(uint256 nftCount, uint256 targetETH, uint256 unitPerNFT, uint256 liquidityReserveBps)
        external
        view
        returns (BondingCurveMath.Params memory);

    /// @dev Returns whether {computeCurveParams} can serve `liquidityReserveBps`. MUST NOT revert.
    ///
    ///      Note: The band is a property of the computer, so a caller storing a reserve ahead of any
    ///      create asks here rather than hardcoding a copy of it.
    function isReserveBpsAdmissible(uint256 liquidityReserveBps) external view returns (bool admissible);
}
