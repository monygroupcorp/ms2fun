// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { SafeOwnableUUPS } from "../shared/SafeOwnableUUPS.sol";
import { IMasterRegistry } from "../master/interfaces/IMasterRegistry.sol";
import { IAlignmentVault } from "../interfaces/IAlignmentVault.sol";
import { IInstanceLifecycle, TYPE_ERC404, TYPE_ERC1155, TYPE_ERC721 } from "../interfaces/IInstanceLifecycle.sol";
import { IContractURI } from "../interfaces/IContractURI.sol";
import { BondingCurveMath } from "../factories/erc404/libraries/BondingCurveMath.sol";

/// @notice Interface for FeaturedQueueManager
/// @dev The real FeaturedQueueManager signature is getFeaturedInstances(offset, limit) — the second
///      positional argument is a COUNT (limit), not an end index. Call sites must pass `limit`.
interface IFeaturedQueueManager {
    function getFeaturedInstances(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory instances, uint256 total);

    function getRentalInfo(address instance)
        external
        view
        returns (address renter, uint256 effectiveRank, uint256 expiresAt, bool isActive);
}

/// @notice Interface for ERC404 balance queries
interface IERC404Balance {
    function balanceOf(address account) external view returns (uint256);
    /// @notice Token units that represent one whole NFT (the ERC404 divisor)
    function unit() external view returns (uint256);
    /// @notice A holder's coin across every tier band: the free balance plus the extra denomination
    ///         carried by each banded id they own. Never less than `balanceOf`.
    function coinBalanceOf(address holder) external view returns (uint256);
    /// @notice Coin the burn-safety hook has released to `holder` and that is waiting to be pulled.
    function pendingEscrowRelease(address holder) external view returns (uint256);
}

/// @notice Interface for ERC1155 balance queries
interface IERC1155Balance {
    function balanceOf(address account, uint256 id) external view returns (uint256);
    function getEditionCount() external view returns (uint256);
    function getAllEditionIds() external view returns (uint256[] memory);
}

/// @notice Minimal ERC1155 edition data interface for batch reads
interface IERC1155EditionReader {
    enum PricingModel {
        UNLIMITED,
        LIMITED_FIXED,
        LIMITED_DYNAMIC
    }

    struct Edition {
        uint256 id;
        string pieceTitle;
        uint256 basePrice;
        uint256 supply;
        uint256 minted;
        string metadataURI;
        PricingModel pricingModel;
        uint256 priceIncreaseRate;
        uint256 openTime;
    }
    function getEdition(uint256 editionId) external view returns (Edition memory);
    function getCurrentPrice(uint256 editionId) external view returns (uint256);
    function nextEditionId() external view returns (uint256);
    /// @notice Unix timestamp at which an edition stops minting; 0 = never closes.
    /// @dev Not a field on `Edition`, so `getEdition` still decodes for instances without a close time;
    ///      read on its own, guarded, and an instance that does not answer reads as "never closes".
    function editionCloseTime(uint256 editionId) external view returns (uint256);
    /// @notice Most tokens of an edition one wallet may mint; 0 = no ceiling. Guarded like the above.
    function editionMaxPerWallet(uint256 editionId) external view returns (uint256);
}

/// @notice The ERC404 instance's pointer at its staking singleton. `address(0)` = staking was never
///         wired for this instance.
interface IERC404StakingHost {
    function stakingModule() external view returns (address);
}

/// @notice Interface for ERC404 staking queries.
/// @dev Staking is a singleton keyed by instance (`ERC404StakingModule`), reached through
///      `IERC404StakingHost.stakingModule()`, so every getter takes the instance as its first argument.
interface IERC404Staking {
    function stakingEnabled(address instance) external view returns (bool);
    function stakedBalance(address instance, address user) external view returns (uint256);
    function calculatePendingRewards(address instance, address staker) external view returns (uint256);
}

/// @notice ERC404 bonding-card reads; the lens computes price/active from these existing getters,
///         so the size-locked ERC404 instance carries no `getCardData()`.
interface IERC404Card {
    function totalBondingSupply() external view returns (uint256);
    function maxSupply() external view returns (uint256);
    function liquidityReserve() external view returns (uint256);
    function freeMintAllocation() external view returns (uint256);
    function unit() external view returns (uint256);
    function bondingActive() external view returns (bool);
    function bondingOpenTime() external view returns (uint256);
    function graduated() external view returns (bool);
    function curveParams() external view returns (uint256 kCoeff, uint256 poleWad, uint256 normalizationFactor);
}

/// @notice ERC721 auction-card reads.
interface IERC721Card {
    struct Auction {
        uint24 tokenId;
        string tokenURI;
        uint256 minBid;
        address highBidder;
        uint256 highBid;
        uint40 startTime;
        uint40 endTime;
        bool settled;
    }
    function lines() external view returns (uint8);
    function nextTokenId() external view returns (uint24);
    function getActiveAuction(uint8 line) external view returns (uint24 tokenId);
    function getAuction(uint24 tokenId) external view returns (Auction memory);
    /// @dev The address a creator deposit is refunded to (`settleAuction` / `reclaimUnsold`), i.e. who
    ///      holds the deposit position. A delegated agent may queue a piece, but the deposit returns to
    ///      the owner, so ownership — not the queueing caller — identifies that position.
    function owner() external view returns (address);
}

/**
 * @title QueryAggregator
 * @notice Read-only lens that batches frontend reads across the MasterRegistry, the
 *         FeaturedQueueManager and individual instances.
 * @dev Note:
 *      - Vault leaderboards and instance enumeration are indexed off-chain, not served here.
 *      - Failure tolerance: every external read reached from a hydration or portfolio method goes
 *        through an `external view` reader on this contract (the `read*` group, `erc404CardData`,
 *        `erc721CardData`) inside `try/catch`, so a broken or non-contract target never reverts the
 *        batch. Missing data surfaces as zero values and empty strings.
 *      - Why the self-call: a bare `try target.f() returns (T)` decodes the return data in the
 *        caller's frame, where `catch` does not reach, so an EOA or a malformed return escapes the
 *        `try`. The reader moves the decode into the child frame, where its failure is a caught revert.
 */
