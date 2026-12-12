// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { SafeOwnableUUPS } from "../shared/SafeOwnableUUPS.sol";
import { IAlignmentRegistry } from "./interfaces/IAlignmentRegistry.sol";
import { MetadataUtils } from "../shared/libraries/MetadataUtils.sol";
import { IV4PriceCheckpoint } from "../interfaces/IV4PriceCheckpoint.sol";

/// @notice Minimal Uniswap V3 pool surface the reference-pool setter probes.
interface IUniswapV3Pool {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
    function token0() external view returns (address);
    function token1() external view returns (address);
    /// @dev Untrusted when read from a candidate: only a lookup key into the canonical factory.
    function fee() external view returns (uint24);
}

/// @notice The canonical Uniswap V3 factory surface, used to prove a candidate pool's provenance.
interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @notice The `ZAMMReferenceCheckpoint` factory surface, used to prove a kind-1 candidate's provenance.
interface IZAMMReferenceCheckpointFactory {
    function isCheckpoint(address checkpoint) external view returns (bool);
}

/// @notice The checkpoint surface the kind-1 probe reads, trusted once the factory has named it.
interface IZAMMReferenceCheckpoint {
    function token() external view returns (address);
    function MAX_WINDOW() external view returns (uint32);
    function currentCumulative() external view returns (uint256 cumulative, uint32 timestamp);
}

