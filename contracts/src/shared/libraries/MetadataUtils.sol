// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title MetadataUtils
 * @notice Utility functions for metadata handling
 */
library MetadataUtils {
    /// @dev Returns whether `uri` starts with `https://`, `ipfs://`, `ar://`, `data:image/` or
    ///      `data:application/json`.
    ///
    ///      Note: Other `data:` types (`text/html`, `application/javascript`) are refused as stored-XSS
    ///      vectors, and `http://` as plaintext that browsers block as mixed content.
    function isValidURI(string memory uri) internal pure returns (bool) {
        bytes memory uriBytes = bytes(uri);
        if (uriBytes.length == 0) return false;

        // Content-addressed and hosted schemes.
        if (startsWith(uri, "https://") || startsWith(uri, "ipfs://") || startsWith(uri, "ar://")) {
            return true;
        }

        if (startsWith(uri, "data:image/") || startsWith(uri, "data:application/json")) {
            return true;
        }

        return false;
    }

    /// @dev Returns whether `str` starts with `prefix`.
    function startsWith(string memory str, string memory prefix) internal pure returns (bool) {
        bytes memory strBytes = bytes(str);
        bytes memory prefixBytes = bytes(prefix);

        if (prefixBytes.length > strBytes.length) {
            return false;
        }

        for (uint256 i = 0; i < prefixBytes.length; i++) {
            if (strBytes[i] != prefixBytes[i]) {
                return false;
            }
        }

        return true;
    }

    /// @dev Returns whether `name` is 1-64 bytes of `[0-9A-Za-z_-]`.
    ///
    ///      Note: Invariant with {toNameHash}: two admitted names hash alike only if they differ by ASCII
    ///      case. Widening this charset MUST extend {toNameHash} in the same change.
    function isValidName(string memory name) internal pure returns (bool) {
        bytes memory nameBytes = bytes(name);

        if (nameBytes.length == 0 || nameBytes.length > 64) {
            return false;
        }

        for (uint256 i = 0; i < nameBytes.length; i++) {
            bytes1 char = nameBytes[i];

            // Allow alphanumeric and hyphens/underscores
            if (!((char >= 0x30 && char <= 0x39) // 0-9
                        || (char >= 0x41 && char <= 0x5A) // A-Z
                        || (char >= 0x61 && char <= 0x7A) // a-z
                        || char == 0x2D // -
                        || char == 0x5F)) {
                // _
                return false;
            }
        }

        return true;
    }

    /// @dev Returns `keccak256` of `str` with ASCII `A-Z` folded to `a-z`, its only normalization. See
    ///      {isValidName} for the invariant the two keep.
    function toNameHash(string memory str) internal pure returns (bytes32) {
        bytes memory strBytes = bytes(str);
        bytes memory lowerBytes = new bytes(strBytes.length);

        for (uint256 i = 0; i < strBytes.length; i++) {
            bytes1 char = strBytes[i];
            if (char >= 0x41 && char <= 0x5A) {
                // Convert uppercase to lowercase
                lowerBytes[i] = bytes1(uint8(char) + 32);
            } else {
                lowerBytes[i] = char;
            }
        }

        return keccak256(lowerBytes);
    }
}

