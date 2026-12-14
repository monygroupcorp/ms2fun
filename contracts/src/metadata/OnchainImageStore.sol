// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { SSTORE2 } from "solady/utils/SSTORE2.sol";
import { Base64 } from "solady/utils/Base64.sol";

/// @title OnchainImageStore
/// @notice Permanent, permissionless on-chain image storage via SSTORE2.
///
/// @dev Note:
/// - SSTORE2 writes the raw bytes as a contract's runtime code (~200 gas/byte vs ~690 for `SSTORE`),
///   and base64 is applied only on read, inside a `view`.
/// - Every `store` is irreversible. The pointer is never destroyed (post EIP-6780 `SELFDESTRUCT`
///   cannot clear it), and there is no owner, admin, upgrade path or pause. An unwanted image is
///   suppressed by a client-side denylist keyed on the content hash.
/// - The MIME allowlist is a security control: `dataUri` output is rendered directly, so only inert
///   raster image types are accepted, never `text/html` or other active content.
contract OnchainImageStore {
    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @dev Maximum accepted blob length in bytes, the EIP-170 code-size cap.
    ///
    /// Note: SSTORE2 prefixes a STOP byte, so a 24,576-byte blob passes this check but its deployment
    /// reverts `DeploymentFailed`. The longest blob that round-trips is 24,575 bytes.
    uint256 internal constant MAX_BLOB_BYTES = 24_576;

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    /// @dev Content-address index: `keccak256(data) => SSTORE2 pointer`, for dedup.
    mapping(bytes32 => address) public pointerOf;

    /// @dev The mime type recorded for a pointer at first store.
    mapping(address => string) public mimeOf;

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    /// @dev Emitted on the first store of `contentHash` (the denylist key) only. `uploader` is recorded
    /// for attribution and grants no rights.
    event BlobStored(bytes32 indexed contentHash, address indexed pointer, uint256 size, address indexed uploader);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    /// @dev Thrown when `data.length == 0`.
    error EmptyBlob();

    /// @dev Thrown when `data.length > MAX_BLOB_BYTES`.
    error BlobTooLarge();

    /// @dev Thrown when `mime` is not in the raster-image allowlist.
    error MimeNotAllowed();

    /// @dev Thrown when `dataUri` is queried for a pointer that was never stored here.
    error UnknownPointer();

    /*//////////////////////////////////////////////////////////////
                                  WRITE
    //////////////////////////////////////////////////////////////*/

    /// @dev Permissionlessly and permanently stores `data` under `keccak256(data)` and returns its
    /// pointer. `mime` MUST be `image/webp`, `image/png`, `image/jpeg` or `image/gif`. Reverts
    /// {EmptyBlob}, {BlobTooLarge} or {MimeNotAllowed}. Emits {BlobStored}.
    ///
    /// Note: Repeat bytes return the existing pointer with no write and no event, and the first store's
    /// mime stands.
    function store(bytes calldata data, string calldata mime) external returns (address pointer) {
        if (data.length == 0) revert EmptyBlob();
        if (data.length > MAX_BLOB_BYTES) revert BlobTooLarge();
        if (!_isAllowedMime(mime)) revert MimeNotAllowed();

        bytes32 contentHash = keccak256(data);
        pointer = pointerOf[contentHash];
        if (pointer != address(0)) return pointer; // dedup hit: no new write, no event

        pointer = SSTORE2.write(data);
        pointerOf[contentHash] = pointer;
        mimeOf[pointer] = mime;
        emit BlobStored(contentHash, pointer, data.length, msg.sender);
    }

    /*//////////////////////////////////////////////////////////////
                                  READ
    //////////////////////////////////////////////////////////////*/

    /// @dev Returns the raw bytes stored at `pointer`.
    function read(address pointer) external view returns (bytes memory) {
        return SSTORE2.read(pointer);
    }

    /// @dev Returns a `data:<mime>;base64,<...>` URI for the image at `pointer`. Reverts
    /// {UnknownPointer} for a pointer never stored here, so a URI is only emitted with an allowlisted
    /// mime.
    function dataUri(address pointer) external view returns (string memory) {
        string memory mime = mimeOf[pointer];
        if (bytes(mime).length == 0) revert UnknownPointer();
        return string.concat("data:", mime, ";base64,", Base64.encode(SSTORE2.read(pointer)));
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Returns whether `mime` is in the raster-image allowlist.
    function _isAllowedMime(string calldata mime) internal pure returns (bool) {
        bytes32 h = keccak256(bytes(mime));
        return h == keccak256("image/webp") || h == keccak256("image/png") || h == keccak256("image/jpeg")
            || h == keccak256("image/gif");
    }
}
