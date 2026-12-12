// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// ── Standard instance type constants ──────────────────────────────────────────
// Used by instanceType() — the on-chain source of truth for instance type.

bytes32 constant TYPE_ERC404 = keccak256("erc404");
bytes32 constant TYPE_ERC1155 = keccak256("erc1155");
bytes32 constant TYPE_ERC721 = keccak256("erc721");

// ── Standard lifecycle state constants ────────────────────────────────────────
// Instance types SHOULD use these where they apply and MAY define other bytes32 states.

bytes32 constant STATE_NOT_STARTED = keccak256("not-started"); // Deployed, not open
bytes32 constant STATE_MINTING = keccak256("minting"); // Accepting mints / open editions
bytes32 constant STATE_BONDING = keccak256("bonding"); // Active bonding curve
bytes32 constant STATE_ACTIVE = keccak256("active"); // General "live" state
bytes32 constant STATE_GRADUATED = keccak256("graduated"); // Bonding complete, LP deployed
bytes32 constant STATE_PAUSED = keccak256("paused"); // Suspended
bytes32 constant STATE_ENDED = keccak256("ended"); // Permanently closed

/**
 * @title IInstanceLifecycle
 * @notice Standard lifecycle surface that every MS2 instance type (ERC404, ERC1155, ERC721) MUST implement.
 * @dev Note:
 *      - `MasterRegistryV1.registerInstance` calls {instanceType} and reverts on failure or a zero type,
 *        which makes it the compliance gate.
 *      - No on-chain storage tracks lifecycle: an indexer finds instances through
 *        `MasterRegistryV1.CreatorInstanceAdded` and replays {StateChanged} from each deploy block.
 *      - Any bytes32 is a valid state, so indexers MUST handle states outside the STATE_* set.
 */
interface IInstanceLifecycle {
    /// @dev Returns the instance's type identifier: a TYPE_* constant or a custom nonzero bytes32.
    ///      MUST be a pure function returning a compile-time constant.
    function instanceType() external pure returns (bytes32);

    /// @dev Emitted when the instance enters lifecycle state `newState`, a STATE_* constant where one applies.
    event StateChanged(bytes32 indexed newState);
}
