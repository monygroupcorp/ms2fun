// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "solady/auth/Ownable.sol";
import { LibString } from "solady/utils/LibString.sol";
import { IMetadataResolver } from "./IMetadataResolver.sol";
import { IMasterRegistry } from "../master/interfaces/IMasterRegistry.sol";

/// @title TokenTierBandResolver
/// @notice Static band-to-art metadata resolver for Token Tiers: an id in band N always shows band N's
///         art, whatever the holder's balance.
/// @dev Note:
///      - Singleton keyed by instance. Only the factory that registered an instance can seal its band
///        table, once, via `initBands`; it is then frozen, since mutable rarity is a rug vector.
///      - Band ids sit above the instance's DN404 `idLimit`, so ordinary buys never mint them; that is
///        the instance's rule, not enforced here.
///      - Holds no tier weights; the coin accounting lives on the instance.
contract TokenTierBandResolver is IMetadataResolver, Ownable {
    error NotRegisteredFactory();
    error AlreadySealed();
    error InvalidAddress();
    error InvalidRange(); // idEnd < idStart
    error RangesNotAscending(); // ranges must be strictly ascending and non-overlapping

    struct Band {
        uint256 idStart; // inclusive
        uint256 idEnd; // inclusive
        string baseURI; // band art base; resolves baseURI + id ("" => fall through to collection base)
    }

    IMasterRegistry public immutable masterRegistry;

    mapping(address => Band[]) public bands; // non-overlapping ascending ranges; order = precedence
    mapping(address => bool) public sealed_; // per instance, set-once

    string private _metadataURI;

    event BandsSealed(address indexed instance, uint256 count);

    constructor(address _masterRegistry) {
        if (_masterRegistry == address(0)) revert InvalidAddress();
        masterRegistry = IMasterRegistry(_masterRegistry);
        _initializeOwner(msg.sender);
    }

    /// @notice Wire and freeze the band table for `inst`. Only its registering factory, once.
    /// @dev Reverts {InvalidRange} or {RangesNotAscending} unless each range is non-empty and starts
    ///      past the previous one's end. Emits {BandsSealed}.
    function initBands(address inst, Band[] calldata bs) external {
        if (masterRegistry.getInstanceInfo(inst).factory != msg.sender) revert NotRegisteredFactory();
        if (sealed_[inst]) revert AlreadySealed();

        uint256 len = bs.length;
        for (uint256 i; i < len; ++i) {
            if (bs[i].idEnd < bs[i].idStart) revert InvalidRange();
            if (i > 0 && bs[i].idStart <= bs[i - 1].idEnd) revert RangesNotAscending();
            bands[inst].push(bs[i]);
        }
        sealed_[inst] = true;
        emit BandsSealed(inst, len);
    }

    /// @inheritdoc IMetadataResolver
    /// @dev `holder` is ignored: band art is a property of the id, so the same id serves the same URI at
    ///      any balance.
    function resolve(
        address inst,
        uint256 id,
        address /*holder*/
    )
        external
        view
        override
        returns (string memory)
    {
        (bool found, Band memory b) = _bandForId(inst, id);
        if (!found) return ""; // common id → collection base
        // Blank band baseURI falls through to collection base; otherwise string.concat("", id) would
        // serve a bare "123", which is not a URI.
        if (bytes(b.baseURI).length == 0) return "";
        return string.concat(b.baseURI, LibString.toString(id));
    }

    /// @notice Number of bands configured for `inst`.
    function bandCount(address inst) external view returns (uint256) {
        return bands[inst].length;
    }

    // ── Internal ────────────────────────────────────────────────────────────────

    /// @dev Explicit (found, Band) with no idEnd==0 sentinel. O(bands).
    function _bandForId(address inst, uint256 id) internal view returns (bool, Band memory) {
        Band[] storage bs = bands[inst];
        uint256 len = bs.length;
        for (uint256 i; i < len; ++i) {
            if (id >= bs[i].idStart && id <= bs[i].idEnd) {
                return (true, bs[i]);
            }
        }
        Band memory none;
        return (false, none);
    }

    // ── IComponentModule self-description (wizard) ──────────────────────────────

    function metadataURI() external view override returns (string memory) {
        return _metadataURI;
    }

    function setMetadataURI(string calldata uri) external override onlyOwner {
        _metadataURI = uri;
        emit MetadataURIUpdated(uri);
    }
}