contract QueryAggregator is SafeOwnableUUPS {
    // ============ Custom Errors ============

    error InvalidAddress();
    error LimitTooHigh();
    error TooManyInstances();

    // ============ Data Structures ============

    /// @notice All data needed to render a project card in the UI
    struct ProjectCard {
        // From MasterRegistry.InstanceInfo
        address instance;
        string name;
        string metadataURI;
        address creator;
        uint256 registeredAt;
        // From MasterRegistry.FactoryInfo
        address factory;
        string contractType;
        string factoryTitle;
        // From MasterRegistry.VaultInfo
        address vault;
        string vaultName;
        // Computed lens-side per instance type (see _hydrateCardData / erc404CardData / erc721CardData)
        uint256 currentPrice;
        uint256 totalSupply;
        uint256 maxSupply;
        bool isActive;
        // When this collection's buy path opens, if still ahead of the read's `block.timestamp`; 0
        // otherwise. Read with `isActive`: active => now, `opensAt` non-zero => then, neither => never.
        uint256 opensAt;
        // Always empty bytes: no card hydration path assigns it. Reserved; the frontend must not decode it.
        bytes extraData;
        // From FeaturedQueueManager
        uint256 featuredRank;
        uint256 featuredExpires;
    }

    /// @notice ERC404 token holdings for a user
    struct ERC404Holding {
        address instance;
        string name;
        uint256 tokenBalance;
        uint256 nftBalance;
        uint256 stakedBalance;
        uint256 pendingRewards;
        /// @dev Coin the holder owns across every tier band, including the denomination locked inside
        ///      banded ids that `tokenBalance` does not count. Equal to `tokenBalance` on an untiered
        ///      instance; strictly greater once the holder owns a banded id.
        uint256 coinBalance;
        /// @dev Coin already released to the holder by the burn-safety hook and waiting on their pull.
        ///      It has left `coinBalance`, so the two never double-count the same coin.
        uint256 pendingEscrowRelease;
    }

    /// @notice ERC1155 edition holdings for a user
    struct ERC1155Holding {
        address instance;
        string name;
        uint256[] editionIds;
        uint256[] balances;
    }

    /// @notice Vault benefactor position for a user
    struct VaultPosition {
        address vault;
        string name;
        uint256 contribution;
        uint256 shares;
        uint256 claimable;
    }

    /// @notice A single ETH escrow a user holds inside an ERC721 auction instance.
    /// @dev One entry per (auction, role) escrow: a user who is both the creator and the high bidder on
    ///      the same piece holds two distinct amounts and gets two entries. `amount` is ESCROWED, never
    ///      withdrawable-now, and is excluded from `totalClaimable` (see {getPortfolioData}).
    struct AuctionPosition {
        address instance;
        string name;
        uint256 tokenId;
        /// @notice ETH held for this position: the user's high bid, or the creator's deposit.
        uint256 amount;
        /// @notice True when this entry is the creator's queue deposit; false when it is a high bid.
        bool isCreatorDeposit;
        /// @notice Auction end timestamp — when the escrow becomes actionable.
        uint256 endTime;
        /// @notice The auction has ended with bids: `settleAuction` releases this escrow (mints to the
        ///         winner, refunds the creator deposit). Permissionless.
        bool settleable;
        /// @notice The auction has ended with no bids: `reclaimUnsold` returns the deposit (less the
        ///         protocol cut when a treasury is set). Creator positions only.
        bool reclaimable;
    }

    /// @dev Internal accumulator for getPortfolioData loop — avoids stack-too-deep.
    struct PortfolioAccumulator {
        ERC404Holding[] tempERC404;
        ERC1155Holding[] tempERC1155;
        AuctionPosition[] tempAuction;
        uint256 erc404Count;
        uint256 erc1155Count;
        uint256 auctionCount;
        uint256 totalClaimable;
    }

    // ============ State Variables ============

    IMasterRegistry public masterRegistry;
    IFeaturedQueueManager public featuredQueueManager;

    /// @dev Unused storage slot, never read or written.
    ///
    ///      Note: A UUPS layout placeholder; removing it would shift `_initialized` and every later slot.
    // slither-disable-next-line constable-states,unused-state
    address private __deprecated_globalMessageRegistry;

    uint256 public constant MAX_QUERY_LIMIT = 50;

    /// @notice Hard cap on editions scanned per ERC1155 card. Bounds the per-card loop so a malicious
    ///         instance reporting a huge `nextEditionId` cannot OOG-revert the whole batch.
    uint256 public constant MAX_EDITIONS_PER_CARD = 100;

    /// @notice Hard cap on auction lines scanned per ERC721 instance. `ERC721AuctionInstance` bounds its
    ///         own `lines` to 1..3 at construction; this lens does not take that on trust, so an instance
    ///         reporting a larger line count cannot expand the per-instance read loop.
    uint8 public constant MAX_AUCTION_LINES_PER_INSTANCE = 3;

    /// @notice Escrow roles a single auction can hold for one user: high bid and creator deposit.
    uint256 private constant AUCTION_POSITIONS_PER_LINE = 2;

    bool private _initialized;

    // ============ Events ============

    // slither-disable-next-line unindexed-event-address
    event Initialized(address masterRegistry, address featuredQueueManager);

    /// @notice Emitted when an owner updates registry addresses via setRegistries.
    // slither-disable-next-line unindexed-event-address
    event RegistriesUpdated(address masterRegistry, address featuredQueueManager);

    // ============ Constructor ============

    constructor() {
        _initializeOwner(msg.sender);
    }

    // ============ Initialization ============

    /**
     * @dev Sets the registry pointers and hands ownership to `_owner`. The third argument is ignored.
     *      Reverts if already initialized or any address is zero. Emits an {Initialized} event.
     *
     *      Note: Owner-only. The constructor makes the deployer owner, so a third party cannot claim the
     *      uninitialized contract between deployment and this call.
     */
    function initialize(
        address _masterRegistry,
        address _featuredQueueManager,
        address, /* _globalMessageRegistry (deprecated, ignored) */
        address _owner
    )
        external
        onlyOwner
    {
        if (_initialized) revert AlreadyInitialized();
        if (_masterRegistry == address(0)) revert InvalidAddress();
        if (_featuredQueueManager == address(0)) revert InvalidAddress();
        if (_owner == address(0)) revert InvalidAddress();

        _initialized = true;
        _setOwner(_owner);

        masterRegistry = IMasterRegistry(_masterRegistry);
        featuredQueueManager = IFeaturedQueueManager(_featuredQueueManager);

        emit Initialized(_masterRegistry, _featuredQueueManager);
    }

    // ============ Main Query Methods ============

    /// @dev Returns up to `limit` hydrated featured cards starting at `offset`, and the active featured
    ///      total. Reverts if `limit` exceeds `MAX_QUERY_LIMIT`.
    function getHomePageData(uint256 offset, uint256 limit)
        external
        view
        returns (ProjectCard[] memory projects, uint256 totalFeatured)
    {
        if (limit > MAX_QUERY_LIMIT) revert LimitTooHigh();

        // The queue manager filters, clamps and counts. A failing queue manager yields an empty grid
        // rather than reverting the home page.
        address[] memory featuredAddresses;
        try this.readFeaturedInstances(offset, limit) returns (address[] memory addrs, uint256 total_) {
            featuredAddresses = addrs;
            totalFeatured = total_;
        } catch {
            return (new ProjectCard[](0), 0);
        }

        // Hydrate each into ProjectCard
        projects = new ProjectCard[](featuredAddresses.length);
        for (uint256 i = 0; i < featuredAddresses.length; i++) {
            projects[i] = _hydrateProject(featuredAddresses[i]);
        }
    }

    /// @dev Returns a hydrated card for each of `instances`. Reverts if more than `MAX_QUERY_LIMIT`.
    function getProjectCardsBatch(address[] calldata instances) external view returns (ProjectCard[] memory cards) {
        if (instances.length > MAX_QUERY_LIMIT) revert TooManyInstances();

        cards = new ProjectCard[](instances.length);
        for (uint256 i = 0; i < instances.length; i++) {
            cards[i] = _hydrateProject(instances[i]);
        }
    }

    /**
     * @dev Returns `user`'s non-zero ERC404 and ERC1155 holdings across `instances`, benefactor positions
     *      across `vaultAddrs`, ERC721 auction escrow, and `totalClaimable`, the sum of staking rewards
     *      and vault claimables. Reverts if either array exceeds `MAX_QUERY_LIMIT`.
     *
     *      Note: `auctionPositions` is not in `totalClaimable`: that total means withdrawable now, and
     *      auction escrow stays held until the auction settles or is reclaimed.
     */
    function getPortfolioData(address user, address[] calldata instances, address[] calldata vaultAddrs)
        external
        view
        returns (
            ERC404Holding[] memory erc404Holdings,
            ERC1155Holding[] memory erc1155Holdings,
            VaultPosition[] memory vaultPositions,
            uint256 totalClaimable,
            AuctionPosition[] memory auctionPositions
        )
    {
        // Bound both client-supplied arrays so a huge wallet cannot make the eth_call time out.
        if (instances.length > MAX_QUERY_LIMIT || vaultAddrs.length > MAX_QUERY_LIMIT) {
            revert TooManyInstances();
        }

        // slither-disable-next-line uninitialized-local
        PortfolioAccumulator memory acc;
        acc.tempERC404 = new ERC404Holding[](instances.length);
        acc.tempERC1155 = new ERC1155Holding[](instances.length);
        // Worst case per ERC721 instance: every scanned line holds both a high bid and a creator deposit.
        acc.tempAuction =
            new AuctionPosition[](instances.length * MAX_AUCTION_LINES_PER_INSTANCE * AUCTION_POSITIONS_PER_LINE);

        for (uint256 i = 0; i < instances.length; i++) {
            _processPortfolioInstance(instances[i], user, acc);
        }

        erc404Holdings = new ERC404Holding[](acc.erc404Count);
        for (uint256 i = 0; i < acc.erc404Count; i++) {
            erc404Holdings[i] = acc.tempERC404[i];
        }

        erc1155Holdings = new ERC1155Holding[](acc.erc1155Count);
        for (uint256 i = 0; i < acc.erc1155Count; i++) {
            erc1155Holdings[i] = acc.tempERC1155[i];
        }

        auctionPositions = new AuctionPosition[](acc.auctionCount);
        for (uint256 i = 0; i < acc.auctionCount; i++) {
            auctionPositions[i] = acc.tempAuction[i];
        }

        vaultPositions = _getVaultPositions(user, vaultAddrs);

        totalClaimable = acc.totalClaimable;
        for (uint256 i = 0; i < vaultPositions.length; i++) {
            totalClaimable += vaultPositions[i].claimable;
        }
    }

    // slither-disable-next-line calls-loop
    function _processPortfolioInstance(address instance, address user, PortfolioAccumulator memory acc) private view {
        try this.readInstanceType(instance) returns (bytes32 typeHash) {
            try this.readInstanceInfo(instance) returns (IMasterRegistry.InstanceInfo memory info) {
                if (typeHash == TYPE_ERC404) {
                    ERC404Holding memory holding = _getERC404Holding(instance, user, info.name);
                    // A holding includes coin the user cannot transfer: a holder whose whole position is
                    // released escrow reads balanceOf == 0 while still owed `pendingEscrowRelease`.
                    if (
                        holding.tokenBalance > 0 || holding.stakedBalance > 0 || holding.coinBalance > 0
                            || holding.pendingEscrowRelease > 0
                    ) {
                        acc.tempERC404[acc.erc404Count++] = holding;
                        acc.totalClaimable += holding.pendingRewards;
                    }
                } else if (typeHash == TYPE_ERC1155) {
                    ERC1155Holding memory holding = _getERC1155Holding(instance, user, info.name);
                    if (holding.editionIds.length > 0) {
                        acc.tempERC1155[acc.erc1155Count++] = holding;
                    }
                } else if (typeHash == TYPE_ERC721) {
                    // Escrowed ETH, not a holding: it stays out of `acc.totalClaimable` by construction.
                    try this.erc721AuctionPositions(instance, user) returns (AuctionPosition[] memory found) {
                        for (uint256 p = 0; p < found.length; p++) {
                            found[p].name = info.name;
                            acc.tempAuction[acc.auctionCount++] = found[p];
                        }
                    } catch { }
                }
            } catch { }
        } catch { }
    }

    // ============ Internal Helpers ============

    /// @dev Returns the card for `instance`. Each source is read independently; a failed one leaves its
    ///      fields zero.
    // slither-disable-next-line calls-loop
    function _hydrateProject(address instance) internal view returns (ProjectCard memory card) {
        card.instance = instance;

        // 1. Registry info (if this fails, we still populate what we can from other sources)
        try this.readInstanceInfo(instance) returns (IMasterRegistry.InstanceInfo memory info) {
            card.name = info.name;
            card.metadataURI = info.metadataURI;
            card.creator = info.creator;
            card.registeredAt = info.registeredAt;
            card.factory = info.factory;
            card.vault = info.vaults.length > 0 ? info.vaults[info.vaults.length - 1] : address(0);
        } catch { }

        _hydrateContractURI(card);

        // 2–5 don't depend on step 1 succeeding — they use card fields or instance directly
        _hydrateFactory(card);
        _hydrateVault(card);
        _hydrateCardData(card);
        _hydrateFeatured(card);
    }

    /// @dev Overrides `card.metadataURI` with the instance's own ERC-7572 `contractURI()`, the source of
    ///      truth; the registry copy can drift.
    ///
    ///      Note: The registry copy stays when the type is unknown, the read fails, or the instance
    ///      returns an empty string, which means "nothing to say" rather than "no URI".
    // slither-disable-next-line calls-loop
    function _hydrateContractURI(ProjectCard memory card) private view {
        bytes32 typeHash;
        try this.readInstanceType(card.instance) returns (bytes32 t) {
            typeHash = t;
        } catch {
            return; // no discriminator → keep the registry value
        }

        if (typeHash == TYPE_ERC404 || typeHash == TYPE_ERC1155 || typeHash == TYPE_ERC721) {
            try this.readContractURI(card.instance) returns (string memory u) {
                if (bytes(u).length != 0) card.metadataURI = u;
            } catch { }
        }
        // Any other type: keep the registry copy — nothing is known about its metadata surface.
    }

    // slither-disable-next-line calls-loop
    function _hydrateFactory(ProjectCard memory card) private view {
        if (card.factory == address(0)) return;
        try this.readFactoryInfo(card.factory) returns (IMasterRegistry.FactoryInfo memory info) {
            card.contractType = info.contractType;
            card.factoryTitle = info.title;
        } catch { }
    }

    // slither-disable-next-line calls-loop
    function _hydrateVault(ProjectCard memory card) private view {
        if (card.vault == address(0)) return;
        try this.readVaultInfo(card.vault) returns (IMasterRegistry.VaultInfo memory info) {
            card.vaultName = info.name;
        } catch { }
    }

    // slither-disable-next-line calls-loop
    function _hydrateCardData(ProjectCard memory card) private view {
        // Dispatch on the instance's own type discriminator and read its existing public getters;
        // each type's card data is computed lens-side, so the size-locked instances carry no card getter.
        bytes32 typeHash;
        try this.readInstanceType(card.instance) returns (bytes32 t) {
            typeHash = t;
        } catch {
            // No discriminator: fall through to the ERC1155 path below, which is fully guarded (a
            // non-ERC1155 instance yields a zero card there).
        }

        if (typeHash == TYPE_ERC404) {
            // Atomic external self-call: any revert in the underlying reads yields a zero card, not a
            // batch revert (the batch loops call _hydrateProject unwrapped, so reads MUST be revert-safe).
            try this.erc404CardData(card.instance) returns (
                uint256 price, uint256 supply, uint256 max, bool active, uint256 opensAt
            ) {
                card.currentPrice = price;
                card.totalSupply = supply;
                card.maxSupply = max;
                card.isActive = active;
                card.opensAt = opensAt;
            } catch { }
        } else if (typeHash == TYPE_ERC721) {
            try this.erc721CardData(card.instance) returns (uint256 price, uint256 supply, uint256 max, bool active) {
                card.currentPrice = price;
                card.totalSupply = supply;
                card.maxSupply = max;
                card.isActive = active;
                // `opensAt` stays 0: `_startAuction` stamps `startTime` with `block.timestamp`, so an
                // auction never has a future start.
            } catch { }
        } else {
            // ERC1155: compute from edition storage directly.
            _hydrateERC1155CardData(card);
        }
    }

    /// @dev Returns the ERC404 bonding card for `instance`: `price` is the cost of the next NFT unit,
    ///      `active` whether a buy at this block would succeed, `opensAt` when one first could if still
    ///      ahead. External so the caller can try/catch it as one unit. Not for direct use.
    ///
    ///      Note: `max` is the buyable ceiling `maxSupply - liquidityReserve - freeMintAllocation * unit`,
    ///      past which the buy path reverts `ExceedsBonding()`, not raw `maxSupply`.
    function erc404CardData(address instance)
        external
        view
        returns (uint256 price, uint256 supply, uint256 max, bool active, uint256 opensAt)
    {
        IERC404Card c = IERC404Card(instance);
        supply = c.totalBondingSupply();
        uint256 unit_ = c.unit();
        uint256 maxSupply_ = c.maxSupply();
        uint256 reserved = c.liquidityReserve() + c.freeMintAllocation() * unit_;
        // Clamped rather than left to underflow: a configuration that reserves the whole supply has a
        // buyable ceiling of zero, and a revert here would blank the card.
        max = reserved >= maxSupply_ ? 0 : maxSupply_ - reserved;
        // Only an armed, ungraduated curve before its `bondingOpenTime` reports `opensAt`:
        // `setBondingActive` refuses until an open time is set, and graduation clears the flag.
        bool armed = c.bondingActive();
        bool graduated_ = c.graduated();
        uint256 openTime_ = c.bondingOpenTime();
        // `supply < max`: a curve bought out to the ceiling stays armed and ungraduated, yet every further
        // buy reverts ExceedsBonding().
        active = armed && !graduated_ && block.timestamp >= openTime_ && supply < max;
        if (armed && !graduated_ && block.timestamp < openTime_) opensAt = openTime_;
        if (unit_ > 0) {
            (uint256 k, uint256 pole, uint256 nf) = c.curveParams();
            price = BondingCurveMath.calculateCost(BondingCurveMath.Params(k, pole, nf), supply, unit_);
        }
    }

    /// @dev Returns the ERC721 auction card for `instance`: `price` is the first live line's high bid (or
    ///      `minBid` with no bids), `active` whether a live auction exists, `supply` the pieces minted, and
    ///      `max` 0 (unbounded). External so the caller can try/catch it as one unit. Not for direct use.
    function erc721CardData(address instance)
        external
        view
        returns (uint256 price, uint256 supply, uint256 max, bool active)
    {
        IERC721Card c = IERC721Card(instance);
        supply = uint256(c.nextTokenId()) - 1; // nextTokenId is 1-indexed; -1 = pieces minted
        max = 0; // open queue: no fixed cap (0 = unlimited, same convention as unlimited ERC1155)
        uint8 lineCount = c.lines();
        for (uint8 i = 0; i < lineCount; i++) {
            uint24 tokenId = c.getActiveAuction(i);
            if (tokenId == 0) continue; // no active auction on this line
            IERC721Card.Auction memory a = c.getAuction(tokenId);
            if (!a.settled && block.timestamp < a.endTime) {
                active = true;
                price = a.highBid > 0 ? a.highBid : a.minBid;
                break; // first live line sets the card price
            }
        }
    }

    /// @dev Returns every ETH escrow `user` holds in auction `instance`. External so the caller can
    ///      try/catch it as one unit. Not for direct use.
    ///
    ///      Note: Reads only each line's head, the one auction on a line that can hold a bid, so it is
    ///      complete for live or actionable escrow. Creator deposits queued behind a head are not listed.
    // slither-disable-next-line calls-loop,timestamp
    function erc721AuctionPositions(address instance, address user)
        external
        view
        returns (AuctionPosition[] memory positions)
    {
        IERC721Card c = IERC721Card(instance);
        address creator = c.owner();

        uint8 lineCount = c.lines();
        if (lineCount > MAX_AUCTION_LINES_PER_INSTANCE) lineCount = MAX_AUCTION_LINES_PER_INSTANCE;

        AuctionPosition[] memory temp = new AuctionPosition[](uint256(lineCount) * AUCTION_POSITIONS_PER_LINE);
        uint256 n;

        for (uint8 i = 0; i < lineCount; i++) {
            uint24 tokenId = c.getActiveAuction(i);
            if (tokenId == 0) continue; // no unsettled auction at this line's head
            IERC721Card.Auction memory a = c.getAuction(tokenId);
            if (a.settled || a.startTime == 0) continue; // settled, or queued and not running

            bool ended = block.timestamp >= a.endTime;
            bool hasBids = a.highBidder != address(0);

            // 1. High bidder: outbid bidders are refunded on the bid path, so only the current one has ETH here.
            if (hasBids && a.highBidder == user) {
                temp[n++] = _auctionPosition(instance, tokenId, a.highBid, false, a.endTime, ended, false);
            }

            // 2. Creator deposit — `minBid` is the queue deposit, refunded at settlement or reclaim.
            if (creator == user && a.minBid > 0) {
                temp[n++] =
                    _auctionPosition(instance, tokenId, a.minBid, true, a.endTime, ended && hasBids, ended && !hasBids);
            }
        }

        positions = new AuctionPosition[](n);
        for (uint256 j = 0; j < n; j++) {
            positions[j] = temp[j];
        }
    }

    /// @dev Builds one `erc721AuctionPositions` entry out of line, so the loop body does not carry the
    ///      struct's eight fields live on the stack alongside the loop's own locals.
    function _auctionPosition(
        address instance,
        uint256 tokenId,
        uint256 amount,
        bool isCreatorDeposit,
        uint256 endTime,
        bool settleable,
        bool reclaimable
    ) private pure returns (AuctionPosition memory) {
        return AuctionPosition({
            instance: instance,
            name: "",
            tokenId: tokenId,
            amount: amount,
            isCreatorDeposit: isCreatorDeposit,
            endTime: endTime,
            settleable: settleable,
            reclaimable: reclaimable
        });
    }

    // ============ Guarded External Readers ============
    //
    // Pass-throughs the hydration methods call as `try this.readX(...)` (see the contract header). Public
    // only because `this.` self-calls require it; calling one directly equals calling the target.

    /// @notice Guarded read of the featured queue window. Not for direct use.
    function readFeaturedInstances(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory instances, uint256 total)
    {
        return featuredQueueManager.getFeaturedInstances(offset, limit);
    }

    /// @notice Guarded read of an instance's featured-rental record. Not for direct use.
    function readRentalInfo(address instance)
        external
        view
        returns (address renter, uint256 effectiveRank, uint256 expiresAt, bool isActive)
    {
        return featuredQueueManager.getRentalInfo(instance);
    }

    /// @notice Guarded read of the registry's instance record. Not for direct use.
    function readInstanceInfo(address instance) external view returns (IMasterRegistry.InstanceInfo memory) {
        return masterRegistry.getInstanceInfo(instance);
    }

    /// @notice Guarded read of the registry's factory record. Not for direct use.
    function readFactoryInfo(address factory) external view returns (IMasterRegistry.FactoryInfo memory) {
        return masterRegistry.getFactoryInfoByAddress(factory);
    }

    /// @notice Guarded read of the registry's vault record. Not for direct use.
    function readVaultInfo(address vault) external view returns (IMasterRegistry.VaultInfo memory) {
        return masterRegistry.getVaultInfo(vault);
    }

    /// @notice Guarded read of an instance's type discriminator. Not for direct use.
    function readInstanceType(address instance) external view returns (bytes32) {
        return IInstanceLifecycle(instance).instanceType();
    }

    /// @notice Guarded read of an instance's ERC-7572 collection URI. Not for direct use.
    function readContractURI(address instance) external view returns (string memory) {
        return IContractURI(instance).contractURI();
    }

    /// @notice Guarded read of an ERC1155 instance's edition cursor. Not for direct use.
    function readNextEditionId(address instance) external view returns (uint256) {
        return IERC1155EditionReader(instance).nextEditionId();
    }

    /// @notice Guarded read of a single ERC1155 edition record. Not for direct use.
    function readEdition(address instance, uint256 editionId)
        external
        view
        returns (IERC1155EditionReader.Edition memory)
    {
        return IERC1155EditionReader(instance).getEdition(editionId);
    }

    /// @notice Guarded read of a single ERC1155 edition's live price. Not for direct use.
    function readEditionPrice(address instance, uint256 editionId) external view returns (uint256) {
        return IERC1155EditionReader(instance).getCurrentPrice(editionId);
    }

    /// @notice Guarded read of a single ERC1155 edition's close time. Not for direct use.
    /// @dev Reverts for an instance without the edition schedule; every caller treats that as 0.
    function readEditionCloseTime(address instance, uint256 editionId) external view returns (uint256) {
        return IERC1155EditionReader(instance).editionCloseTime(editionId);
    }

    /// @notice Guarded read of a single ERC1155 edition's per-wallet ceiling. Not for direct use.
    /// @dev Reverts for an instance without the edition schedule; every caller treats that as 0.
    function readEditionMaxPerWallet(address instance, uint256 editionId) external view returns (uint256) {
        return IERC1155EditionReader(instance).editionMaxPerWallet(editionId);
    }

    /// @notice Guarded read of an ERC404 instance's token balance for a user. Not for direct use.
    function readErc404Balance(address instance, address user) external view returns (uint256) {
        return IERC404Balance(instance).balanceOf(user);
    }

    /// @notice Guarded read of an ERC404 instance's units-per-NFT divisor. Not for direct use.
    function readErc404Unit(address instance) external view returns (uint256) {
        return IERC404Balance(instance).unit();
    }

    /// @notice Guarded read of a holder's coin across every tier band. Not for direct use.
    function readErc404CoinBalance(address instance, address user) external view returns (uint256) {
        return IERC404Balance(instance).coinBalanceOf(user);
    }

    /// @notice Guarded read of a holder's unclaimed released escrow. Not for direct use.
    function readErc404PendingEscrowRelease(address instance, address user) external view returns (uint256) {
        return IERC404Balance(instance).pendingEscrowRelease(user);
    }

    /// @notice Guarded read of the staking singleton an ERC404 instance is wired to. Not for direct use.
    function readStakingModule(address instance) external view returns (address) {
        return IERC404StakingHost(instance).stakingModule();
    }

    /// @notice Guarded read of the staking switch the singleton holds for `instance`. Not for direct use.
    function readStakingEnabled(address module, address instance) external view returns (bool) {
        return IERC404Staking(module).stakingEnabled(instance);
    }

    /// @notice Guarded read of a user's staked balance on an ERC404 instance. Not for direct use.
    function readStakedBalance(address module, address instance, address user) external view returns (uint256) {
        return IERC404Staking(module).stakedBalance(instance, user);
    }

    /// @notice Guarded read of a user's pending staking rewards on an ERC404 instance. Not for direct use.
    function readPendingRewards(address module, address instance, address user) external view returns (uint256) {
        return IERC404Staking(module).calculatePendingRewards(instance, user);
    }

    /// @notice Guarded read of an ERC1155 instance's edition id set. Not for direct use.
    function readAllEditionIds(address instance) external view returns (uint256[] memory) {
        return IERC1155Balance(instance).getAllEditionIds();
    }

    /// @notice Guarded read of a user's balance of one ERC1155 edition. Not for direct use.
    function readErc1155Balance(address instance, address user, uint256 editionId) external view returns (uint256) {
        return IERC1155Balance(instance).balanceOf(user, editionId);
    }

    /// @notice Guarded read of a user's benefactor shares in a vault. Not for direct use.
    function readVaultShares(address vault, address user) external view returns (uint256) {
        return IAlignmentVault(payable(vault)).getBenefactorShares(user);
    }

    /// @notice Guarded read of a user's benefactor contribution to a vault. Not for direct use.
    function readVaultContribution(address vault, address user) external view returns (uint256) {
        return IAlignmentVault(payable(vault)).getBenefactorContribution(user);
    }

    /// @notice Guarded read of a user's claimable amount in a vault. Not for direct use.
    function readVaultClaimable(address vault, address user) external view returns (uint256) {
        return IAlignmentVault(payable(vault)).calculateClaimableAmount(user);
    }

    // slither-disable-next-line calls-loop
    function _hydrateERC1155CardData(ProjectCard memory card) private view {
        try this.readNextEditionId(card.instance) returns (uint256 nextId) {
            // `catch` does not cover this frame: a 0 here would underflow `nextId - 1` and revert the batch.
            if (nextId == 0) return;
            uint256 count = nextId - 1;
            if (count == 0) return;
            if (count > MAX_EDITIONS_PER_CARD) count = MAX_EDITIONS_PER_CARD; // bound the loop, never OOG the batch
            uint256 floorPrice = type(uint256).max; // floor over editions that are OPEN
            uint256 nextOpenTime = type(uint256).max; // earliest openTime among editions still shut
            uint256 nextOpenPrice; // that edition's price, quoted when nothing is open yet
            uint256 totalMinted;
            uint256 maxSupply;
            bool isActive;
            bool hasUnlimited;
            bool hasOpenUnlimited;
            for (uint256 i = 1; i <= count; i++) {
                try this.readEdition(card.instance, i) returns (IERC1155EditionReader.Edition memory ed) {
                    // Floor of live prices: a partway-minted LIMITED_DYNAMIC edition's exceeds basePrice.
                    uint256 edPrice = ed.basePrice; // fallback = static floor if the live read reverts
                    try this.readEditionPrice(card.instance, i) returns (uint256 p) {
                        edPrice = p;
                    } catch { }
                    // Before `openTime` the mint paths revert EditionNotOpen(), past the close time
                    // EditionClosed(); either way the edition quotes no price and is not active. A failed
                    // close-time read means "never closes".
                    uint256 edCloseTime;
                    // slither-disable-next-line calls-loop
                    try this.readEditionCloseTime(card.instance, i) returns (uint256 t) {
                        edCloseTime = t;
                    } catch { }
                    bool closed = edCloseTime != 0 && block.timestamp >= edCloseTime;
                    bool open = !closed && block.timestamp >= ed.openTime;
                    if (open) {
                        if (edPrice < floorPrice) floorPrice = edPrice;
                    } else if (!closed && ed.openTime < nextOpenTime) {
                        // A closed edition is not the next one to open either: it is over.
                        nextOpenTime = ed.openTime;
                        nextOpenPrice = edPrice;
                    }
                    // These folds run in this frame, outside any `catch`: an instance reporting huge counts
                    // would overflow and revert the batch, so overflow abandons this card instead.
                    if (ed.minted > type(uint256).max - totalMinted) return;
                    totalMinted += ed.minted;
                    if (ed.supply == 0) {
                        hasUnlimited = true;
                        if (open) hasOpenUnlimited = true;
                    } else {
                        if (ed.supply > type(uint256).max - maxSupply) return; // see the fold note above
                        maxSupply += ed.supply;
                        if (open && ed.minted < ed.supply) isActive = true;
                    }
                } catch { }
            }
            if (hasUnlimited) maxSupply = 0; // unbounded whether or not it has opened yet
            // Active iff some edition is open and mintable. With nothing open, the price is the earliest
            // opener's, not 0: a scheduled drop is not a free one.
            card.currentPrice =
                floorPrice != type(uint256).max ? floorPrice : (nextOpenTime != type(uint256).max ? nextOpenPrice : 0);
            card.totalSupply = totalMinted;
            card.maxSupply = maxSupply;
            card.isActive = isActive || hasOpenUnlimited;
            // The earliest edition still shut, reported whether or not another edition is open.
            if (nextOpenTime != type(uint256).max) card.opensAt = nextOpenTime;
        } catch { }
    }

    /// @dev Sets the card's featured rank and expiry when the rental is active and the registry still
    ///      lists the instance.
    ///
    ///      Note: `getRentalInfo.isActive` says nothing about registry standing, and
    ///      `getProjectCardsBatch` skips the queue's liveness filter, so the liveness term is applied here.
    // slither-disable-next-line calls-loop,unused-return
    function _hydrateFeatured(ProjectCard memory card) private view {
        try this.readRentalInfo(card.instance) returns (address, uint256 rank, uint256 expires, bool active) {
            if (active && _registrySaysLive(card.instance)) {
                card.featuredRank = rank;
                card.featuredExpires = expires;
            }
        } catch { }
    }

    /// @dev Returns whether the registry lists `instance`, and true when the registry cannot answer.
    ///      Never reverts.
    ///
    ///      Note: A raw `staticcall` with a size guard, since a high-level call reverts on a malformed
    ///      return even inside `try`. Fails open: a broken registry must not strip every card's badge.
    // slither-disable-next-line calls-loop
    function _registrySaysLive(address instance) private view returns (bool) {
        address registry = address(masterRegistry);
        if (registry == address(0)) return true;

        (bool ok, bytes memory data) =
            registry.staticcall(abi.encodeWithSelector(IMasterRegistry.isRegisteredInstance.selector, instance));
        if (!ok || data.length < 32) return true;

        uint256 word;
        // solhint-disable-next-line no-inline-assembly
        assembly {
            word := mload(add(data, 0x20))
        }
        return word != 0;
    }

    /// @dev Returns `user`'s ERC404 holding in `instance`; any failed read leaves its fields zero.
    // slither-disable-next-line calls-loop
    function _getERC404Holding(address instance, address user, string memory name_)
        internal
        view
        returns (ERC404Holding memory holding)
    {
        holding.instance = instance;
        holding.name = name_;

        // Get token balance
        try this.readErc404Balance(instance, user) returns (uint256 balance) {
            holding.tokenBalance = balance;
            // Units-per-NFT is read live, as each instance sets its own.
            try this.readErc404Unit(instance) returns (uint256 unit_) {
                if (unit_ > 0) {
                    holding.nftBalance = balance / unit_; // round down: standard integer NFT count
                }
            } catch { }
        } catch { }

        // Escrowed coin, read from the instance rather than re-derived here, so the lens cannot disagree
        // with the instance's band accounting.
        try this.readErc404CoinBalance(instance, user) returns (uint256 coin) {
            holding.coinBalance = coin;
        } catch { }

        try this.readErc404PendingEscrowRelease(instance, user) returns (uint256 pending) {
            holding.pendingEscrowRelease = pending;
        } catch { }

        // Staking lives in the singleton the instance points at; no module leaves both fields zero.
        try this.readStakingModule(instance) returns (address module) {
            if (module != address(0)) {
                try this.readStakingEnabled(module, instance) returns (bool enabled) {
                    if (enabled) {
                        try this.readStakedBalance(module, instance, user) returns (uint256 staked) {
                            holding.stakedBalance = staked;
                        } catch { }

                        try this.readPendingRewards(module, instance, user) returns (uint256 pending) {
                            holding.pendingRewards = pending;
                        } catch { }
                    }
                } catch { }
            }
        } catch { }
    }

    /// @dev Returns `user`'s non-zero ERC1155 edition balances in `instance`.
    // slither-disable-next-line calls-loop
    function _getERC1155Holding(address instance, address user, string memory name_)
        internal
        view
        returns (ERC1155Holding memory holding)
    {
        holding.instance = instance;
        holding.name = name_;

        // Get all edition IDs
        try this.readAllEditionIds(instance) returns (uint256[] memory editionIds) {
            // Single pass: record the edition id alongside its balance for every non-zero holding,
            // then trim. Avoids a second balanceOf sweep over the same editions.
            uint256[] memory tempIds = new uint256[](editionIds.length);
            uint256[] memory tempBalances = new uint256[](editionIds.length);
            uint256 nonZeroCount = 0;

            for (uint256 i = 0; i < editionIds.length; i++) {
                try this.readErc1155Balance(instance, user, editionIds[i]) returns (uint256 balance) {
                    if (balance > 0) {
                        tempIds[nonZeroCount] = editionIds[i];
                        tempBalances[nonZeroCount] = balance;
                        nonZeroCount++;
                    }
                } catch { }
            }

            // Trim to non-zero balances
            if (nonZeroCount > 0) {
                holding.editionIds = new uint256[](nonZeroCount);
                holding.balances = new uint256[](nonZeroCount);

                for (uint256 i = 0; i < nonZeroCount; i++) {
                    holding.editionIds[i] = tempIds[i];
                    holding.balances[i] = tempBalances[i];
                }
            }
        } catch { }
    }

    /// @dev Returns `user`'s positions in `vaultAddrs` with non-zero shares.
    // slither-disable-next-line calls-loop
    function _getVaultPositions(address user, address[] calldata vaultAddrs)
        internal
        view
        returns (VaultPosition[] memory positions)
    {
        VaultPosition[] memory tempPositions = new VaultPosition[](vaultAddrs.length);
        uint256 positionCount = 0;

        for (uint256 i = 0; i < vaultAddrs.length; i++) {
            address vaultAddr = vaultAddrs[i];

            try this.readVaultShares(vaultAddr, user) returns (uint256 shares) {
                if (shares > 0) {
                    // slither-disable-next-line uninitialized-local
                    VaultPosition memory pos;
                    pos.vault = vaultAddr;
                    pos.shares = shares;

                    // Get vault name
                    try this.readVaultInfo(vaultAddr) returns (IMasterRegistry.VaultInfo memory info) {
                        pos.name = info.name;
                    } catch { }

                    // Get contribution
                    try this.readVaultContribution(vaultAddr, user) returns (uint256 contribution) {
                        pos.contribution = contribution;
                    } catch { }

                    // Get claimable
                    try this.readVaultClaimable(vaultAddr, user) returns (uint256 claimable) {
                        pos.claimable = claimable;
                    } catch { }

                    tempPositions[positionCount++] = pos;
                }
            } catch { }
        }

        // Trim to actual size
        positions = new VaultPosition[](positionCount);
        for (uint256 i = 0; i < positionCount; i++) {
            positions[i] = tempPositions[i];
        }
    }

    // ============ ERC1155 Edition Queries ============

    struct EditionView {
        uint256 id;
        string pieceTitle;
        uint256 basePrice;
        uint256 currentPrice;
        uint256 supply;
        uint256 minted;
        string metadataURI;
        IERC1155EditionReader.PricingModel pricingModel;
        uint256 priceIncreaseRate;
        uint256 openTime;
        /// @dev 0 = never closes, which is also what an instance without the schedule reads as.
        uint256 closeTime;
        /// @dev 0 = no ceiling on what one wallet may take.
        uint256 maxPerWallet;
    }

    /// @dev Returns editions `startId..endId` (1-indexed, inclusive) of ERC1155 `instance`. Reverts if the
    ///      range is empty or past the last edition. A failed edition read yields an entry with only its id.
    function getERC1155EditionsBatch(address instance, uint256 startId, uint256 endId)
        external
        view
        returns (EditionView[] memory result)
    {
        IERC1155EditionReader reader = IERC1155EditionReader(instance);
        uint256 maxEditionId = reader.nextEditionId() - 1;
        require(startId >= 1 && startId <= maxEditionId, "invalid startId");
        require(endId >= startId && endId <= maxEditionId, "invalid endId");

        result = new EditionView[](endId - startId + 1);
        for (uint256 i = 0; i < result.length; i++) {
            uint256 editionId = startId + i;
            // slither-disable-next-line calls-loop
            try this.readEdition(instance, editionId) returns (IERC1155EditionReader.Edition memory ed) {
                uint256 currentPrice;
                // slither-disable-next-line calls-loop
                try this.readEditionPrice(instance, editionId) returns (uint256 price) {
                    currentPrice = price;
                } catch { }
                // An instance without the edition schedule answers neither; zero is the truth there.
                uint256 closeTime;
                // slither-disable-next-line calls-loop
                try this.readEditionCloseTime(instance, editionId) returns (uint256 t) {
                    closeTime = t;
                } catch { }
                uint256 maxPerWallet;
                // slither-disable-next-line calls-loop
                try this.readEditionMaxPerWallet(instance, editionId) returns (uint256 m) {
                    maxPerWallet = m;
                } catch { }
                result[i] = EditionView({
                    id: ed.id,
                    pieceTitle: ed.pieceTitle,
                    basePrice: ed.basePrice,
                    currentPrice: currentPrice,
                    supply: ed.supply,
                    minted: ed.minted,
                    metadataURI: ed.metadataURI,
                    pricingModel: IERC1155EditionReader.PricingModel(uint8(ed.pricingModel)),
                    priceIncreaseRate: ed.priceIncreaseRate,
                    openTime: ed.openTime,
                    closeTime: closeTime,
                    maxPerWallet: maxPerWallet
                });
            } catch {
                result[i].id = editionId;
            }
        }
    }

    // ============ Admin Functions ============

    /// @dev Replaces each non-zero registry pointer; the third argument is ignored. Owner-only.
    ///      Emits a {RegistriesUpdated} event.
    function setRegistries(
        address _masterRegistry,
        address _featuredQueueManager,
        address /* _globalMessageRegistry (deprecated, ignored) */
    )
        external
        onlyOwner
    {
        if (_masterRegistry != address(0)) {
            masterRegistry = IMasterRegistry(_masterRegistry);
        }
        if (_featuredQueueManager != address(0)) {
            featuredQueueManager = IFeaturedQueueManager(_featuredQueueManager);
        }
        emit RegistriesUpdated(address(masterRegistry), address(featuredQueueManager));
    }
}
