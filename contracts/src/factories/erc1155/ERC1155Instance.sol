// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "solady/auth/Ownable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { IDynamicPricingModule } from "./interfaces/IDynamicPricingModule.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { IGlobalMessageRegistry } from "../../registry/interfaces/IGlobalMessageRegistry.sol";
import { IGatingModule, GatingScope } from "../../gating/IGatingModule.sol";

// ── Free mint errors ─────────────────────────────────────────────────────────
error FreeMintDisabled();
error FreeMintAlreadyClaimed();
error FreeMintExhausted();
error FreeMintExceedsSupply();

// ── ERC1155Instance errors ───────────────────────────────────────────────────
error InvalidName();
error InvalidAddress();
error Unauthorized();
error AmountMustBePositive();
error EditionNotFound();
error EditionNotOpen();
error EditionClosed();
error EditionSoldOut();
error ExceedsWalletLimit();
error InvalidCloseTime();
error EditionAlreadyMinted();
error ExceedsSupply();
error ExceedsMaxCost();
error InsufficientPayment();
error InsufficientBalance();
error InvalidTitle();
error InvalidPrice();
error UnlimitedMustHaveZeroSupply();
error LimitedMustHavePositiveSupply();
error DynamicPricingRequiresIncreaseRate();
error EditionLimitReached();
error NoFeesToClaim();
error NoPendingVaultCut();
error LengthMismatch();
error GatingCheckFailed();
error ERC1155RejectedTokens();
error NoDynamicPricingModule();
error OnlyFactory();
error AlreadyInitialized();
/// @dev The clone guard, distinct from `AlreadyInitialized` (the free-mint setup one-shot).
error InstanceAlreadyInitialized();
import { Currency } from "v4-core/types/Currency.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { IInstanceLifecycle, TYPE_ERC1155, STATE_MINTING } from "../../interfaces/IInstanceLifecycle.sol";

