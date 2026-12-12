// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IFactory
/// @notice Minimal interface every factory implements.
///
/// @dev Note:
/// - MasterRegistry verifies `protocol()` at registration; revenue-split mechanics are
///   factory-specific and verified by governance at approval.
interface IFactory {
    /// @dev Returns the protocol authority address.
    function protocol() external view returns (address);

    /// @dev Returns the component tag hashes this factory supports (possibly none), each a keccak256
    /// tag matching a ComponentRegistry category, e.g. `keccak256("gating")`.
    function features() external view returns (bytes32[] memory);

    /// @dev Returns the subset of {features} that MUST be set to a non-zero component.
    function requiredFeatures() external view returns (bytes32[] memory);
}
