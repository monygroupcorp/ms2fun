// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { MetadataUtils } from "../shared/libraries/MetadataUtils.sol";
import { IProfileRegistry } from "./interfaces/IProfileRegistry.sol";

/**
 * @title ProfileRegistry
 * @notice Minimal, ownerless, non-upgradeable account profile registry.
 * @dev Note:
 *      - Each address sets one `profileURI` pointing at its profile JSON; the content lives off-chain.
 *      - No owner, upgrade path or curation: every write touches only `msg.sender`'s own entry.
 */
contract ProfileRegistry is IProfileRegistry {
    // ============ Custom Errors ============

    error InvalidURI();

    // ============ State Variables ============

    mapping(address => string) private _profileURI;

    // `ProfileUpdated(address indexed account, string uri)` is declared in IProfileRegistry.

    // ============ Write Functions ============

    /// @inheritdoc IProfileRegistry
    function setProfile(string calldata uri) external {
        if (!MetadataUtils.isValidURI(uri)) revert InvalidURI();
        _profileURI[msg.sender] = uri;
        emit ProfileUpdated(msg.sender, uri);
    }

    /// @inheritdoc IProfileRegistry
    function clearProfile() external {
        delete _profileURI[msg.sender];
        emit ProfileUpdated(msg.sender, "");
    }

    // ============ Read Functions ============

    /// @inheritdoc IProfileRegistry
    function profileURI(address account) external view returns (string memory) {
        return _profileURI[account];
    }
}
