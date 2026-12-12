// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IGatingModule } from "./IGatingModule.sol";
import { IMerkleGatingModule, MerkleConfig } from "./IMerkleGatingModule.sol";
import { IMasterRegistry } from "../master/interfaces/IMasterRegistry.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { MerkleProofLib } from "solady/utils/MerkleProofLib.sol";

/// @title MerkleGatingModule
/// @notice Singleton gating module for per-edition, quantity-capped merkle allowlists, keyed by the
/// calling instance (`msg.sender`) and then by edition id (ERC404 forwards 0).
///
/// @dev Note:
/// - Leaf: `keccak256(bytes.concat(keccak256(abi.encode(user, maxQty))))`, matching
///   `app/src/lib/merkle.ts`. Internal nodes are Solady's sorted-pair keccak (`MerkleProofLib`).
/// - Each edition has one root per tier, each with an absolute open time. A user's claims across all
///   tiers of an edition are capped at the `maxQty` they prove; a new root with a higher `maxQty`
///   lets them claim the difference.
contract MerkleGatingModule is IGatingModule, IMerkleGatingModule, Ownable {
    // ── Errors ─────────────────────────────────────────────────────────────────

    error LengthMismatch();
    error EmptyRootSet();
    error ZeroRoot();
    error InvalidTier();
    error TierNotOpen();
    error InvalidProof();
    error QtyCapExceeded();

    // ── Immutables ─────────────────────────────────────────────────────────────

    IMasterRegistry public immutable masterRegistry;

    // ── Metadata ───────────────────────────────────────────────────────────────

    string private _metadataURI;

    constructor(address _masterRegistry) {
        masterRegistry = IMasterRegistry(_masterRegistry);
        _initializeOwner(msg.sender);
    }

    // ── State (keyed by instance = msg.sender) ─────────────────────────────────

    /// @dev True once `instance` has configured its first edition; from then on only its owner configures.
    mapping(address instance => bool) public configured;
    /// @dev One merkle root per tier, per edition.
    mapping(address instance => mapping(uint256 editionId => bytes32[])) private _roots;
    /// @dev Absolute unix open timestamp per tier, per edition, parallel to `_roots`.
    mapping(address instance => mapping(uint256 editionId => uint256[])) private _tierOpenTimes;
    /// @dev Cumulative claimed amount per (instance, edition, user), across all tiers of that edition.
    mapping(address instance => mapping(uint256 editionId => mapping(address user => uint256))) public claimed;

    // ── Configuration ──────────────────────────────────────────────────────────

    /// @dev Sets the tier roots and open times of `config.editionId` for `instance`. The first call may
    /// come from the factory that registered `instance` or from its owner; every later one only from the
    /// owner. Reverts on a length mismatch, an empty root set or a zero root.
    function configureFor(address instance, MerkleConfig calldata config) external override {
        if (!configured[instance]) {
            if (
                masterRegistry.getInstanceInfo(instance).factory != msg.sender
                    && msg.sender != Ownable(instance).owner()
            ) {
                revert Unauthorized();
            }
        } else {
            if (msg.sender != Ownable(instance).owner()) revert Unauthorized();
        }

        if (config.roots.length != config.tierOpenTimes.length) revert LengthMismatch();
        if (config.roots.length == 0) revert EmptyRootSet();
        for (uint256 i = 0; i < config.roots.length; i++) {
            if (config.roots[i] == bytes32(0)) revert ZeroRoot();
        }

        configured[instance] = true;
        _roots[instance][config.editionId] = config.roots;
        _tierOpenTimes[instance][config.editionId] = config.tierOpenTimes;
    }

    // ── IGatingModule ──────────────────────────────────────────────────────────

    /// @dev Allows `user` to mint `amount` of `editionId` for the calling instance if `data`, an
    /// `abi.encode(tierId, maxQty, proof)`, proves `(user, maxQty)` in an open tier and the claim stays
    /// within `maxQty`. Never permanent. The interface's `openTime` is unused; tiers carry their own.
    // slither-disable-next-line timestamp
    function canMint(address user, uint256 editionId, uint256 amount, uint256, bytes calldata data)
        external
        override
        returns (bool allowed, bool permanent)
    {
        (uint256 tierId, uint256 maxQty, bytes32[] memory proof) = abi.decode(data, (uint256, uint256, bytes32[]));

        bytes32[] storage editionRoots = _roots[msg.sender][editionId];
        if (tierId >= editionRoots.length) revert InvalidTier();
        if (block.timestamp < _tierOpenTimes[msg.sender][editionId][tierId]) revert TierNotOpen();

        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(user, maxQty))));
        if (!MerkleProofLib.verify(proof, editionRoots[tierId], leaf)) revert InvalidProof();

        if (claimed[msg.sender][editionId][user] + amount > maxQty) revert QtyCapExceeded();

        allowed = true;
        permanent = false; // never self-deactivates — allowlist stays enforced
    }

    /// @dev Adds `amount` to `user`'s cumulative claim on `editionId` of the calling instance.
    function onMint(address user, uint256 editionId, uint256 amount) external override {
        claimed[msg.sender][editionId][user] += amount;
    }

    // ── Views ──────────────────────────────────────────────────────────────────

    function getRoots(address instance, uint256 editionId) external view returns (bytes32[] memory) {
        return _roots[instance][editionId];
    }

    function getTierOpenTimes(address instance, uint256 editionId) external view returns (uint256[] memory) {
        return _tierOpenTimes[instance][editionId];
    }

    // ── IComponentModule ───────────────────────────────────────────────────────

    function metadataURI() external view override returns (string memory) {
        return _metadataURI;
    }

    function setMetadataURI(string calldata uri) external override onlyOwner {
        _metadataURI = uri;
        emit MetadataURIUpdated(uri);
    }
}
