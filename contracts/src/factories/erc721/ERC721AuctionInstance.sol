// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC721 } from "solady/tokens/ERC721.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";

import { IGlobalMessageRegistry } from "../../registry/interfaces/IGlobalMessageRegistry.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { IInstanceLifecycle, TYPE_ERC721, STATE_ACTIVE } from "../../interfaces/IInstanceLifecycle.sol";

// ── ERC721AuctionInstance errors ──────────────────────────────────────────────
error InvalidAddress();
error InvalidName();
error InvalidSymbol();
error InvalidLines();
error InvalidDuration();
error InvalidTimeBuffer();
error InvalidBidIncrement();
error DepositRequired();
error URIRequired();
error AuctionDoesNotExist();
error AuctionNotStarted();
error AuctionAlreadySettled();
error AuctionNotEnded();
error AuctionExpired();
error BidBelowMinimum();
error BidTooLow();
error NoBids();
error HasBids();
error NoFeesToClaim();
error TokenDoesNotExist();
error InvalidLine();
error Unauthorized();

/**
 * @title ERC721AuctionInstance
 * @notice ERC721 contract with built-in English auction mechanics for 1/1 artists.
 *         Artists queue pieces with metadata and ETH deposits, buyers bid in English auctions.
 * @dev Note:
 *      - Pieces are assigned round-robin to 1-3 parallel auction lines; each line runs its queue head.
 *      - Auction parameters are immutable after creation.
 *      - The winning bid splits 1% protocol / 19% vault / 80% creator. While the vault's target is
 *        de-curated, the vault cut goes to the creator. Invariant: de-curation may destroy value but
 *        never routes it to `protocolTreasury`.
 *      - The contract escrows queued deposits and live high bids, so vault fees are forwarded to the
 *        owner as a measured balance delta, never a reported figure.
 */
