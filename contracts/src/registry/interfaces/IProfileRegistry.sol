// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IProfileRegistry
/// @notice Account-level profile pointers: each address owns one URI pointing at off-chain
/// (IPFS / Arweave / data:) profile JSON.
interface IProfileRegistry {
    /// @dev Emitted when `account` sets its profile pointer to `uri`, or clears it (`uri` empty).
    event ProfileUpdated(address indexed account, string uri);

    /// @dev Sets the caller's profile pointer to `uri`, which MUST be a valid metadata URI.
    /// Emits a {ProfileUpdated} event.
    function setProfile(string calldata uri) external;

    /// @dev Clears the caller's profile pointer. Emits a {ProfileUpdated} event.
    function clearProfile() external;

    /// @dev Returns `account`'s profile pointer, or the empty string if unset.
    function profileURI(address account) external view returns (string memory);
}
