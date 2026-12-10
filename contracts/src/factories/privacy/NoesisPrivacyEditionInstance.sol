// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { Base64 } from "solady/utils/Base64.sol";
import { LibString } from "solady/utils/LibString.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { CdpLeg, ICdpController, ITacitPoolReserves } from "../../interfaces/privacy/ITacitConfidentialPool.sol";

/// @title NoesisPrivacyEditionInstance
/// @notice noesis's fourth standard: an artist edition whose mint locks collateral as a position in
///         Tacit's ConfidentialPool, redeemable after a configurable hold window. Modeled on
///         github.com/mylesdaughtry/archive-contracts' `ShieldedEdition` (the CDP-controller mint/
///         redeem hook) and `ArchiveEdition` (LP-backed fee-growth tiering, `MIN_HOLD`), adapted to:
///           - any unit count (not a 512-piece 1-of-1 series) behind one artist-set ticket price,
///           - noesis's own mint-time revenue split (1% protocol / 19% vault / 80% artist, via
///             RevenueSplitLib, hardcoded, no setter) taken from the ticket price, NOT the collateral —
///             the locked backing itself is untouched and fully redeemable, same as every other
///             noesis vault's invariant,
///           - pinned IPFS art per fee-growth tier instead of an on-chain SVG renderer.
///
///         What stays public (Tacit's design, inherited unchanged): this contract, the art, every
///         mint's unit count and collateral, every redeem's collateral. What stays private: who holds
///         a unit and every move after mint. See `onCdpMint`/`onCdpClose` for exactly what the pool
///         calls and when.
///
///         OUT OF SCOPE for this standard (ruled by the goal that cut it, not an oversight): holder-
///         authenticated art drops (noesis's `MetadataOverlayModule` `_onlyHolder` pattern). A shielded
///         position has no `ownerOf` — the pool never tells a controller who holds a unit, only that a
///         position opened or closed — so there is no address to gate an overlay against without a new
///         proof-of-holding design. `tokenURI` here resolves tiers from the position's own public
///         fee-growth state, never from a caller's identity.
contract NoesisPrivacyEditionInstance is ICdpController, ReentrancyGuard {
    using LibString for uint256;

    // ───────────── errors ─────────────
    error OnlyPool();
    error InvalidAddress();
    error ZeroUnits();
    error BadCollateral();
    error SoldOut();
    error SentinelNotAllowed();
    error NotRedeemable();
    error BadRepay();
    error UnknownPosition();
    error NotLiquidatable();
    error NoTopups();
    error NotYourUnits();
    error WrongPayment();
    error PoolNotLive();
    error NoTiers();
    error BadTiers();
    error BadTierConfig();

    // ───────────── events ─────────────
    event Bought(address indexed buyer, uint256 units, uint256 price);
    event Minted(bytes32 indexed positionLeaf, address indexed minter, uint256 units, uint256 collateral);
    event Redeemed(bytes32 indexed positionNullifier, uint256 units, uint256 collateral);
    event VaultContributionFailed(address indexed vault, uint256 amount);

    // ───────────── config (fixed at deploy; no setter anywhere in this contract) ─────────────
    /// @notice Tacit's ConfidentialPool. The only caller of the controller hooks below.
    address public immutable POOL;
    address public immutable ARTIST;
    address public immutable PROTOCOL_TREASURY;
    IAlignmentVault public immutable VAULT;
    /// @notice Optional: when set, a vault the registry has de-curated routes its cut to the artist
    ///         instead (same fallback ERC721AuctionInstance uses), rather than feeding a stale vault.
    ///         address(0) skips the check (the vault is trusted as given).
    IMasterRegistry public immutable MASTER_REGISTRY;

    /// @notice Total units that can ever exist.
    uint64 public immutable MAX_SUPPLY;
    /// @notice The pool asset id a mint must lock as collateral (e.g. a Tacit AMM pool's LP-share id).
    ///         bytes32(0) = no collateral (free mint, split still applies to the ticket price if any).
    bytes32 public immutable COLLATERAL_ASSET;
    /// @notice Minimum collateral per unit, in the pool's in-system units.
    uint256 public immutable COLLATERAL_PER_UNIT;
    /// @notice Seconds after mint before a position may be redeemed. 0 = redeemable immediately.
    uint64 public immutable MIN_HOLD;
    /// @notice ETH price per unit at `buy()`. 0 = free (no split, no payment step; any wallet may mint).
    uint256 public immutable PRICE;
    /// @notice Fee growth, in basis points of the locked backing, that unlocks the next pinned tier.
    uint256 public immutable BPS_PER_TIER;
    /// @notice The pool pair whose LP-share growth prices the tiers (bytes32(0) if COLLATERAL_ASSET
    ///         is not itself an LP-share id — then every position stays on tier 0 forever).
    bytes32 public immutable FEE_POOL_ID;

    string public name;
    string public description;

    // ───────────── state ─────────────
    uint256 public totalMinted;
    uint256 public totalRedeemed;
    /// @dev Pinned IPFS CIDs, one per tier, tier 0 = the base/seed art. Indexed, not an array in
    ///      storage, so a tier's CID can be read without loading the whole set.
    mapping(uint256 => string) internal _tierCID;
    uint256 public tierCount;

    /// @notice units a buyer paid for and has not yet minted. Decremented by `onCdpMint`.
    mapping(address => uint256) public pendingUnits;
    /// @notice units bought across every buyer and not yet minted. `totalMinted + totalReserved` never
    ///         exceeds `MAX_SUPPLY` — `buy()` enforces it, so a sold-out edition can't take payment for
    ///         units that can never mint and are never refunded.
    uint256 public totalReserved;

    struct Position {
        uint256 units;
        uint256 mintIndex; // this edition's fee-growth index at mint time (1e18-scaled); 0 = no tiering
        uint64 mintedAt;
    }

    /// @notice keyed by the position nullifier the pool publishes when a position closes.
    mapping(bytes32 => Position) public positions;

    struct Config {
        address artist;
        address protocolTreasury;
        address vault;
        address masterRegistry; // address(0) disables the de-curation check
        uint64 maxSupply;
        bytes32 collateralAsset;
        uint256 collateralPerUnit;
        uint64 minHold;
        uint256 price;
        uint256 bpsPerTier; // 0 = no tiering (every position stays on tier 0)
        bytes32 feePoolId; // bytes32(0) if bpsPerTier == 0
    }

    constructor(
        address pool,
        Config memory c,
        string memory name_,
        string memory description_,
        string[] memory tierCIDs
    ) {
        if (pool == address(0) || c.artist == address(0) || c.protocolTreasury == address(0) || c.vault == address(0)) {
            revert InvalidAddress();
        }
        if (c.maxSupply == 0) revert ZeroUnits();
        if (c.collateralAsset != bytes32(0) && c.collateralPerUnit == 0) revert BadCollateral();
        if (c.bpsPerTier != 0 && c.feePoolId == bytes32(0)) revert BadTierConfig();
        if (tierCIDs.length == 0) revert NoTiers();
        for (uint256 i; i < tierCIDs.length; ++i) {
            if (bytes(tierCIDs[i]).length == 0) revert BadTiers();
        }

        POOL = pool;
        ARTIST = c.artist;
        PROTOCOL_TREASURY = c.protocolTreasury;
        VAULT = IAlignmentVault(payable(c.vault));
        MASTER_REGISTRY = IMasterRegistry(c.masterRegistry);
        MAX_SUPPLY = c.maxSupply;
        COLLATERAL_ASSET = c.collateralAsset;
        COLLATERAL_PER_UNIT = c.collateralPerUnit;
        MIN_HOLD = c.minHold;
        PRICE = c.price;
        BPS_PER_TIER = c.bpsPerTier;
        FEE_POOL_ID = c.feePoolId;
        name = name_;
        description = description_;

        tierCount = tierCIDs.length;
        for (uint256 i; i < tierCIDs.length; ++i) {
            _tierCID[i] = tierCIDs[i];
        }
    }

    modifier onlyPool() {
        if (msg.sender != POOL) revert OnlyPool();
        _;
    }

    // ───────────── views ─────────────

    function assetId() public view returns (bytes32) {
        return keccak256(abi.encodePacked("tacit-cdp-debt-v1", address(this)));
    }

    function positionNullifier(bytes32 positionLeaf) public pure returns (bytes32) {
        return keccak256(abi.encodePacked("tacit-cdp-position-v1", positionLeaf, "spent"));
    }

    function outstanding() external view returns (uint256) {
        return totalMinted - totalRedeemed;
    }

    function tierCID(uint256 tier) public view returns (string memory) {
        return _tierCID[tier];
    }

    /// @notice sqrt(reserveA · reserveB) per LP share of `FEE_POOL_ID`, 1e18-scaled. Rises only with
    ///         fees/off-ratio donations left in the reserves (same derivation ArchiveEdition uses).
    ///         Reverts PoolNotLive if BPS_PER_TIER == 0 (tiering disabled) or the pool has no shares yet.
    function feeIndex() public view returns (uint256) {
        if (BPS_PER_TIER == 0) revert PoolNotLive();
        (bool init,,, uint256 rA, uint256 rB,, uint256 s) = ITacitPoolReserves(POOL).pools(FEE_POOL_ID);
        if (!init || s == 0) revert PoolNotLive();
        return FixedPointMathLib.sqrt(rA * rB) * 1e18 / s;
    }

    /// @notice Fee growth of a position's backing since mint, in basis points. 0 if tiering is
    ///         disabled, the position is unknown, or it has not grown.
    function growthBps(bytes32 nullifier) public view returns (uint256) {
        if (BPS_PER_TIER == 0) return 0;
        Position memory p = positions[nullifier];
        if (p.mintIndex == 0) return 0;
        uint256 now_ = feeIndex();
        if (now_ <= p.mintIndex) return 0;
        return (now_ - p.mintIndex) * 10_000 / p.mintIndex;
    }

    /// @notice The pinned tier a position has earned: tier 0 (seed) plus one per BPS_PER_TIER of fee
    ///         growth, capped at the highest configured tier. Always tier 0 if tiering is disabled.
    function tierEarned(bytes32 nullifier) public view returns (uint256) {
        if (BPS_PER_TIER == 0 || positions[nullifier].mintIndex == 0) return 0;
        uint256 t = growthBps(nullifier) / BPS_PER_TIER;
        uint256 max_ = tierCount - 1;
        return t > max_ ? max_ : t;
    }

    /// @notice ERC-721-style metadata JSON for a position, pointing at its earned tier's pinned CID.
    function tokenURI(bytes32 nullifier) public view returns (string memory) {
        uint256 tier = tierEarned(nullifier);
        string memory json = string.concat(
            '{"name":"',
            LibString.escapeJSON(name),
            '","description":"',
            LibString.escapeJSON(description),
            '","image":"ipfs://',
            _tierCID[tier],
            '","attributes":[{"trait_type":"Tier","value":',
            tier.toString(),
            '},{"trait_type":"Ownership","value":"Shielded (Tacit)"}]}'
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    // ───────────── the sale (ticket price, split at payment time — NOT at collateral lock) ─────────────

    /// @notice Pay `PRICE * units` ETH from your own wallet to become eligible to mint `units`. Splits
    ///         the payment 1% protocol / 19% vault / 80% artist immediately, same split every noesis
    ///         vault takes, hardcoded via RevenueSplitLib (no setter). The locked collateral itself is
    ///         never split — only this ticket payment is.
    /// @dev    Matches ArchiveSale's own documented limit: the mint this buys must still be submitted
    ///         from the buyer's own wallet (self-relay), because the pool hands the controller only
    ///         `tx.origin`, never a recipient. A relayed settle (gas-sponsored) cannot be bound to a
    ///         specific buyer with this hook, so it is not supported — same tradeoff Archive accepted.
    function buy(uint256 units) external payable nonReentrant {
        if (PRICE == 0) revert WrongPayment(); // free editions need no ticket; any wallet may mint directly
        if (units == 0) revert ZeroUnits();
        if (msg.value != PRICE * units) revert WrongPayment();
        if (totalMinted + totalReserved + units > MAX_SUPPLY) revert SoldOut();

        pendingUnits[msg.sender] += units;
        totalReserved += units;
        emit Bought(msg.sender, units, msg.value);

        RevenueSplitLib.Split memory s = RevenueSplitLib.split(msg.value);
        if (s.protocolCut > 0) SafeTransferLib.forceSafeTransferETH(PROTOCOL_TREASURY, s.protocolCut);

        bool vaultLive = address(MASTER_REGISTRY) == address(0) || MASTER_REGISTRY.isVaultRegistered(address(VAULT));
        if (s.vaultCut > 0) {
            if (!vaultLive) {
                SafeTransferLib.forceSafeTransferETH(ARTIST, s.vaultCut);
            } else {
                try VAULT.receiveContribution{ value: s.vaultCut }(
                    Currency.wrap(address(0)), s.vaultCut, address(this)
                ) { }
                catch {
                    // A reverting vault must never block the sale; the artist is this edition's
                    // only other eligible payee, so the cut goes there rather than being stranded.
                    SafeTransferLib.forceSafeTransferETH(ARTIST, s.vaultCut);
                    emit VaultContributionFailed(address(VAULT), s.vaultCut);
                }
            }
        }
        if (s.remainder > 0) SafeTransferLib.forceSafeTransferETH(ARTIST, s.remainder);
    }

    // ───────────── pool hooks ─────────────

    /// @notice Called by the pool when a settle opens a position (or pays out) in this edition's asset.
    /// @dev    The pool never names a recipient — only `tx.origin` — so eligibility is tracked per
    ///         buyer by `pendingUnits`, consumed here. A free edition (PRICE == 0) skips the check
    ///         entirely: any wallet may mint directly, same as ShieldedEdition's open-mint mode.
    function onCdpMint(CdpLeg[] calldata legs, uint256 debtValue, bytes32 positionLeaf, uint256) external onlyPool {
        if (positionLeaf == bytes32(uint256(1)) || positionLeaf == bytes32(uint256(2))) revert SentinelNotAllowed();
        if (debtValue == 0) revert ZeroUnits();

        if (PRICE != 0) {
            if (pendingUnits[tx.origin] < debtValue) revert NotYourUnits();
            pendingUnits[tx.origin] -= debtValue;
            totalReserved -= debtValue;
        }

        uint256 minted = totalMinted + debtValue;
        if (minted > MAX_SUPPLY) revert SoldOut();

        uint256 collateral;
        if (COLLATERAL_ASSET == bytes32(0)) {
            // No required backing: accepted as a payout (positionLeaf <= 2) or a position with any basket.
        } else {
            if (legs.length != 1 || legs[0].asset != COLLATERAL_ASSET) revert BadCollateral();
            collateral = legs[0].value;
            if (collateral < COLLATERAL_PER_UNIT * debtValue) revert BadCollateral();
        }

        totalMinted = minted;
        if (uint256(positionLeaf) > 2) {
            bytes32 nullifier = positionNullifier(positionLeaf);
            positions[nullifier] = Position({
                units: debtValue, mintIndex: BPS_PER_TIER == 0 ? 0 : feeIndex(), mintedAt: uint64(block.timestamp)
            });
        }
        emit Minted(positionLeaf, tx.origin, debtValue, collateral);
    }

    /// @notice Called by the pool when a position closes: the holder burned the units and gets the
    ///         locked collateral back, in full — the split in `buy()` already took noesis's cut; this
    ///         contract never touches the backing itself, so redemption is always for the whole amount
    ///         that was locked at mint, unaffected by whatever the backing has since earned or lost.
    function onCdpClose(uint256 principal, uint256 repaid, uint256, CdpLeg[] calldata legs, bytes32 nullifier)
        external
        onlyPool
    {
        if (principal == 0) revert ZeroUnits(); // zero-debt closes are farm unbonds, never ours
        if (repaid != principal) revert BadRepay();
        Position memory p = positions[nullifier];
        if (p.mintedAt == 0) revert UnknownPosition();
        if (MIN_HOLD != 0 && block.timestamp < uint256(p.mintedAt) + MIN_HOLD) revert NotRedeemable();
        delete positions[nullifier];
        totalRedeemed += principal;
        emit Redeemed(nullifier, principal, legs.length == 0 ? 0 : legs[0].value);
    }

    /// @notice Editions are never liquidated: the collateral is the holder's own backing, not a loan.
    function onCdpLiquidate(CdpLeg[] calldata, uint256, uint256, uint256, bytes32) external view onlyPool {
        revert NotLiquidatable();
    }

    /// @notice No top-ups: a position's collateral is fixed at mint.
    function onCdpTopup(CdpLeg[] calldata, CdpLeg[] calldata, uint256, uint256, bytes32, bytes32)
        external
        view
        onlyPool
    {
        revert NoTopups();
    }
}