contract ERC721AuctionInstance is ERC721, Ownable, ReentrancyGuard, IInstanceLifecycle {
    // ============ Types ============

    struct Auction {
        uint24 tokenId;
        string tokenURI;
        uint256 minBid; // Creator's deposit = minimum bid
        address highBidder;
        uint256 highBid;
        uint40 startTime;
        uint40 endTime;
        bool settled;
    }

    // ============ Immutable Config ============

    IAlignmentVault public vault;
    /// @notice The vault bound at construction. Immutable, so the vault family checked at settlement
    ///         is the one buyers paid in against even after `vault` migrates.
    address public immutable genesisVault;
    // slither-disable-next-line immutable-states
    IMasterRegistry public masterRegistry;
    address public immutable protocolTreasury;
    IGlobalMessageRegistry public immutable globalMessageRegistry;
    uint8 public immutable lines;
    uint40 public immutable baseDuration;
    uint40 public immutable timeBuffer;
    uint256 public immutable bidIncrement;
    address public immutable weth;

    // ============ State Variables ============

    string private _name;
    string private _symbol;
    /// @notice ERC-7572 collection-level metadata URI. Single source of truth for this instance's
    ///         collection metadata as read by marketplaces and indexers.
    string public contractURI;

    // Next token ID to be assigned when queuing a piece (1-indexed)
    uint24 public nextTokenId;

    // Per-line queues: lineIndex => array of tokenIds in queue order
    mapping(uint8 => uint24[]) public lineQueues;
    // Per-line: index of next piece to activate from the queue
    mapping(uint8 => uint256) public lineQueueHead;

    // Token data
    mapping(uint24 => Auction) public auctions;
    mapping(uint24 => string) private _tokenURIs;
    // slither-disable-next-line immutable-states
    address public factory;
    bool public agentDelegationEnabled;

    /// @dev Vault cuts that could not be sent (vault reverted). Retry via flushPendingVaultCut().
    uint256 public pendingVaultCut;

    // ============ Events ============

    event PieceQueued(uint24 indexed tokenId, uint8 indexed line, uint256 minBid, string tokenURI);
    event AuctionStarted(uint24 indexed tokenId, uint40 startTime, uint40 endTime);
    event BidPlaced(uint24 indexed tokenId, address indexed bidder, uint256 amount);
    event AuctionSettled(uint24 indexed tokenId, address indexed winner, uint256 amount);
    event UnsoldReclaimed(uint24 indexed tokenId, uint256 creatorRefund, uint256 protocolCut);
    event AgentDelegationChanged(bool enabled);
    event VaultContributionFailed(address indexed vault, uint256 amount);
    /// @dev Emitted when a stashed tithe is re-sent to the vault by `flushPendingVaultCut`. Pairs with
    ///      `VaultContributionFailed` so a reader summing the two arrives at the live `pendingVaultCut`.
    event VaultContributionRetried(address indexed vault, uint256 amount);
    /// @notice A settlement's vault cut went to the creator because `vault` is not registered.
    event VaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @notice A stashed vault cut went to the creator on retry because `vault` is not registered.
    /// @dev A topic apart from {VaultCutReturnedToCreator}, so a report summing both does not count a
    ///      cut stashed once and returned later twice.
    event PendingVaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    event ContractURIUpdated();

    // ============ Constructor ============

    struct ConstructorParams {
        address vault;
        address protocolTreasury;
        address owner;
        string name;
        string symbol;
        string metadataURI;
        uint8 lines;
        uint40 baseDuration;
        uint40 timeBuffer;
        uint256 bidIncrement;
        address globalMessageRegistry;
        address masterRegistry;
        address factory;
        address weth;
    }

    constructor(ConstructorParams memory p) {
        if (p.vault == address(0)) revert InvalidAddress();
        if (p.protocolTreasury == address(0)) revert InvalidAddress();
        if (p.owner == address(0)) revert InvalidAddress();
        if (p.globalMessageRegistry == address(0)) revert InvalidAddress();
        if (bytes(p.name).length == 0) revert InvalidName();
        if (bytes(p.symbol).length == 0) revert InvalidSymbol();
        if (p.lines < 1 || p.lines > 3) revert InvalidLines();
        if (p.baseDuration == 0) revert InvalidDuration();
        // A late bid resets `endTime` to `block.timestamp + timeBuffer`, and a bid has no exit before
        // `endTime`, so an unbounded buffer could lock a bidder's ETH for decades. Capped at one
        // `baseDuration`.
        if (p.timeBuffer == 0 || p.timeBuffer > p.baseDuration) revert InvalidTimeBuffer();
        if (p.bidIncrement == 0) revert InvalidBidIncrement();

        _initializeOwner(p.owner);
        vault = IAlignmentVault(payable(p.vault));
        genesisVault = p.vault;
        masterRegistry = IMasterRegistry(p.masterRegistry);
        protocolTreasury = p.protocolTreasury;
        _name = p.name;
        _symbol = p.symbol;
        contractURI = p.metadataURI;
        lines = p.lines;
        baseDuration = p.baseDuration;
        timeBuffer = p.timeBuffer;
        bidIncrement = p.bidIncrement;
        globalMessageRegistry = IGlobalMessageRegistry(p.globalMessageRegistry);
        factory = p.factory;
        weth = p.weth;
        nextTokenId = 1;
    }

    /// @notice Update the ERC-7572 collection metadata URI. Owner-only.
    function setContractURI(string calldata uri) external onlyOwner {
        contractURI = uri;
        emit ContractURIUpdated();
    }

    /// @notice Called by factory to enable delegation for agent-created instances
    function setAgentDelegationFromFactory() external {
        if (msg.sender != factory) revert Unauthorized();
        agentDelegationEnabled = true;
    }

    /// @notice Toggle agent delegation for this instance
    function setAgentDelegation(bool enabled) external onlyOwner {
        agentDelegationEnabled = enabled;
        emit AgentDelegationChanged(enabled);
    }

    function getGlobalMessageRegistry() external view returns (address) {
        return address(globalMessageRegistry);
    }

    // ── IInstanceLifecycle ─────────────────────────────────────────────────────

    function instanceType() external pure override returns (bytes32) {
        return TYPE_ERC721;
    }

    // ============ ERC721 Overrides ============

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        if (!_exists(tokenId)) revert TokenDoesNotExist();
        return _tokenURIs[uint24(tokenId)];
    }

    // ============ Piece Queuing ============

    /// @dev Queues a piece with metadata `_tokenURI`; `msg.value` is the creator's deposit and minimum
    ///      bid. Starts the auction if its round-robin line is idle. Owner, or an approved agent while
    ///      delegation is enabled. Reverts with no deposit or an empty URI. Emits {PieceQueued}.
    function queuePiece(string calldata _tokenURI) external payable nonReentrant {
        if (msg.sender == owner()) {
            // Owner always allowed
        } else if (agentDelegationEnabled && masterRegistry.isAgent(msg.sender)) {
            // Approved agent with delegation enabled
        } else {
            revert Unauthorized();
        }
        if (msg.value == 0) revert DepositRequired();
        if (bytes(_tokenURI).length == 0) revert URIRequired();

        uint24 tokenId = nextTokenId++;
        if (tokenId == 1) emit StateChanged(STATE_ACTIVE);
        uint8 line = uint8((tokenId - 1) % lines);

        auctions[tokenId] = Auction({
            tokenId: tokenId,
            tokenURI: _tokenURI,
            minBid: msg.value,
            highBidder: address(0),
            highBid: 0,
            startTime: 0,
            endTime: 0,
            settled: false
        });
        _tokenURIs[tokenId] = _tokenURI;

        // Add to line queue
        lineQueues[line].push(tokenId);

        emit PieceQueued(tokenId, line, msg.value, _tokenURI);

        // If this is the only piece in the queue for this line, start it
        if (lineQueues[line].length - lineQueueHead[line] == 1) {
            _startAuction(tokenId);
        }
    }

    // ============ Bidding ============

    /// @dev Bids `msg.value` on live auction `tokenId`: the first bid must meet `minBid`, later ones beat
    ///      the high bid by `bidIncrement`. Refunds the previous bidder and extends a late-bid auction to
    ///      `timeBuffer` from now. Posts `messageData`, if any. Emits {BidPlaced}.
    // slither-disable-next-line timestamp
    function createBid(uint24 tokenId, bytes calldata messageData) external payable nonReentrant {
        Auction storage auction = auctions[tokenId];
        if (auction.tokenId == 0) revert AuctionDoesNotExist();
        if (auction.startTime == 0) revert AuctionNotStarted();
        if (auction.settled) revert AuctionAlreadySettled();
        if (block.timestamp >= auction.endTime) revert AuctionExpired();

        if (auction.highBidder == address(0)) {
            // First bid must meet minimum
            if (msg.value < auction.minBid) revert BidBelowMinimum();
        } else {
            // Subsequent bids must exceed current by increment
            if (msg.value < auction.highBid + bidIncrement) revert BidTooLow();
        }

        // Refund previous bidder
        address previousBidder = auction.highBidder;
        uint256 previousBid = auction.highBid;

        auction.highBidder = msg.sender;
        auction.highBid = msg.value;

        if (previousBidder != address(0)) {
            SafeTransferLib.forceSafeTransferETH(previousBidder, previousBid);
        }

        // Anti-snipe: extend if bid is within timeBuffer of end
        if (auction.endTime - block.timestamp < timeBuffer) {
            auction.endTime = uint40(block.timestamp) + timeBuffer;
        }

        // `postForAction` refuses a revoked instance, so the message is skipped rather than reverting
        // the bid. Every other `postForAction` revert still reverts the bid.
        if (messageData.length > 0 && masterRegistry.isInstanceFromApprovedFactory(address(this))) {
            globalMessageRegistry.postForAction(msg.sender, address(this), messageData);
        }

        emit BidPlaced(tokenId, msg.sender, msg.value);
    }

    // ============ Settlement ============

    /// @dev Settles ended auction `tokenId` with bids: mints to the winner, refunds the creator deposit,
    ///      splits the winning bid, and starts the line's next piece. Permissionless. Emits {AuctionSettled}.
    // slither-disable-next-line arbitrary-send-eth,reentrancy-benign,reentrancy-eth,timestamp
    function settleAuction(uint24 tokenId) external nonReentrant {
        Auction storage auction = auctions[tokenId];
        if (auction.tokenId == 0) revert AuctionDoesNotExist();
        if (auction.startTime == 0) revert AuctionNotStarted();
        if (auction.settled) revert AuctionAlreadySettled();
        if (block.timestamp < auction.endTime) revert AuctionNotEnded();
        if (auction.highBidder == address(0)) revert NoBids();

        auction.settled = true;

        // Plain `_mint`, not `_safeMint`: a winner whose `onERC721Received` reverts must not freeze the
        // line and every queued deposit behind it.
        _mint(auction.highBidder, tokenId);

        // Force-transfer, so an owner that rejects ETH cannot block settlement.
        SafeTransferLib.forceSafeTransferETH(owner(), auction.minBid);

        // The split is the same for every vault family; the family read only reverts
        // `UnknownVaultFamily` for an unclassified `genesisVault`.
        RevenueSplitLib.isLiquidityFamily(IAlignmentVault(payable(genesisVault)).vaultType());
        RevenueSplitLib.Split memory s = RevenueSplitLib.split(auction.highBid);

        if (s.protocolCut > 0 && protocolTreasury != address(0)) {
            // force-transfer so a reverting treasury cannot brick the line (matches vaultCut hardening)
            SafeTransferLib.forceSafeTransferETH(protocolTreasury, s.protocolCut);
        }

        // De-curated vault: the cut folds into the creator's remainder (see the header invariant). A
        // registered vault that reverts has the cut stashed in `pendingVaultCut` for retry.
        if (s.vaultCut > 0 && !masterRegistry.isVaultRegistered(address(vault))) {
            s.remainder += s.vaultCut;
            emit VaultCutReturnedToCreator(address(vault), owner(), s.vaultCut);
        } else {
            try vault.receiveContribution{ value: s.vaultCut }(Currency.wrap(address(0)), s.vaultCut, address(this)) { }
            catch {
                pendingVaultCut += s.vaultCut;
                emit VaultContributionFailed(address(vault), s.vaultCut);
            }
        }
        SmartTransferLib.smartTransferETH(owner(), s.remainder, weth);

        emit AuctionSettled(tokenId, auction.highBidder, auction.highBid);

        // Advance line to next queued piece
        _advanceLine(tokenId);
    }

    // ============ Unsold Reclaim ============

    /// @dev Closes ended no-bid auction `tokenId` without minting: refunds `owner()` the deposit less a
    ///      1% protocol cut (none when the treasury is unset) and starts the line's next piece. Emits
    ///      {UnsoldReclaimed}.
    ///
    ///      Note: Permissionless so no ended piece can freeze its line; the refund goes to `owner()`
    ///      whoever calls.
    // slither-disable-next-line timestamp
    function reclaimUnsold(uint24 tokenId) external nonReentrant {
        Auction storage auction = auctions[tokenId];
        if (auction.tokenId == 0) revert AuctionDoesNotExist();
        if (auction.startTime == 0) revert AuctionNotStarted();
        if (auction.settled) revert AuctionAlreadySettled();
        if (block.timestamp < auction.endTime) revert AuctionNotEnded();
        if (auction.highBidder != address(0)) revert HasBids();

        auction.settled = true;

        uint256 deposit = auction.minBid;
        uint256 protocolCut = deposit / 100;
        uint256 creatorRefund = deposit - protocolCut;

        if (protocolCut > 0 && protocolTreasury != address(0)) {
            // force-transfer so a reverting treasury cannot brick the line
            SafeTransferLib.forceSafeTransferETH(protocolTreasury, protocolCut);
        } else {
            // treasury unset: no cut is taken, refund the full deposit to the creator
            creatorRefund = deposit;
        }
        // force-transfer so a non-receiving owner cannot strand the refund or freeze the line
        SafeTransferLib.forceSafeTransferETH(owner(), creatorRefund);

        emit UnsoldReclaimed(tokenId, creatorRefund, protocolCut);

        // Advance line to next queued piece
        _advanceLine(tokenId);
    }

    // ============ Vault Fee Claiming ============

    /// @dev Claims `vault`'s fees and forwards the ETH received to the owner; returns that amount.
    ///      Owner-only. Reverts {NoFeesToClaim} if nothing arrived.
    // slither-disable-next-line unused-return
    function claimVaultFees() external onlyOwner nonReentrant returns (uint256 totalClaimed) {
        // The balance delta, not the vault's return value, so escrow is never paid out on a report.
        uint256 before = address(this).balance;
        vault.claimFees();
        totalClaimed = address(this).balance - before;
        if (totalClaimed == 0) revert NoFeesToClaim();
        SmartTransferLib.smartTransferETH(owner(), totalClaimed, weth);
    }

    /// @dev Re-sends {pendingVaultCut} to `vault`, or pays it to the creator if `vault` is not
    ///      registered. Permissionless. Reverts {NoFeesToClaim} if nothing is pending. Emits
    ///      {VaultContributionRetried} or {PendingVaultCutReturnedToCreator}.
    function flushPendingVaultCut() external nonReentrant {
        uint256 pending = pendingVaultCut;
        if (pending == 0) revert NoFeesToClaim();
        pendingVaultCut = 0;
        if (!masterRegistry.isVaultRegistered(address(vault))) {
            SmartTransferLib.smartTransferETH(owner(), pending, weth);
            emit PendingVaultCutReturnedToCreator(address(vault), owner(), pending);
        } else {
            vault.receiveContribution{ value: pending }(Currency.wrap(address(0)), pending, address(this));
            emit VaultContributionRetried(address(vault), pending);
        }
    }

    /// @notice Migrate to a new vault. New vault must share this instance's alignment target.
    /// @dev Updates local active vault and appends to registry vault array.
    function migrateVault(address newVault) external onlyOwner {
        vault = IAlignmentVault(payable(newVault));
        masterRegistry.migrateVault(address(this), newVault);
    }

    /// @dev Claims fees from every vault the registry lists for this instance and forwards the balance
    ///      delta to the owner. Owner-only.
    ///
    ///      Note: A vault's revert is swallowed, since some vaults (AlignmentEndowmentVault) revert
    ///      `claimFees()` and one must not block the rest.
    // slither-disable-next-line calls-loop,unused-return
    function claimAllFees() external onlyOwner nonReentrant {
        uint256 before = address(this).balance;
        address[] memory allVaults = masterRegistry.getInstanceVaults(address(this));
        for (uint256 i = 0; i < allVaults.length; i++) {
            try IAlignmentVault(payable(allVaults[i])).claimFees() { } catch { }
        }
        uint256 delta = address(this).balance - before;
        if (delta > 0) SmartTransferLib.smartTransferETH(owner(), delta, weth);
    }

    // ============ Internal Helpers ============

    function _startAuction(uint24 tokenId) internal {
        Auction storage auction = auctions[tokenId];
        auction.startTime = uint40(block.timestamp);
        auction.endTime = uint40(block.timestamp) + baseDuration;

        emit AuctionStarted(tokenId, auction.startTime, auction.endTime);
    }

    function _advanceLine(uint24 tokenId) internal {
        uint8 line = uint8((tokenId - 1) % lines);
        lineQueueHead[line]++;

        // Start next auction if queue has more pieces
        if (lineQueueHead[line] < lineQueues[line].length) {
            uint24 nextId = lineQueues[line][lineQueueHead[line]];
            _startAuction(nextId);
        }
    }

    // ============ View Functions ============

    /// @dev Returns the unsettled head of 0-based `line`, or 0 if none. Reverts {InvalidLine}.
    function getActiveAuction(uint8 line) external view returns (uint24 tokenId) {
        if (line >= lines) revert InvalidLine();
        uint256 head = lineQueueHead[line];
        if (head >= lineQueues[line].length) return 0;
        uint24 id = lineQueues[line][head];
        if (auctions[id].settled) return 0;
        return id;
    }

    /// @dev Returns the pieces on `line` not yet settled or reclaimed, head included. Reverts {InvalidLine}.
    function getQueueLength(uint8 line) external view returns (uint256 remaining) {
        if (line >= lines) revert InvalidLine();
        return lineQueues[line].length - lineQueueHead[line];
    }

    /// @dev Returns the auction record of `tokenId`. Reverts {AuctionDoesNotExist}.
    // slither-disable-next-line incorrect-equality,timestamp
    function getAuction(uint24 tokenId) external view returns (Auction memory) {
        if (auctions[tokenId].tokenId == 0) revert AuctionDoesNotExist();
        return auctions[tokenId];
    }

    // Accepts ETH pushed by vaults.
    receive() external payable { }
}