/// @title AlignmentRegistryV1
/// @notice Registry of alignment targets, their ambassadors, community payouts, acquisition routes and
/// reference price pools.
///
/// @dev Note:
/// - UUPS upgradeable; the owner is the protocol Safe/Timelock. Storage is append-only.
/// - Ambassadors may edit only their target's description and metadata URI. Payout, route and
///   reference-pool setters are owner only.
/// - A community payout is pinned once by the owner and moved thereafter only by the address holding
///   it ({rotateCommunityPayout}). The owner can still reach it by upgrading this contract, or through
///   `MasterRegistryV1.setAlignmentRegistry` for vaults that resolve the registry live.
/// - De-curation ({deactivateAlignmentTarget}) is one-way and does not block payout setting or rotation.
contract AlignmentRegistryV1 is SafeOwnableUUPS, IAlignmentRegistry {
    // ── Custom Errors ──
    error InvalidAddress();
    error InvalidTitle();
    error NoAssets();
    error TargetNotFound();
    error AmbassadorAlreadyAssigned();
    error NotAmbassador();
    error TokenNotInTarget();
    error InvalidRoute();
    error InvalidReferenceKind();
    error ReferencePoolUnusable();
    error ReferencePoolTokenMismatch();
    /// @dev The candidate is shaped like a pool but the canonical factory does not name it.
    error ReferencePoolNotCanonical();
    /// @dev No canonical factory is configured for this reference kind on this deployment.
    error ReferenceKindUnavailable();
    error ReferenceTwapWindowTooShort(uint32 window, uint32 minimum);
    /// @dev A kind-2 reference's pair token has no kind-0 reference of its own to carry the price to ETH.
    error ReferencePairUnpinned();
    /// @dev A kind-1 window is longer than the checkpoint keeps history for.
    error ReferenceTwapWindowTooLong(uint32 window, uint32 maximum);
    error InvalidMetadataURI();
    error CommunityPayoutAlreadySet();
    error CommunityPayoutNotSet();

    // ── Events ──
    /// @dev A caller asked the protocol to deploy a curated vault for `token` under `targetId`.
    /// Informational only: it grants no authority and creates no vault.
    event VaultRequested(uint256 indexed targetId, address indexed token, address indexed requester);

    /// @dev Default TWAP window (seconds) used when a `ReferencePool.twapWindow` is left at 0.
    uint32 internal constant DEFAULT_TWAP_WINDOW = 1800;

    /// @dev Shortest TWAP window a reference pool may be pinned over, in seconds.
    ///
    /// Note: The window is what makes the floor unmovable within one transaction; a one-block window is a
    /// spot read. 300 seconds spans ~25 mainnet blocks, each of which an attacker holding the price must
    /// pay arbitrage on. Pool depth is the owner's judgement, not checked here.
    uint32 internal constant MIN_TWAP_WINDOW = 300;

    /// @dev Kind of a reference priced from a Uniswap V3 token/WETH pool's own oracle.
    uint8 internal constant V3_REFERENCE = 0;
    /// @dev Kind of a reference priced from a ZAMM pool's cumulative price through its `ZAMMReferenceCheckpoint`.
    uint8 internal constant ZAMM_REFERENCE = 1;
    /// @dev Kind of a reference priced from a hookless V4 pool against another target's token: the pool's
    /// time-weighted price from `v4Checkpoint`, times the pair token's own V3 reference.
    uint8 internal constant V4_REFERENCE = 2;

    /// @dev Canonical WETH, the counter-asset of every kind-0 reference pool, since the floor denominates in ETH.
    address public immutable weth;

    /// @dev Canonical Uniswap V3 factory, which must name a kind-0 reference pool. `address(0)` disables kind 0.
    address public immutable v3Factory;

    /// @dev Factory of the ZAMM price checkpoints, which must have deployed a kind-1 reference's checkpoint.
    /// `address(0)` disables kind 1.
    address public immutable zammCheckpointFactory;

    /// @dev The `V4PriceCheckpoint` every kind-2 reference reads; trusted, since it fixes which PoolManager
    /// a pool id is read from. `address(0)` disables kind 2.
    address public immutable v4Checkpoint;

    // ── State ──
    bool private _initialized;
    uint256 public nextAlignmentTargetId;
    mapping(uint256 => AlignmentTarget) public alignmentTargets;
    mapping(uint256 => AlignmentAsset[]) internal alignmentTargetAssets;
    mapping(uint256 => address[]) public alignmentTargetAmbassadors;
    mapping(uint256 => mapping(address => bool)) internal _isAmbassador;
    mapping(address => uint256[]) public tokenToTargetIds;
    mapping(uint256 => address) public communityPayout;

    // ── Appended storage ──
    // Layout pinned by AlignmentRegistryUpgrade.t.sol.
    mapping(uint256 => mapping(address => AcquireRoute)) internal acquireRoutes;

    // Appended after `acquireRoutes`; layout pinned by AlignmentRegistryReferencePoolUpgrade.t.sol.
    mapping(uint256 => mapping(address => ReferencePool)) internal referencePools;

    // Appended after `referencePools`. Set beside a kind-2 reference, cleared when a kind-0 or kind-1 one replaces it.
    mapping(uint256 => mapping(address => V4ReferenceLeg)) internal v4ReferenceLegs;

    /// @dev Sets the four immutables, which live in the implementation's bytecode and occupy no proxy slot.
    constructor(address _weth, address _v3Factory, address _zammCheckpointFactory, address _v4Checkpoint) {
        weth = _weth;
        v3Factory = _v3Factory;
        zammCheckpointFactory = _zammCheckpointFactory;
        v4Checkpoint = _v4Checkpoint;
        _initializeOwner(msg.sender);
    }

    /// @dev Sets the proxy's owner to `_owner`, once. Reverts {AlreadyInitialized} on a second call.
    function initialize(address _owner) public {
        if (_initialized) revert AlreadyInitialized();
        if (_owner == address(0)) revert InvalidAddress();

        _initialized = true;
        _setOwner(_owner);
    }

    // ============ Authorization ============

    /// @dev Passes if the caller is the owner or an ambassador of `targetId`; reverts `Unauthorized` otherwise.
    modifier onlyOwnerOrAmbassador(uint256 targetId) {
        if (msg.sender != owner() && !_isAmbassador[targetId][msg.sender]) revert Unauthorized();
        _;
    }

    // ============ Alignment Target Functions ============

    function registerAlignmentTarget(
        string memory title,
        string memory description,
        string memory metadataURI,
        AlignmentAsset[] memory assets
    ) external override onlyOwner returns (uint256) {
        if (bytes(title).length == 0 || bytes(title).length > 256) revert InvalidTitle();
        // An empty metadataURI is legal (a metadata-less target is representable), so the scheme allowlist
        // applies only to a non-empty value. Differs from MasterRegistryV1, which requires a URI.
        if (bytes(metadataURI).length != 0 && !MetadataUtils.isValidURI(metadataURI)) revert InvalidMetadataURI();
        if (assets.length == 0) revert NoAssets();

        uint256 targetId = ++nextAlignmentTargetId;

        alignmentTargets[targetId] = AlignmentTarget({
            id: targetId,
            title: title,
            description: description,
            metadataURI: metadataURI,
            approvedAt: block.timestamp,
            active: true
        });

        for (uint256 i = 0; i < assets.length; i++) {
            if (assets[i].token == address(0)) revert InvalidAddress();
            alignmentTargetAssets[targetId].push(assets[i]);
            tokenToTargetIds[assets[i].token].push(targetId);
        }

        emit AlignmentTargetRegistered(targetId, title);
        return targetId;
    }

    // slither-disable-next-line incorrect-equality,timestamp
    function getAlignmentTarget(uint256 targetId) external view override returns (AlignmentTarget memory) {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        return alignmentTargets[targetId];
    }

    // slither-disable-next-line incorrect-equality,timestamp
    function getAlignmentTargetAssets(uint256 targetId) external view override returns (AlignmentAsset[] memory) {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        return alignmentTargetAssets[targetId];
    }

    function isAlignmentTargetActive(uint256 targetId) external view override returns (bool) {
        return alignmentTargets[targetId].active;
    }

    /// @dev Returns whether `token` belongs to any active alignment target, scanning every target it is
    /// registered under.
    function hasActiveTarget(address token) external view returns (bool) {
        uint256[] storage ids = tokenToTargetIds[token];
        for (uint256 i = 0; i < ids.length; i++) {
            if (alignmentTargets[ids[i]].active) return true;
        }
        return false;
    }

    /// @dev Emits {VaultRequested} for `token` of active target `targetId`. Anyone may ask; the owner
    /// chooses every parameter of a vault it deploys. Stateless: requests are not stored or deduplicated.
    function requestVault(uint256 targetId, address token) external {
        if (!alignmentTargets[targetId].active) revert TargetNotFound();
        if (!_isTokenInTarget(targetId, token)) revert TokenNotInTarget();

        emit VaultRequested(targetId, token, msg.sender);
    }

    /// @dev Permanently deactivates `targetId`. Owner only. Emits {AlignmentTargetDeactivated}.
    ///
    /// Note: There is no reactivation; recovery is a new target. Stored config and ambassador appointments
    /// stay, but the route and reference setters revert, and vaults that read {isAlignmentTargetActive}
    /// stop ambassador spending.
    function deactivateAlignmentTarget(uint256 targetId) external override onlyOwner {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        alignmentTargets[targetId].active = false;
        emit AlignmentTargetDeactivated(targetId);
    }

    /// @dev Sets `targetId`'s `description` and `metadataURI`. Owner or an ambassador of the target.
    /// Emits {AlignmentTargetUpdated}.
    function updateAlignmentTarget(uint256 targetId, string memory description, string memory metadataURI)
        external
        override
        onlyOwnerOrAmbassador(targetId)
    {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        // Empty clears the URI and is legal; a non-empty one must satisfy the scheme allowlist.
        if (bytes(metadataURI).length != 0 && !MetadataUtils.isValidURI(metadataURI)) revert InvalidMetadataURI();

        alignmentTargets[targetId].description = description;
        alignmentTargets[targetId].metadataURI = metadataURI;

        emit AlignmentTargetUpdated(targetId);
    }

    // ============ Ambassador Functions ============

    function addAmbassador(uint256 targetId, address ambassador) external override onlyOwner {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        if (ambassador == address(0)) revert InvalidAddress();
        if (_isAmbassador[targetId][ambassador]) revert AmbassadorAlreadyAssigned();

        _isAmbassador[targetId][ambassador] = true;
        alignmentTargetAmbassadors[targetId].push(ambassador);

        emit AmbassadorAdded(targetId, ambassador);
    }

    function removeAmbassador(uint256 targetId, address ambassador) external override onlyOwner {
        if (!_isAmbassador[targetId][ambassador]) revert NotAmbassador();

        _isAmbassador[targetId][ambassador] = false;

        address[] storage ambassadors = alignmentTargetAmbassadors[targetId];
        for (uint256 i = 0; i < ambassadors.length; i++) {
            if (ambassadors[i] == ambassador) {
                ambassadors[i] = ambassadors[ambassadors.length - 1];
                ambassadors.pop();
                break;
            }
        }

        emit AmbassadorRemoved(targetId, ambassador);
    }

    function getAmbassadors(uint256 targetId) external view override returns (address[] memory) {
        return alignmentTargetAmbassadors[targetId];
    }

    function isAmbassador(uint256 targetId, address account) external view override returns (bool) {
        return _isAmbassador[targetId][account];
    }

    /// @dev Returns the number of ambassadors appointed on `targetId`, de-curated or not.
    function ambassadorCount(uint256 targetId) external view override returns (uint256) {
        return alignmentTargetAmbassadors[targetId].length;
    }

    // ============ Token Lookup ============

    function isTokenInTarget(uint256 targetId, address token) external view override returns (bool) {
        AlignmentAsset[] storage assets = alignmentTargetAssets[targetId];
        for (uint256 i = 0; i < assets.length; i++) {
            if (assets[i].token == token) return true;
        }
        return false;
    }

    // ============ Community Payout ============

    /// @dev Pins `targetId`'s community `payout`, once. Owner only. Reverts {CommunityPayoutAlreadySet} on a
    /// second call. Emits {CommunityPayoutSet}.
    ///
    /// Note: The owner has no correction path, since one would be a redirect; only the payout itself can
    /// move it. Not gated on `active`, so a target de-curated before its payout was pinned does not seal
    /// the community cut its vaults have accrued.
    function setCommunityPayout(uint256 targetId, address payout) external override onlyOwner {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        if (payout == address(0)) revert InvalidAddress();
        if (communityPayout[targetId] != address(0)) revert CommunityPayoutAlreadySet();

        communityPayout[targetId] = payout;
        emit CommunityPayoutSet(targetId, payout);
    }

    /// @dev Moves `targetId`'s payout to `newPayout`. Only the current payout address may call.
    /// Emits {CommunityPayoutRotated}.
    ///
    /// Note: Not gated on `active`, so the owner cannot freeze a payout by de-curating the target.
    function rotateCommunityPayout(uint256 targetId, address newPayout) external override {
        address current = communityPayout[targetId];
        if (current == address(0)) revert CommunityPayoutNotSet();
        if (msg.sender != current) revert Unauthorized();
        if (newPayout == address(0)) revert InvalidAddress();

        communityPayout[targetId] = newPayout;
        emit CommunityPayoutRotated(targetId, current, newPayout);
    }

    /// @dev Returns `targetId`'s community payout address, or zero when none is pinned.
    function getCommunityPayout(uint256 targetId) external view override returns (address) {
        return communityPayout[targetId];
    }

    // ============ Acquire Routing ============

    /// @dev Sets the acquisition `route` for `token` of active target `targetId`. Owner only.
    /// Emits {AcquireRouteSet}.
    ///
    /// Note: Owner only because a creator-supplied route could point a vault at an attacker's pool.
    function setAcquireRoute(uint256 targetId, address token, AcquireRoute calldata route) external override onlyOwner {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        if (!alignmentTargets[targetId].active) revert TargetNotFound();
        if (!_isTokenInTarget(targetId, token)) revert TokenNotInTarget();
        _validateRoute(route);

        acquireRoutes[targetId][token] = route;
        emit AcquireRouteSet(targetId, token, route.venue);
    }

    /// @dev Returns the acquisition route for `token` of `targetId`; `Venue.NONE` when unset.
    ///
    /// Note: Callers MUST treat `Venue.NONE` as no route and revert, NOT fall back to a hardcoded pool.
    function getAcquireRoute(uint256 targetId, address token) external view override returns (AcquireRoute memory) {
        return acquireRoutes[targetId][token];
    }

    /// @dev Reverts {InvalidRoute} when `route`'s params do not match its venue.
    function _validateRoute(AcquireRoute calldata route) private pure {
        if (route.venue == Venue.NONE) {
            // NONE clears the route; it must carry no params.
            if (route.fee != 0 || route.tickSpacing != 0 || route.feeOrHook != 0) revert InvalidRoute();
        } else if (route.venue == Venue.UNI_V4) {
            // Uni v4 pool key needs a real fee and tick spacing; feeOrHook is a ZAMM-only field.
            if (route.fee == 0 || route.tickSpacing == 0 || route.feeOrHook != 0) revert InvalidRoute();
        } else {
            // ZAMM leg needs feeOrHook; the UNI_V4 fields must be empty. A word outside the enum reverts
            // in the ABI decode before it reaches here.
            if (route.feeOrHook == 0 || route.fee != 0 || route.tickSpacing != 0) revert InvalidRoute();
        }
    }

    /// @dev Internal mirror of `isTokenInTarget`.
    function _isTokenInTarget(uint256 targetId, address token) private view returns (bool) {
        AlignmentAsset[] storage assets = alignmentTargetAssets[targetId];
        for (uint256 i = 0; i < assets.length; i++) {
            if (assets[i].token == token) return true;
        }
        return false;
    }

    // ============ Reference Pool ============

    /// @dev Pins a kind-0 or kind-1 reference pool `ref` for `token` of active target `targetId`. Owner only.
    /// Reverts unless the kind's canonical factory names the pool, its pair is `{token, ETH}`, and it serves
    /// a TWAP over the window. Emits {ReferencePoolSet}.
    ///
    /// Note: Owner only because the vault floor reads this pool, and a creator-supplied one could be a pool
    /// the attacker controls. Origin is enforced; depth is the owner's judgement. A kind-1 pin is accepted
    /// before its checkpoint holds a window of history, and the floor fails closed until it does.
    function setReferencePool(uint256 targetId, address token, ReferencePool calldata ref) external override onlyOwner {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        if (!alignmentTargets[targetId].active) revert TargetNotFound();
        if (!_isTokenInTarget(targetId, token)) revert TokenNotInTarget();
        if (ref.pool.code.length == 0) revert ReferencePoolUnusable();
        if (ref.kind != V3_REFERENCE && ref.kind != ZAMM_REFERENCE) revert InvalidReferenceKind();

        uint32 window = _resolveWindow(ref.twapWindow);
        if (ref.kind == V3_REFERENCE) _probeUniswapReference(ref.pool, token, window);
        else _probeZAMMReference(ref.pool, token, window);

        // Store the window that was proved, never the caller's `0`, so the reader asks for the window the
        // probe checked rather than its own default.
        referencePools[targetId][token] = ReferencePool({ pool: ref.pool, kind: ref.kind, twapWindow: window });
        delete v4ReferenceLegs[targetId][token];
        emit ReferencePoolSet(targetId, token, ref.pool, ref.kind);
    }

    /// @dev Pins a kind-2 reference for `token` of active target `targetId`: the hookless V4 pool pairing it
    /// with `ref.pairToken`, priced by `v4Checkpoint` and carried to ETH by the pair's kind-0 reference at
    /// read time. Owner only. Reverts unless both tokens are in their targets, the pair has a kind-0
    /// reference, and the checkpoint already serves the pool over the window. Emits {ReferencePoolSet} and
    /// {V4ReferenceSet}.
    ///
    /// Note: The pool key carries no hook, since a hook could move the price it reports; a hookless pool
    /// keeps no price history, so the checkpoint records it.
    function setV4Reference(uint256 targetId, address token, V4Reference calldata ref) external override onlyOwner {
        if (alignmentTargets[targetId].approvedAt == 0) revert TargetNotFound();
        if (!alignmentTargets[targetId].active) revert TargetNotFound();
        if (!_isTokenInTarget(targetId, token)) revert TokenNotInTarget();
        if (v4Checkpoint == address(0)) revert ReferenceKindUnavailable();
        if (ref.pairToken == token || ref.pairToken == address(0)) revert ReferencePoolTokenMismatch();
        if (!alignmentTargets[ref.pairTargetId].active) revert TargetNotFound();
        if (!_isTokenInTarget(ref.pairTargetId, ref.pairToken)) revert TokenNotInTarget();

        ReferencePool memory pairRef = referencePools[ref.pairTargetId][ref.pairToken];
        if (pairRef.pool == address(0) || pairRef.kind != V3_REFERENCE) revert ReferencePairUnpinned();

        uint32 window = _resolveWindow(ref.twapWindow);
        bytes32 poolId = _hooklessPoolId(token, ref.pairToken, ref.fee, ref.tickSpacing);
        try IV4PriceCheckpoint(v4Checkpoint).consult(poolId, window) returns (int24, uint32) { }
        catch {
            revert ReferencePoolUnusable();
        }

        referencePools[targetId][token] = ReferencePool({ pool: v4Checkpoint, kind: V4_REFERENCE, twapWindow: window });
        v4ReferenceLegs[targetId][token] =
            V4ReferenceLeg({ poolId: poolId, pairToken: ref.pairToken, pairTargetId: ref.pairTargetId });
        emit ReferencePoolSet(targetId, token, v4Checkpoint, V4_REFERENCE);
        emit V4ReferenceSet(targetId, token, poolId, ref.pairTargetId, ref.pairToken);
    }

    /// @dev Returns the pool and pair a kind-2 reference prices through; zeroed unless the reference is kind 2.
    function getV4ReferenceLeg(uint256 targetId, address token) external view override returns (V4ReferenceLeg memory) {
        return v4ReferenceLegs[targetId][token];
    }

    /// @dev Returns `requested`, or `DEFAULT_TWAP_WINDOW` for 0. Reverts {ReferenceTwapWindowTooShort} below
    /// `MIN_TWAP_WINDOW`.
    function _resolveWindow(uint32 requested) private pure returns (uint32 window) {
        window = requested == 0 ? DEFAULT_TWAP_WINDOW : requested;
        if (window < MIN_TWAP_WINDOW) revert ReferenceTwapWindowTooShort(window, MIN_TWAP_WINDOW);
    }

    /// @dev Returns the V4 pool id of the hookless pool on `{a, b}`: `keccak256` of the ABI-encoded `PoolKey`
    /// (currency0, currency1, fee, tickSpacing, hooks), currencies sorted and hooks zero.
    function _hooklessPoolId(address a, address b, uint24 fee, int24 tickSpacing) private pure returns (bytes32) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        return keccak256(abi.encode(c0, c1, fee, tickSpacing, address(0)));
    }

    /// @dev Returns the reference pool for `token` of `targetId`; zeroed when unset.
    ///
    /// Note: Callers MUST treat a zero `pool` as no reference, NOT fall back to a hardcoded pool.
    function getReferencePool(uint256 targetId, address token) external view override returns (ReferencePool memory) {
        return referencePools[targetId][token];
    }

    /// @dev Reverts unless `pool` is a canonical Uniswap V3 `{token, weth}` pool whose `observe` answers over
    /// `window`.
    function _probeUniswapReference(address pool, address token, uint32 window) private view {
        address t0 = IUniswapV3Pool(pool).token0();
        address t1 = IUniswapV3Pool(pool).token1();
        if (!_isTokenWethPair(t0, t1, token)) revert ReferencePoolTokenMismatch();
        _requireCanonicalUniswapPool(pool, t0, t1);

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;
        try IUniswapV3Pool(pool).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            if (tickCumulatives.length != 2) revert ReferencePoolUnusable();
        } catch {
            revert ReferencePoolUnusable();
        }
    }

    /// @dev Reverts unless `pool` is a checkpoint `zammCheckpointFactory` deployed for `token`, `window` fits
    /// its history, and it answers. The factory proves the ETH pair when it deploys a checkpoint.
    function _probeZAMMReference(address pool, address token, uint32 window) private view {
        if (zammCheckpointFactory == address(0)) revert ReferenceKindUnavailable();
        if (!IZAMMReferenceCheckpointFactory(zammCheckpointFactory).isCheckpoint(pool)) {
            revert ReferencePoolNotCanonical();
        }
        if (IZAMMReferenceCheckpoint(pool).token() != token) revert ReferencePoolTokenMismatch();
        uint32 maxWindow = IZAMMReferenceCheckpoint(pool).MAX_WINDOW();
        if (window > maxWindow) revert ReferenceTwapWindowTooLong(window, maxWindow);
        try IZAMMReferenceCheckpoint(pool).currentCumulative() returns (uint256, uint32) { }
        catch {
            revert ReferencePoolUnusable();
        }
    }

    /// @dev Reverts {ReferencePoolNotCanonical} unless `v3Factory.getPool` names `pool` itself.
    ///
    /// Note: What the candidate reports is used only as the lookup key, so a forgery names either nothing
    /// or the genuine pool, and fails the identity check either way.
    function _requireCanonicalUniswapPool(address pool, address t0, address t1) private view {
        if (v3Factory == address(0)) revert ReferenceKindUnavailable();
        if (IUniswapV3Factory(v3Factory).getPool(t0, t1, IUniswapV3Pool(pool).fee()) != pool) {
            revert ReferencePoolNotCanonical();
        }
    }

    /// @dev Returns whether `{t0, t1}` is exactly `{token, weth}` in either order.
    function _isTokenWethPair(address t0, address t1, address token) private view returns (bool) {
        return (t0 == token && t1 == weth) || (t0 == weth && t1 == token);
    }
}
