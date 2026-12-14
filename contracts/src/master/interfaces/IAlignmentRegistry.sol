// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IAlignmentRegistry
/// @notice Interface of the registry of alignment targets, ambassadors, community payouts, acquisition
/// routes and reference price pools.
interface IAlignmentRegistry {
    struct AlignmentTarget {
        uint256 id;
        string title;
        string description;
        string metadataURI;
        uint256 approvedAt;
        bool active;
    }

    struct AlignmentAsset {
        address token;
        string symbol;
        string info;
        string metadataURI;
    }

    /// @dev Venue that an alignment target's token trades on. `NONE` = no route configured.
    enum Venue {
        NONE,
        UNI_V4,
        ZAMM
    }

    /// @dev Owner-curated acquisition route for a target's token. Only the venue's own fields are set
    /// (`UNI_V4`: `fee`, `tickSpacing`; `ZAMM`: `feeOrHook`); the rest MUST be zero.
    struct AcquireRoute {
        Venue venue;
        uint24 fee; // UNI_V4
        int24 tickSpacing; // UNI_V4
        uint256 feeOrHook; // ZAMM
    }

    /// @dev Owner-pinned reference pool whose TWAP is the vault price floor for a `(targetId, token)` pair,
    /// priced in ETH. `kind` selects the oracle read:
    /// - 0: a Uniswap V3 token/WETH pool, read with `observe`.
    /// - 1: a ZAMM pool (V0 or V1), named by its `ZAMMReferenceCheckpoint`; the ETH side is native ETH or WETH.
    /// - 2: a hookless V4 pool against another target's token. `pool` is the registry's `V4PriceCheckpoint`,
    ///   the pool and pair are in the {V4ReferenceLeg}, and the pair's kind-0 reference carries the price
    ///   to ETH. Pinned only through `setV4Reference`.
    struct ReferencePool {
        address pool; // kind 0: Uniswap V3 pool; kind 1: ZAMMReferenceCheckpoint; kind 2: the V4PriceCheckpoint
        uint8 kind; // 0 = Uniswap V3 observe(); 1 = ZAMM cumulative price via its checkpoint; 2 = V4 checkpoint
        // composed through a pair target.
        uint32 twapWindow; // seconds. 0 means "use the registry default" on input only: `setReferencePool`
        // resolves it and stores the window it proved the pool over, so a value read back is never 0.
    }

    /// @dev Input to `setV4Reference`: the hookless V4 pool pairing a token with `pairToken`, and the
    /// target `pairToken` is pinned under. The pool's currencies are the two tokens, sorted.
    struct V4Reference {
        address pairToken;
        uint256 pairTargetId;
        uint24 fee;
        int24 tickSpacing;
        uint32 twapWindow; // seconds; 0 means the registry default, resolved and stored
    }

    /// @dev What a kind-2 reference prices through: the V4 pool, and the pair whose own reference carries
    /// the price to ETH. Read live, so re-pinning the pair re-prices every token composed through it.
    struct V4ReferenceLeg {
        bytes32 poolId;
        address pairToken;
        uint256 pairTargetId;
    }

    // Events
    event AlignmentTargetRegistered(uint256 indexed targetId, string title);
    event AlignmentTargetDeactivated(uint256 indexed targetId);
    event AlignmentTargetUpdated(uint256 indexed targetId);
    event AmbassadorAdded(uint256 indexed targetId, address indexed ambassador);
    event AmbassadorRemoved(uint256 indexed targetId, address indexed ambassador);
    /// @dev A target's payout was pinned. Emitted once per target.
    event CommunityPayoutSet(uint256 indexed targetId, address indexed payout);
    /// @dev The address receiving a target's payout moved it onward, `from` to `to`.
    event CommunityPayoutRotated(uint256 indexed targetId, address indexed from, address indexed to);
    event AcquireRouteSet(uint256 indexed targetId, address indexed token, Venue venue);
    event ReferencePoolSet(uint256 indexed targetId, address indexed token, address pool, uint8 kind);
    event V4ReferenceSet(
        uint256 indexed targetId, address indexed token, bytes32 poolId, uint256 pairTargetId, address pairToken
    );

    // Alignment Target Functions
    function registerAlignmentTarget(
        string memory title,
        string memory description,
        string memory metadataURI,
        AlignmentAsset[] memory assets
    ) external returns (uint256);

    function getAlignmentTarget(uint256 targetId) external view returns (AlignmentTarget memory);

    function getAlignmentTargetAssets(uint256 targetId) external view returns (AlignmentAsset[] memory);

    function isAlignmentTargetActive(uint256 targetId) external view returns (bool);

    function deactivateAlignmentTarget(uint256 targetId) external;

    function updateAlignmentTarget(uint256 targetId, string memory description, string memory metadataURI) external;

    // Ambassador Functions
    function addAmbassador(uint256 targetId, address ambassador) external;
    function removeAmbassador(uint256 targetId, address ambassador) external;
    function getAmbassadors(uint256 targetId) external view returns (address[] memory);
    function isAmbassador(uint256 targetId, address account) external view returns (bool);
    function ambassadorCount(uint256 targetId) external view returns (uint256);

    // Token Lookup
    function isTokenInTarget(uint256 targetId, address token) external view returns (bool);

    // Community Payout — pinned once by the owner, moved thereafter only by the address receiving it
    function setCommunityPayout(uint256 targetId, address payout) external;
    function rotateCommunityPayout(uint256 targetId, address newPayout) external;
    function getCommunityPayout(uint256 targetId) external view returns (address);

    // Acquire Routing (owner-curated venue classification for a target's token)
    function setAcquireRoute(uint256 targetId, address token, AcquireRoute calldata route) external;
    function getAcquireRoute(uint256 targetId, address token) external view returns (AcquireRoute memory);

    // Reference Pool (owner-pinned deep price-authority pool for a target's token; anti-sandwich floor authority)
    function setReferencePool(uint256 targetId, address token, ReferencePool calldata ref) external;
    function getReferencePool(uint256 targetId, address token) external view returns (ReferencePool memory);
    function setV4Reference(uint256 targetId, address token, V4Reference calldata ref) external;
    function getV4ReferenceLeg(uint256 targetId, address token) external view returns (V4ReferenceLeg memory);
}
