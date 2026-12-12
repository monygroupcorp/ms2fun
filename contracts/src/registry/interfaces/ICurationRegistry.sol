// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ICurationRegistry
/// @notice Curations: named, published sets of collections and pieces, assembled by anyone.
///
/// @dev Note:
/// - A curation mints nothing. The chain stores its curator, last-write time, whether it is on view,
///   and one pointer at the JSON carrying its name, note and set.
interface ICurationRegistry {
    /// @dev One curation's record. `curator` never changes. `updatedAt` is the last write, in Unix
    ///      seconds, read only off chain. A `retired` curation keeps its record and id. `uri` points at
    ///      the curation JSON (see {MetadataUtils.isValidURI} for the accepted schemes).
    struct Curation {
        address curator;
        uint64 updatedAt;
        bool retired;
        string uri;
    }

    /// @dev Emitted when a curation is first published. `id` is dense and 1-based.
    event CurationCreated(uint256 indexed id, address indexed curator, string uri);

    /// @dev Emitted on every pointer change, naming the `editor`, curator or collaborator.
    event CurationUpdated(uint256 indexed id, address indexed editor, string uri);

    /// @dev Emitted when the curator takes a curation off view (`retired`) or puts it back.
    event CurationRetired(uint256 indexed id, bool retired);

    /// @dev Emitted when the curator grants or revokes another address's edit rights.
    event CurationCollaboratorSet(uint256 indexed id, address indexed collaborator, bool allowed);

    /// @dev Publishes a curation at `uri` with the caller as curator. Open to any address. Returns its id.
    function createCuration(string calldata uri) external returns (uint256 id);

    /// @dev Repoints curation `id` to `uri`. Curator or collaborator only.
    function setCurationURI(uint256 id, string calldata uri) external;

    /// @dev Takes curation `id` off view, or puts it back. Curator only.
    function setRetired(uint256 id, bool retired) external;

    /// @dev Grants or revokes `collaborator`'s right to edit curation `id`. Curator only.
    function setCollaborator(uint256 id, address collaborator, bool allowed) external;

    /// @dev Returns how many curations have been published; ids run `1..totalCurations()`.
    function totalCurations() external view returns (uint256);

    /// @dev Returns curation `id`'s record. Reverts on an id never published.
    function getCuration(uint256 id) external view returns (Curation memory);

    /// @dev Returns the records for `ids`, in order. Reverts on any unknown id.
    function getCurations(uint256[] calldata ids) external view returns (Curation[] memory);

    /// @dev Returns every id `curator` published, oldest first, retired ones included. Unbounded; an
    ///      off-chain read.
    function curationIdsOf(address curator) external view returns (uint256[] memory);

    /// @dev Returns whether `who` may repoint curation `id`: its curator, or a collaborator on it.
    function canEdit(uint256 id, address who) external view returns (bool);

    /// @dev Returns up to `limit` on-view curations, newest first, skipping `offset` on-view ones.
    function latestCurations(uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory ids, Curation[] memory curations);
}
