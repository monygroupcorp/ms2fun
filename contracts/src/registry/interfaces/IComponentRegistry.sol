// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Protocol-level registry for DAO-approved, user-selectable singleton contracts.
/// @dev Each component carries an opaque tag (e.g. keccak256("gating")) and a display name. Type semantics
///      live in factories and interfaces, so the registry is type-agnostic.
interface IComponentRegistry {
    event ComponentApproved(address indexed component, bytes32 indexed tag, string name);
    event ComponentRevoked(address indexed component);

    // ── DAO-only mutations ─────────────────────────────────────────────────────

    /// @notice Approve `component` for factory use under category `tag`, with display label `name`.
    function approveComponent(address component, bytes32 tag, string calldata name) external;

    /// @notice Revoke a previously approved component. Does not affect existing deployed instances.
    function revokeComponent(address component) external;

    // ── Factory validation ─────────────────────────────────────────────────────

    /// @notice Returns true if the component is currently approved.
    function isApprovedComponent(address component) external view returns (bool);

    /// @notice Returns true if the component is currently approved AND was approved under `tag`.
    /// @dev Factories use it so an approved module cannot fill a slot of another type (e.g. a liquidity
    ///      deployer passed as a gating module).
    function isApprovedForTag(address component, bytes32 tag) external view returns (bool);

    // ── Frontend enumeration ──────────────────────────────────────────────────

    /// @notice Returns all currently approved component addresses.
    function getApprovedComponents() external view returns (address[] memory);

    /// @notice Returns all currently approved components matching the given tag.
    function getApprovedComponentsByTag(bytes32 tag) external view returns (address[] memory);
}
