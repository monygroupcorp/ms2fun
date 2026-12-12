// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "solady/auth/Ownable.sol";
import { IMetadataResolver } from "./IMetadataResolver.sol";
import { SafeResolverLib } from "./SafeResolverLib.sol";
import { IMasterRegistry } from "../master/interfaces/IMasterRegistry.sol";
import { IComponentRegistry } from "../registry/interfaces/IComponentRegistry.sol";
import { FeatureUtils } from "../master/libraries/FeatureUtils.sol";

/// @title MetadataResolverRouter
/// @notice Composes an ordered list of child metadata resolvers behind one `IMetadataResolver`
///         pointer; `resolve` returns the first non-empty child result.
/// @dev Note:
///      - Singleton keyed by instance; holds no custody.
///      - Only the factory that registered an instance can seal its resolver list, once, which blocks a
///        front-run of the seal on deterministic CREATE3 addresses.
///      - Invariant: every sealed child is a ComponentRegistry-approved resolver-family component.
///      - The owner can only `setMetadataURI`; it touches no per-instance state.
contract MetadataResolverRouter is IMetadataResolver, Ownable {
    error NotRegisteredFactory();
    error AlreadySealed();
    error InvalidAddress();
    error UnapprovedResolver(); // a child is not an approved resolver-family component

    IMasterRegistry public immutable masterRegistry;

    mapping(address => address[]) public resolvers; // per instance, ordered by precedence
    mapping(address => bool) public sealed_; // per instance, set-once

    string private _metadataURI;

    event ResolversSealed(address indexed instance, address[] resolvers);

    constructor(address _masterRegistry) {
        if (_masterRegistry == address(0)) revert InvalidAddress();
        masterRegistry = IMasterRegistry(_masterRegistry);
        _initializeOwner(msg.sender);
    }

    /// @notice Wire the ordered child-resolver list for `inst`. Only its registering factory, once.
    /// @dev Reverts {UnapprovedResolver} if any child is not an approved resolver-family component.
    ///      Emits {ResolversSealed}.
    function initResolvers(address inst, address[] calldata rs) external {
        if (masterRegistry.getInstanceInfo(inst).factory != msg.sender) revert NotRegisteredFactory();
        if (sealed_[inst]) revert AlreadySealed();
        // Checked here, so a factory that skips its own pre-check cannot seal a child that returns
        // attacker-chosen strings.
        IComponentRegistry cr = masterRegistry.componentRegistry();
        uint256 len = rs.length;
        for (uint256 i; i < len; ++i) {
            if (!_isApprovedResolverFamily(cr, rs[i])) revert UnapprovedResolver();
        }
        resolvers[inst] = rs;
        sealed_[inst] = true;
        emit ResolversSealed(inst, rs);
    }

    /// @dev Returns whether `component` is approved under the RESOLVER, OVERLAY or TIER tag, the same
    ///      family `ERC404Factory._isApprovedResolverFamily` accepts.
    function _isApprovedResolverFamily(IComponentRegistry cr, address component) private view returns (bool) {
        return cr.isApprovedForTag(component, FeatureUtils.RESOLVER)
            || cr.isApprovedForTag(component, FeatureUtils.OVERLAY) || cr.isApprovedForTag(component, FeatureUtils.TIER);
    }

    /// @inheritdoc IMetadataResolver
    function resolve(address inst, uint256 id, address holder) external view override returns (string memory) {
        address[] storage rs = resolvers[inst];
        uint256 len = rs.length;
        for (uint256 i; i < len; ++i) {
            // A reverting, gas-bombing, undecodable or code-less child reads as `""` and falls through.
            (, string memory u) = SafeResolverLib.tryResolve(rs[i], inst, id, holder);
            if (bytes(u).length != 0) return u; // first non-empty wins
        }
        return ""; // → instance falls back to base
    }

    /// @notice Number of child resolvers wired for `inst` (frontend/indexer helper).
    function resolverCount(address inst) external view returns (uint256) {
        return resolvers[inst].length;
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
