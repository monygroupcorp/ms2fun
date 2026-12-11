// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title IAlignmentRegistry
 * @notice Interface for the Alignment Registry — manages alignment targets and ambassadors
 */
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

    /// @notice Venue that an alignment target's token trades on. `NONE` = no route configured.
    enum Venue {
        NONE,
        UNI_V4,
        ZAMM
    }

    /// @notice Compact, owner-curated acquisition route for a target's token.
    /// @dev Only the fields a given venue's typed swap leg consumes are populated; all others must be zero.
    ///      - UNI_V4  uses {fee, tickSpacing}
    ///      - ZAMM    uses {feeOrHook}
    struct AcquireRoute {
        Venue venue;
        uint24 fee; // UNI_V4
        int24 tickSpacing; // UNI_V4
        uint256 feeOrHook; // ZAMM
    }

    /// @notice Owner-pinned deep reference pool whose TWAP is the price authority for a `(targetId, token)` pair.
    /// @dev The anti-sandwich vault floor reads this pool's own on-chain oracle TWAP, which an attacker
    ///      cannot move intra-transaction. The other side of the pair is always ETH, the injected WETH or native ETH (the floor
    ///      denominates in ETH), enforced by the setter. `kind` selects the venue's oracle read.
    ///      - kind 0: a Uniswap V3 token/WETH pool; TWAP via `IUniswapV3Pool.observe`.
    ///      - kind 1: a ZAMM pool (V0 or V1, the token as its own ERC-20 or as a Coins entry), named by its
    ///        `ZAMMReferenceCheckpoint`; TWAP over ZAMM's cumulative price against a checkpointed value at
    ///        least the window old. The ETH side is native ETH or WETH.
    ///      - kind 2: a hookless Uniswap V4 pool pairing the token with ANOTHER target's token. `pool` is
    ///        the registry's `V4PriceCheckpoint`, the TWAP is that contract's record of the pool, and the
    ///        price reaches ETH through the pair token's own kind-0 reference. The pool and the pair are in
    ///        the {V4ReferenceLeg} beside it. Pinned only through `setV4Reference`.
    ///      `kind` is a field so another oracle family can be added without migrating stored routes or the
    ///      setter's ABI.
    struct ReferencePool {
        address pool; // kind 0: Uniswap V3 pool; kind 1: ZAMMReferenceCheckpoint; kind 2: the V4PriceCheckpoint
        uint8 kind; // 0 = Uniswap V3 observe(); 1 = ZAMM cumulative price via its checkpoint; 2 = V4 checkpoint
        // composed through a pair target.
        uint32 twapWindow; // seconds. 0 means "use the registry default" on input only: `setReferencePool`
        // resolves it and stores the window it proved the pool over, so a value read back is never 0.
    }

    /// @notice Input to `setV4Reference`: the hookless V4 pool pairing a token with `pairToken`, and the
    ///         target `pairToken` is pinned under. The pool's currencies are the two tokens, sorted.
    struct V4Reference {
        address pairToken;
        uint256 pairTargetId;
        uint24 fee;
        int24 tickSpacing;
        uint32 twapWindow; // seconds; 0 means the registry default, resolved and stored
    }

    /// @notice What a kind-2 reference prices through: the V4 pool, and the pair whose own reference carries
    ///         the price to ETH. Read live, so re-pinning the pair re-prices every token composed through it.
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
    /// @notice A target's payout was pinned for the first time. Write-once: there is no second `Set`.
    event CommunityPayoutSet(uint256 indexed targetId, address indexed payout);
    /// @notice The address receiving a target's payout moved it onward itself. The only way a pinned
    ///         payout ever changes, and it carries `from` so indexers can follow a community's chain.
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
