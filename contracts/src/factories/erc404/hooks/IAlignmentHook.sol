// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IAlignmentVault } from "../../../interfaces/IAlignmentVault.sol";

/// @title IAlignmentHook
/// @notice A Uniswap v4 hook that can be plugged into a graduated pool as an alignment addon, exposing
/// the fee it takes, the benefactor it credits and the vault it forwards to.
///
/// @dev Note:
/// - `UniAlignmentV4Hook` implements it, with all three as public immutables.
interface IAlignmentHook is IHooks {
    /// @dev Returns the hook fee, in basis points of the ETH side of each swap.
    function hookFeeBips() external view returns (uint256);

    /// @dev Returns the identity credited for this pool's swap-fee contributions.
    function benefactor() external view returns (address);

    /// @dev Returns the alignment vault swap fees are forwarded to.
    function vault() external view returns (IAlignmentVault);
}
