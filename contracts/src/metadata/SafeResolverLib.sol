// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IMetadataResolver } from "./IMetadataResolver.sol";

/// @title SafeResolverLib
/// @notice Calls a wired metadata resolver so that no answer it gives can brick `tokenURI`.
///
/// @dev Note:
/// - A revert, a gas bomb, an empty reply (a code-less resolver) and ABI-undecodable bytes all
///   return `ok == false`. A plain `try` misses the last, since a reply decode failure escapes `catch`.
/// - No gas cap: a gas-bomb resolver exhausts the child, and the caller survives on EIP-150's 1/64.
/// - `tryResolve` is `public`, so callers `delegatecall` the linked library; inlined, it pushes
///   `ERC404BondingInstance` past EIP-170. It is `view`, so the delegatecall is safe under a staticcall.
library SafeResolverLib {
    /// @dev Calls `resolver.resolve(inst, id, holder)`. Returns `ok` true and the decoded `aug` only when
    /// the call succeeds and returns a well-framed ABI `string`; otherwise false and `""`.
    function tryResolve(address resolver, address inst, uint256 id, address holder)
        public
        view
        returns (bool ok, string memory aug)
    {
        (bool success, bytes memory ret) =
            resolver.staticcall(abi.encodeCall(IMetadataResolver.resolve, (inst, id, holder)));
        // Guard the framing before decoding so `abi.decode` cannot revert on malformed bytes.
        if (success && _isDecodableString(ret)) {
            aug = abi.decode(ret, (string));
            ok = true;
        }
        // else: ok == false, aug == "" (revert / gas-bomb / malformed / code-less all land here).
    }

    /// @dev Returns whether `ret` is the ABI encoding of one `string`: an offset word of 0x20, a length
    /// word `len`, and `len` payload bytes within `ret`.
    function _isDecodableString(bytes memory ret) private pure returns (bool) {
        if (ret.length < 64) return false; // need at least the offset + length head
        uint256 offset;
        uint256 len;
        assembly {
            offset := mload(add(ret, 0x20)) // first word: offset to the string
            len := mload(add(ret, 0x40)) // second word: string byte-length
        }
        if (offset != 0x20) return false; // canonical single-string encoding only
        return len <= ret.length - 64; // payload must fit after the 64-byte head (no overrun)
    }
}
