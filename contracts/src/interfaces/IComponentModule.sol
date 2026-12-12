// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Common interface for all owner-approved component modules registered in ComponentRegistry.
///         Provides self-describing metadata so frontends can render component information
///         without hardcoding it — the module creator owns and maintains their own metadata.
interface IComponentModule {
    event MetadataURIUpdated(string newURI);

    /// @notice Returns a `data:application/json,...` or `ipfs://...` URI to the module's JSON metadata, or ""
    ///         when unset, in which case frontends fall back to `componentName`.
    /// @dev Schema, every field optional: `{ "name": string, "subtitle": string, "description": string,
    ///      "badge": string|null, "configType": string|null }`. A known `configType` ("password-tier-gating",
    ///      "merkle-allowlist-gating") makes the creation wizard render that config form; an absent, null or
    ///      unknown one means no form, and the wizard auto-advances on selection.
    function metadataURI() external view returns (string memory);

    /// @notice Update the metadata URI. Callable only by the module owner.
    function setMetadataURI(string calldata uri) external;
}