/// @title ERC1155Instance
/// @notice An open-edition ERC1155 collection, cloned per creator, whose mint proceeds split
/// 1% protocol / 19% alignment vault / 80% creator on withdraw.
///
/// @dev Note:
/// - Editions are unlimited (fixed price), limited fixed, or limited dynamic (priced by
///   `dynamicPricingModule`), each with an optional open time, close time and per-wallet ceiling.
/// - Invariant: `pendingVaultCut <= address(this).balance`.
/// - De-curation of the vault's alignment target may destroy value; it MUST NOT transfer value to
///   the protocol. No `isVaultRegistered`-false branch routes to `protocolTreasury`.
/// - Force-fed ETH cannot reach the creator: {withdraw} is capped at `totalProceeds - totalWithdrawn`.
// slither-disable-next-line missing-inheritance
contract ERC1155Instance is Ownable, ReentrancyGuard, IInstanceLifecycle {
    // ============ Types ============

    enum PricingModel {
        UNLIMITED, // Unlimited supply, fixed price
        LIMITED_FIXED, // Limited supply, fixed price
        LIMITED_DYNAMIC // Limited supply, exponential price increase
    }

    /// @dev All addresses wired at initialization, passed as one struct to keep {initialize} under
    /// the stack-depth limit without via-ir.
    struct InstanceInit {
        address globalMessageRegistry;
        address protocolTreasury;
        address masterRegistry;
        address gatingModule;
        address dynamicPricingModule;
        address weth;
    }

    struct Edition {
        uint256 id;
        string pieceTitle;
        uint256 basePrice; // Base price for dynamic pricing
        uint256 supply; // 0 = unlimited
        uint256 minted;
        string metadataURI;
        PricingModel pricingModel;
        uint256 priceIncreaseRate; // For dynamic pricing (basis points, e.g., 100 = 1%)
        uint256 openTime; // Unix timestamp; 0 = open immediately
    }

    // ============ State Variables ============

    string public name;
    /// @dev Optional collection symbol (ERC1155 has no standard symbol; empty allowed).
    string public symbol;
    /// @dev ERC-7572 collection-level metadata URI, read by marketplaces and indexers.
    string public contractURI;
    // slither-disable-next-line immutable-states
    address public creator;
    // slither-disable-next-line immutable-states
    address public factory;
    IAlignmentVault public vault;
    /// @dev The vault bound at initialization, which settlement classifies against even after
    /// `vault` is migrated.
    ///
    /// Note: Per-collection values are storage, not immutables, because every EIP-1167 clone shares
    /// the implementation's runtime code; {initialize} writes them once.
    address public genesisVault;
    // slither-disable-next-line immutable-states
    IMasterRegistry public masterRegistry;
    IGlobalMessageRegistry public globalMessageRegistry;
    address public protocolTreasury;
    address public weth;

    // Customization
    string public styleUri;

    mapping(uint256 => Edition) public editions;
    mapping(address => mapping(uint256 => uint256)) public balanceOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    // slither-disable-next-line immutable-states
    IGatingModule public gatingModule;
    // slither-disable-next-line immutable-states
    IDynamicPricingModule public dynamicPricingModule;

    // Free mint, per edition: each edition carries its own allocation, claim counter and per-user
    // claimed flag. A wallet may claim one free token per edition, and editions' allocations are
    // independent. `gatingScope` is collection-level.
    mapping(uint256 => uint256) public freeMintAllocation;
    mapping(uint256 => uint256) public freeMintsClaimed;
    mapping(uint256 => mapping(address => bool)) public freeMintClaimed;
    GatingScope public gatingScope;
    bool private _freeMintInitialized;
    bool public agentDelegationEnabled;

    // The schedule lives in side mappings, not in `Edition`, because `QueryAggregator` decodes
    // {getEdition} against its own copy of that struct.
    /// @dev Unix timestamp at which an edition stops minting, exclusive; 0 = never closes.
    mapping(uint256 => uint256) public editionCloseTime;
    /// @dev Most tokens of an edition one wallet may mint, paid and free together; 0 = no ceiling.
    mapping(uint256 => uint256) public editionMaxPerWallet;
    /// @dev Tokens of an edition a wallet has minted, paid and free together.
    ///
    /// Note: Not `balanceOf`: a balance falls on transfer, so a ceiling read off it would let one
    /// wallet take the whole edition by emptying itself between mints.
    mapping(uint256 => mapping(address => uint256)) public editionMintedBy;

    uint256 public nextEditionId;
    uint256 public totalProceeds; // Total ETH collected from mints
    uint256 public totalWithdrawn; // Total ETH passed to withdraw() (prevents double-withdrawal and force-feed attacks)
    /// @dev Vault cuts whose push failed, held here for {retryVaultContribution} and never
    /// withdrawable as creator proceeds.
    uint256 public pendingVaultCut;

    // Events
    event TransferSingle(address indexed operator, address indexed from, address indexed to, uint256 id, uint256 value);

    event TransferBatch(
        address indexed operator, address indexed from, address indexed to, uint256[] ids, uint256[] values
    );

    event ApprovalForAll(address indexed account, address indexed operator, bool approved);

    event EditionAdded(
        uint256 indexed editionId, string pieceTitle, uint256 basePrice, uint256 supply, PricingModel pricingModel
    );

    event Minted(address indexed to, uint256 indexed editionId, uint256 amount, uint256 totalCost);

    event Withdrawn(address indexed creator, uint256 artistAmount, uint256 vaultCut, uint256 protocolCut);

    event VaultContributionFailed(address indexed vault, uint256 amount);
    event VaultContributionRetried(address indexed vault, uint256 amount);
    /// @dev Emitted by {withdraw} when the vault's alignment target is de-curated
    /// (`isVaultRegistered` false) and the vault cut goes to the creator instead.
    event VaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @dev Emitted by {retryVaultContribution} when a stashed vault cut goes to the creator because
    /// the target was de-curated while it sat.
    ///
    /// Note: Separate from {VaultCutReturnedToCreator} so an indexer does not count a stashed cut as
    /// new revenue twice.
    event PendingVaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);

    event EditionMetadataUpdated(uint256 indexed editionId, string metadataURI);
    /// @dev ERC-1155 event, emitted when an edition's metadata URI is set, by {addEdition} and
    /// {updateEditionMetadata}.
    event URI(string value, uint256 indexed id);
    event FreeMintClaimed(address indexed user, uint256 indexed editionId);
    /// @dev Emitted when an edition's free-mint allocation is set, at creation or on adjustment.
    event FreeMintAllocationSet(uint256 indexed editionId, uint256 allocation);
    /// @dev Emitted when an edition's close time and per-wallet ceiling are set; carries both.
    event EditionScheduleSet(uint256 indexed editionId, uint256 closeTime, uint256 maxPerWallet);
    event ContractURIUpdated();

    // ============ Constructor ============

    // ── Clone guard ───────────────────────────────────────────────────────

    /// @dev True for the implementation from the moment it is deployed, and for a clone from the
    ///      moment the factory initializes it.
    bool private _initialized;

    /// @dev Locks the implementation, so only clones, whose storage starts empty, can run
    /// {initialize}; an uninitialized implementation could be claimed by anyone.
    constructor() {
        _initialized = true;
    }

    /// @dev Binds a fresh clone to its collection. Reverts {InstanceAlreadyInitialized} on a second call.
    ///
    /// Note: The factory calls this in the transaction that deploys the clone, so no uninitialized
    /// clone exists at a known address for anyone else to claim.
    function initialize(
        string calldata _name,
        address _creator,
        address _factory,
        address _vault,
        string calldata _styleUri,
        InstanceInit calldata _init,
        bool _agentCreated,
        string calldata _metadataURI,
        string calldata _symbol
    ) external {
        if (_initialized) revert InstanceAlreadyInitialized();
        _initialized = true;

        if (bytes(_name).length == 0) revert InvalidName();
        if (_creator == address(0)) revert InvalidAddress();
        if (_factory == address(0)) revert InvalidAddress();
        if (_vault == address(0)) revert InvalidAddress();
        if (_init.globalMessageRegistry == address(0)) revert InvalidAddress();

        _initializeOwner(_creator);
        name = _name;
        // symbol is OPTIONAL for ERC1155 (no empty-check, unlike ERC721's InvalidSymbol).
        symbol = _symbol;
        contractURI = _metadataURI;
        creator = _creator;
        factory = _factory;
        vault = IAlignmentVault(payable(_vault));
        genesisVault = _vault;
        masterRegistry = IMasterRegistry(_init.masterRegistry);
        globalMessageRegistry = IGlobalMessageRegistry(_init.globalMessageRegistry);
        protocolTreasury = _init.protocolTreasury;
        weth = _init.weth;
        styleUri = _styleUri;
        nextEditionId = 1;
        if (_init.gatingModule != address(0)) {
            gatingModule = IGatingModule(_init.gatingModule);
        }
        if (_init.dynamicPricingModule != address(0)) {
            dynamicPricingModule = IDynamicPricingModule(_init.dynamicPricingModule);
        }
        emit StateChanged(STATE_MINTING);
        agentDelegationEnabled = _agentCreated;
    }

    /// @dev Sets `contractURI` to `newContractURI`. Owner only. Emits a {ContractURIUpdated} event.
    function setContractURI(string calldata newContractURI) external onlyOwner {
        contractURI = newContractURI;
        emit ContractURIUpdated();
    }

    /// @dev Accepts the raw ETH push alignment vaults pay this instance, as benefactor, on
    /// `claimFees`; without it those claims revert.
    receive() external payable { }

    // ── IInstanceLifecycle ─────────────────────────────────────────────────────

    function instanceType() external pure override returns (bytes32) {
        return TYPE_ERC1155;
    }

    // ── Free mint ─────────────────────────────────────────────────────────────

    /// @dev Sets the collection-level gating `scope`. Factory only, once.
    ///
    /// Note: Free-mint allocation is per edition ({addEdition}, {setEditionFreeMintAllocation}), since
    /// no edition exists at create time.
    function initializeFreeMint(GatingScope scope) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (_freeMintInitialized) revert AlreadyInitialized();
        _freeMintInitialized = true;
        gatingScope = scope;
    }

    /// @dev Sets whether registry agents may manage editions. Owner only.
    function setAgentDelegation(bool enabled) external {
        if (msg.sender != owner()) revert Unauthorized();
        agentDelegationEnabled = enabled;
    }

    /// @dev Mints one free token of `editionId` to the caller, once per wallet per edition, within
    /// the edition's allocation, schedule and supply. `gatingData` goes to the gating module unless
    /// the scope is `PAID_ONLY`. Emits {FreeMintClaimed} and {TransferSingle}.
    // slither-disable-next-line reentrancy-benign,reentrancy-no-eth,unused-return
    function claimFreeMint(uint256 editionId, bytes calldata gatingData) external nonReentrant {
        uint256 alloc = freeMintAllocation[editionId];
        if (alloc == 0) revert FreeMintDisabled();
        if (freeMintClaimed[editionId][msg.sender]) revert FreeMintAlreadyClaimed();
        if (freeMintsClaimed[editionId] >= alloc) revert FreeMintExhausted();

        Edition storage edition = editions[editionId];
        if (bytes(edition.pieceTitle).length == 0) revert EditionNotFound();
        // The open time gates the free path as it does `mint`. The gating block below is skipped
        // with no gating module or under PAID_ONLY scope, so `openTime` is then the only guard
        // against draining the allocation before the public open.
        if (edition.openTime != 0 && block.timestamp < edition.openTime) revert EditionNotOpen();
        // The free allocation is part of the drop, so it ends when the edition closes.
        uint256 closeTime = editionCloseTime[editionId];
        if (closeTime != 0 && block.timestamp >= closeTime) revert EditionClosed();
        // The per-wallet ceiling spans both paths, so a free claim spends one against it.
        uint256 maxPerWallet = editionMaxPerWallet[editionId];
        if (maxPerWallet != 0 && editionMintedBy[editionId][msg.sender] + 1 > maxPerWallet) {
            revert ExceedsWalletLimit();
        }
        if (edition.supply > 0) {
            if (edition.minted >= edition.supply) revert EditionSoldOut();
        }

        if (address(gatingModule) != address(0) && gatingScope != GatingScope.PAID_ONLY) {
            (bool allowed,) = gatingModule.canMint(msg.sender, editionId, 1, edition.openTime, gatingData);
            if (!allowed) revert GatingCheckFailed();
            gatingModule.onMint(msg.sender, editionId, 1);
        }

        freeMintClaimed[editionId][msg.sender] = true;
        freeMintsClaimed[editionId]++;
        edition.minted++;
        editionMintedBy[editionId][msg.sender]++;
        balanceOf[msg.sender][editionId]++;

        emit FreeMintClaimed(msg.sender, editionId);
        emit TransferSingle(msg.sender, address(0), msg.sender, editionId, 1);
    }

    // ============ Edition Management ============

    /// @dev The owner-or-delegated-agent check every edition-management entry point shares.
    function _requireOwnerOrAgent() private view {
        if (msg.sender == owner()) return; // Owner always allowed
        // Direct agent call when delegation is on (non-custodial config)
        if (agentDelegationEnabled && masterRegistry.isAgent(msg.sender)) return;
        revert Unauthorized();
    }

    /// @dev Reverts {InvalidCloseTime} unless `closeTime` is 0 or after the edition opens
    /// (`openTime`, or now when `openTime` is 0).
    function _validateSchedule(uint256 openTime, uint256 closeTime) private view {
        if (closeTime == 0) return;
        uint256 opensAt = openTime == 0 ? block.timestamp : openTime;
        if (closeTime <= opensAt) revert InvalidCloseTime();
    }

    /// @dev Adds an edition priced at `basePrice` (the starting price under `LIMITED_DYNAMIC`, rising
    /// by `priceIncreaseRate` bps), with `supply` (0 only for `UNLIMITED`), its free-mint allocation
    /// `freeMintAlloc` (at most `supply` when limited) and its schedule. Owner or delegated agent.
    /// Emits {URI} and {EditionAdded}.
    ///
    /// Note: The schedule is set in the creating transaction, so the edition is never live and
    /// unbounded; {setEditionSchedule} corrects it until the first mint.
    function addEdition(
        string memory pieceTitle,
        uint256 basePrice,
        uint256 supply,
        string memory metadataURI,
        PricingModel pricingModel,
        uint256 priceIncreaseRate,
        uint256 openTime,
        uint256 freeMintAlloc,
        uint256 closeTime,
        uint256 maxPerWallet
    ) external {
        _requireOwnerOrAgent();
        if (bytes(pieceTitle).length == 0) revert InvalidTitle();
        if (basePrice == 0) revert InvalidPrice();

        if (pricingModel == PricingModel.UNLIMITED) {
            if (supply != 0) revert UnlimitedMustHaveZeroSupply();
        } else {
            if (supply == 0) revert LimitedMustHavePositiveSupply();
        }

        if (pricingModel == PricingModel.LIMITED_DYNAMIC) {
            if (address(dynamicPricingModule) == address(0)) revert NoDynamicPricingModule();
            if (priceIncreaseRate == 0) revert DynamicPricingRequiresIncreaseRate();
        }

        // Reserve-from-supply cap: free allocation is drawn from a limited edition's supply.
        if (supply > 0 && freeMintAlloc > supply) revert FreeMintExceedsSupply();

        _validateSchedule(openTime, closeTime);

        if (nextEditionId > type(uint32).max) revert EditionLimitReached();

        uint256 editionId = nextEditionId++;
        editions[editionId] = Edition({
            id: editionId,
            pieceTitle: pieceTitle,
            basePrice: basePrice,
            supply: supply,
            minted: 0,
            metadataURI: metadataURI,
            pricingModel: pricingModel,
            priceIncreaseRate: priceIncreaseRate,
            openTime: openTime
        });

        if (freeMintAlloc > 0) {
            freeMintAllocation[editionId] = freeMintAlloc;
            emit FreeMintAllocationSet(editionId, freeMintAlloc);
        }

        // Written only when there is a schedule, so an open-ended edition adds no storage or event.
        if (closeTime > 0 || maxPerWallet > 0) {
            editionCloseTime[editionId] = closeTime;
            editionMaxPerWallet[editionId] = maxPerWallet;
            emit EditionScheduleSet(editionId, closeTime, maxPerWallet);
        }

        emit URI(metadataURI, editionId);
        emit EditionAdded(editionId, pieceTitle, basePrice, supply, pricingModel);
    }

    /// @dev Sets `editionId`'s `closeTime` and `maxPerWallet` (0 clears either). Owner or delegated
    /// agent. Reverts {EditionAlreadyMinted} once the edition has a mint. Emits {EditionScheduleSet}.
    ///
    /// Note: Frozen at the first mint because a paying collector chose a drop with a stated end and
    /// ceiling.
    function setEditionSchedule(uint256 editionId, uint256 closeTime, uint256 maxPerWallet) external {
        _requireOwnerOrAgent();
        Edition storage edition = editions[editionId];
        if (edition.id == 0) revert EditionNotFound();
        if (edition.minted > 0) revert EditionAlreadyMinted();

        _validateSchedule(edition.openTime, closeTime);

        editionCloseTime[editionId] = closeTime;
        editionMaxPerWallet[editionId] = maxPerWallet;
        emit EditionScheduleSet(editionId, closeTime, maxPerWallet);
    }

    /// @dev Sets `editionId`'s free-mint `allocation`, at any time; at most `supply` when limited.
    /// Owner or delegated agent. Emits {FreeMintAllocationSet}.
    ///
    /// Note: Lowering it below `freeMintsClaimed` leaves claimed mints standing and {claimFreeMint}
    /// exhausted until it is raised.
    function setEditionFreeMintAllocation(uint256 editionId, uint256 allocation) external {
        _requireOwnerOrAgent();
        Edition storage edition = editions[editionId];
        if (edition.id == 0) revert EditionNotFound();
        if (edition.supply > 0 && allocation > edition.supply) revert FreeMintExceedsSupply();

        freeMintAllocation[editionId] = allocation;
        emit FreeMintAllocationSet(editionId, allocation);
    }

    /// @dev Sets `editionId`'s `metadataURI`. Owner or delegated agent. Emits {URI} and
    /// {EditionMetadataUpdated}.
    function updateEditionMetadata(uint256 editionId, string memory metadataURI) external {
        _requireOwnerOrAgent();
        if (editions[editionId].id == 0) revert EditionNotFound();

        editions[editionId].metadataURI = metadataURI;
        emit URI(metadataURI, editionId);
        emit EditionMetadataUpdated(editionId, metadataURI);
    }

    /// @dev Returns the global message registry's address.
    function getGlobalMessageRegistry() external view returns (address) {
        return address(globalMessageRegistry);
    }

    // ============ Pricing Functions ============

    /// @dev Returns the price of the next token of `editionId`.
    function getCurrentPrice(uint256 editionId) public view returns (uint256 price) {
        Edition storage edition = editions[editionId];
        if (edition.id == 0) revert EditionNotFound();

        if (edition.pricingModel == PricingModel.UNLIMITED || edition.pricingModel == PricingModel.LIMITED_FIXED) {
            return edition.basePrice;
        } else {
            // LIMITED_DYNAMIC
            return dynamicPricingModule.calculatePrice(edition.basePrice, edition.priceIncreaseRate, edition.minted);
        }
    }

    /// @dev Returns the cost of minting `amount` tokens of `editionId` now.
    function calculateMintCost(uint256 editionId, uint256 amount) public view returns (uint256 totalCost) {
        Edition storage edition = editions[editionId];
        if (edition.id == 0) revert EditionNotFound();
        if (amount == 0) revert AmountMustBePositive();

        if (edition.pricingModel == PricingModel.UNLIMITED || edition.pricingModel == PricingModel.LIMITED_FIXED) {
            return edition.basePrice * amount;
        } else {
            // LIMITED_DYNAMIC
            return dynamicPricingModule.calculateBatchCost(
                edition.basePrice, edition.priceIncreaseRate, edition.minted, amount
            );
        }
    }

    // ============ Minting Functions ============

    /// @dev Mints `amount` tokens of `editionId` to the caller for at most `maxCost` (0 = capped by
    /// `msg.value` only), refunding the excess. A non-empty `messageData` is posted to the global
    /// message registry. Emits {TransferSingle} and {Minted}.
    // slither-disable-next-line reentrancy-benign,reentrancy-no-eth,timestamp,unused-return
    function mint(
        uint256 editionId,
        uint256 amount,
        bytes calldata gatingData, // module payload: password hash, or merkle (tierId, maxQty, proof)
        bytes calldata messageData,
        uint256 maxCost
    ) external payable nonReentrant {
        Edition storage edition = editions[editionId];
        if (edition.id == 0) revert EditionNotFound();
        if (amount == 0) revert AmountMustBePositive();

        // Time gate check
        if (edition.openTime != 0) {
            if (block.timestamp < edition.openTime) revert EditionNotOpen();
        }
        // The close time is checked before the gating module so no module sees a mint that cannot
        // happen (`onMint` is a state-changing call).
        uint256 closeTime = editionCloseTime[editionId];
        if (closeTime != 0 && block.timestamp >= closeTime) revert EditionClosed();

        // Per-wallet ceiling, counted off tokens minted (paid and free), see `editionMintedBy`.
        uint256 maxPerWallet = editionMaxPerWallet[editionId];
        if (maxPerWallet != 0 && editionMintedBy[editionId][msg.sender] + amount > maxPerWallet) {
            revert ExceedsWalletLimit();
        }

        // FREE_MINT_ONLY gates free claims only; any other scope gates the paid buy.
        if (address(gatingModule) != address(0) && gatingScope != GatingScope.FREE_MINT_ONLY) {
            (bool allowed,) = gatingModule.canMint(msg.sender, editionId, amount, edition.openTime, gatingData);
            if (!allowed) revert GatingCheckFailed();
            gatingModule.onMint(msg.sender, editionId, amount);
        }

        // The unclaimed free-mint reserve is withheld from paid supply so every free claim has
        // supply behind it. The allocation can fall below `freeMintsClaimed`, so it clamps at zero.
        if (edition.pricingModel != PricingModel.UNLIMITED) {
            uint256 claimed = freeMintsClaimed[editionId];
            uint256 alloc = freeMintAllocation[editionId];
            uint256 reserve = alloc > claimed ? alloc - claimed : 0;
            if (edition.minted + amount + reserve > edition.supply) revert ExceedsSupply();
        }

        // Calculate cost
        uint256 totalCost = calculateMintCost(editionId, amount);
        if (maxCost != 0 && totalCost > maxCost) revert ExceedsMaxCost();
        if (msg.value < totalCost) revert InsufficientPayment();

        // Update edition state
        edition.minted += amount;
        editionMintedBy[editionId][msg.sender] += amount;
        balanceOf[msg.sender][editionId] += amount;
        totalProceeds += totalCost;

        // `postForAction` refuses a revoked instance, so the message is skipped then rather than
        // bricking the mint; any other `postForAction` revert still reverts the mint.
        if (messageData.length > 0 && masterRegistry.isInstanceFromApprovedFactory(address(this))) {
            globalMessageRegistry.postForAction(msg.sender, address(this), messageData);
        }

        // Refund excess
        if (msg.value > totalCost) {
            SmartTransferLib.smartTransferETH(msg.sender, msg.value - totalCost, weth);
        }

        emit TransferSingle(msg.sender, address(0), msg.sender, editionId, amount);
        emit Minted(msg.sender, editionId, amount, totalCost);
    }

    // ============ Withdraw Functions ============

    /// @dev Splits `amount` of mint proceeds 1% protocol / 19% vault / 80% creator. Owner only.
    /// Reverts {InsufficientBalance} past `totalProceeds - totalWithdrawn`. Emits {Withdrawn}.
    ///
    /// Note: A vault that reverts leaves its cut in `pendingVaultCut` rather than blocking the creator.
    function withdraw(uint256 amount) external nonReentrant {
        if (msg.sender != owner()) revert Unauthorized();
        if (amount == 0) revert AmountMustBePositive();
        // Use proceeds accounting to prevent force-fed ETH from bypassing the 1/19/80 split
        if (amount > totalProceeds - totalWithdrawn) revert InsufficientBalance();
        totalWithdrawn += amount;

        // The family read is a guard only: an unrecognized `vaultType()` on the genesis vault reverts
        // `UnknownVaultFamily` rather than settling against an unclassified vault.
        RevenueSplitLib.isLiquidityFamily(IAlignmentVault(payable(genesisVault)).vaultType());
        RevenueSplitLib.Split memory s = RevenueSplitLib.split(amount);

        // Protocol cut to treasury via smartTransferETH (WETH fallback), so a reverting treasury
        // cannot brick withdraw. The treasury is trusted, so there is no pending-retry lane.
        if (s.protocolCut > 0 && protocolTreasury != address(0)) {
            SmartTransferLib.smartTransferETH(protocolTreasury, s.protocolCut, weth);
        }

        // A de-curated target's cut folds into the creator's remainder, never the treasury: the
        // protocol gaining a de-curated community's revenue would be a conflict of interest.
        uint256 vaultCutSent;
        if (s.vaultCut > 0) {
            if (!masterRegistry.isVaultRegistered(address(vault))) {
                // Folded into the remainder, paid below via smartTransferETH.
                s.remainder += s.vaultCut;
                emit VaultCutReturnedToCreator(address(vault), owner(), s.vaultCut);
            } else {
                // A reverting vault accumulates for retry instead of blocking creator proceeds.
                try vault.receiveContribution{ value: s.vaultCut }(
                    Currency.wrap(address(0)), s.vaultCut, address(this)
                ) {
                    vaultCutSent = s.vaultCut;
                } catch {
                    pendingVaultCut += s.vaultCut;
                    emit VaultContributionFailed(address(vault), s.vaultCut);
                }
            }
        }

        // Transfer remainder to artist
        SmartTransferLib.smartTransferETH(owner(), s.remainder, weth);

        emit Withdrawn(owner(), s.remainder, vaultCutSent, s.protocolCut);
    }

    /// @dev Re-sends `pendingVaultCut` to the vault, or to the creator when the target has been
    /// de-curated. Permissionless. Emits {VaultContributionRetried} or {PendingVaultCutReturnedToCreator}.
    function retryVaultContribution() external nonReentrant {
        uint256 pending = pendingVaultCut;
        if (pending == 0) revert NoPendingVaultCut();
        pendingVaultCut = 0;
        if (!masterRegistry.isVaultRegistered(address(vault))) {
            SmartTransferLib.smartTransferETH(owner(), pending, weth);
            emit PendingVaultCutReturnedToCreator(address(vault), owner(), pending);
        } else {
            vault.receiveContribution{ value: pending }(Currency.wrap(address(0)), pending, address(this));
            emit VaultContributionRetried(address(vault), pending);
        }
    }

    /// @dev Claims this instance's fees from `vault`, as benefactor, and forwards them to the owner.
    /// Owner only. Returns the amount, measured as the balance delta. Reverts {NoFeesToClaim} on zero.
    function claimVaultFees() external onlyOwner nonReentrant returns (uint256 totalClaimed) {
        uint256 before = address(this).balance;
        vault.claimFees();
        totalClaimed = address(this).balance - before;

        if (totalClaimed == 0) revert NoFeesToClaim();
        SmartTransferLib.smartTransferETH(owner(), totalClaimed, weth);
    }

    /// @dev Sets `vault` to `newVault` and records it in the registry, which requires it to share this
    /// instance's alignment target. Owner only.
    function migrateVault(address newVault) external onlyOwner {
        vault = IAlignmentVault(payable(newVault));
        masterRegistry.migrateVault(address(this), newVault);
    }

    /// @dev Claims fees from every vault this instance has used and forwards the total to the owner.
    /// Owner only. A vault whose `claimFees` reverts is skipped.
    // slither-disable-next-line calls-loop,unused-return
    function claimAllFees() external onlyOwner nonReentrant {
        uint256 before = address(this).balance;
        address[] memory allVaults = masterRegistry.getInstanceVaults(address(this));
        for (uint256 i = 0; i < allVaults.length; i++) {
            try IAlignmentVault(payable(allVaults[i])).claimFees() { } catch { }
        }
        uint256 received = address(this).balance - before;
        if (received > 0) SmartTransferLib.smartTransferETH(owner(), received, weth);
    }

    // ============ ERC1155 Functions ============

    /// @dev ERC-1155 single transfer. Emits {TransferSingle}.
    function safeTransferFrom(address from, address to, uint256 id, uint256 amount, bytes memory data) external {
        if (to == address(0)) revert InvalidAddress();
        if (from != msg.sender && !isApprovedForAll[from][msg.sender]) revert Unauthorized();
        if (balanceOf[from][id] < amount) revert InsufficientBalance();

        balanceOf[from][id] -= amount;
        balanceOf[to][id] += amount;

        emit TransferSingle(msg.sender, from, to, id, amount);

        _doSafeTransferAcceptanceCheck(msg.sender, from, to, id, amount, data);
    }

    /// @dev ERC-1155 batch transfer. Emits {TransferBatch}.
    function safeBatchTransferFrom(
        address from,
        address to,
        uint256[] memory ids,
        uint256[] memory amounts,
        bytes memory data
    ) external {
        if (to == address(0)) revert InvalidAddress();
        if (from != msg.sender && !isApprovedForAll[from][msg.sender]) revert Unauthorized();
        if (ids.length != amounts.length) revert LengthMismatch();

        for (uint256 i = 0; i < ids.length; i++) {
            if (balanceOf[from][ids[i]] < amounts[i]) revert InsufficientBalance();
            balanceOf[from][ids[i]] -= amounts[i];
            balanceOf[to][ids[i]] += amounts[i];
        }

        emit TransferBatch(msg.sender, from, to, ids, amounts);

        _doSafeBatchTransferAcceptanceCheck(msg.sender, from, to, ids, amounts, data);
    }

    /// @dev Sets `operator`'s approval over all the caller's tokens. Emits {ApprovalForAll}.
    function setApprovalForAll(address operator, bool approved) external {
        isApprovedForAll[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    /// @dev Returns the balance of each (`accounts[i]`, `ids[i]`) pair. Reverts {LengthMismatch}.
    function balanceOfBatch(address[] memory accounts, uint256[] memory ids)
        external
        view
        returns (uint256[] memory batchBalances)
    {
        if (accounts.length != ids.length) revert LengthMismatch();
        batchBalances = new uint256[](accounts.length);
        for (uint256 i = 0; i < accounts.length; i++) {
            batchBalances[i] = balanceOf[accounts[i]][ids[i]];
        }
    }

    /// @dev Returns true for ERC-165 (`0x01ffc9a7`), ERC-1155 (`0xd9b67a26`) and ERC-1155 metadata URI
    /// (`0x0e89341c`), and false, without reverting, for anything else.
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return
            interfaceId == 0x01ffc9a7 // ERC-165
                || interfaceId == 0xd9b67a26 // ERC-1155
                || interfaceId == 0x0e89341c; // ERC-1155 metadata URI
    }

    // ============ Metadata Functions ============

    /// @dev Returns edition `id`'s metadata URI, or the empty string for an unknown `id`.
    function uri(uint256 id) external view returns (string memory) {
        return editions[id].metadataURI;
    }

    /// @dev Returns every edition id, `1` to `nextEditionId - 1`.
    function getAllEditionIds() external view returns (uint256[] memory editionIds) {
        uint256 count = nextEditionId - 1;
        editionIds = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            editionIds[i] = i + 1;
        }
    }

    /// @dev Returns the number of editions.
    function getEditionCount() external view returns (uint256 count) {
        return nextEditionId - 1;
    }

    /// @dev Returns edition `editionId`. Reverts {EditionNotFound}.
    function getEdition(uint256 editionId) external view returns (Edition memory) {
        Edition storage edition = editions[editionId];
        if (edition.id == 0) revert EditionNotFound();
        return edition;
    }

    // ============ Style Management ============

    /// @dev Sets the collection's `styleUri`. Owner or delegated agent.
    function setStyle(string memory newStyleUri) external {
        _requireOwnerOrAgent();
        styleUri = newStyleUri;
    }

    // ============ ERC1155 Receiver Safety Checks ============

    /// @dev Reverts {ERC1155RejectedTokens} unless a contract `to` answers `onERC1155Received` with its
    /// selector.
    function _doSafeTransferAcceptanceCheck(
        address operator,
        address from,
        address to,
        uint256 id,
        uint256 amount,
        bytes memory data
    ) private {
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(
                abi.encodeCall(IERC1155Receiver.onERC1155Received, (operator, from, id, amount, data))
            );
            if (!ok || ret.length < 32 || abi.decode(ret, (bytes4)) != IERC1155Receiver.onERC1155Received.selector) {
                revert ERC1155RejectedTokens();
            }
        }
    }

    /// @dev Reverts {ERC1155RejectedTokens} unless a contract `to` answers `onERC1155BatchReceived` with
    /// its selector.
    function _doSafeBatchTransferAcceptanceCheck(
        address operator,
        address from,
        address to,
        uint256[] memory ids,
        uint256[] memory amounts,
        bytes memory data
    ) private {
        if (to.code.length > 0) {
            (bool ok, bytes memory ret) = to.call(
                abi.encodeCall(IERC1155Receiver.onERC1155BatchReceived, (operator, from, ids, amounts, data))
            );
            if (!ok || ret.length < 32 || abi.decode(ret, (bytes4)) != IERC1155Receiver.onERC1155BatchReceived.selector)
            {
                revert ERC1155RejectedTokens();
            }
        }
    }
}

/// @title IERC1155Receiver
/// @notice The ERC-1155 receiver hooks a contract recipient implements.
interface IERC1155Receiver {
    /// @dev Returns `bytes4(keccak256("onERC1155Received(address,address,uint256,uint256,bytes)"))` to
    /// accept a single transfer.
    function onERC1155Received(address operator, address from, uint256 id, uint256 value, bytes calldata data)
        external
        returns (bytes4);

    /// @dev Returns `bytes4(keccak256("onERC1155BatchReceived(address,address,uint256[],uint256[],bytes)"))`
    /// to accept a batch transfer.
    function onERC1155BatchReceived(
        address operator,
        address from,
        uint256[] calldata ids,
        uint256[] calldata values,
        bytes calldata data
    ) external returns (bytes4);
}

