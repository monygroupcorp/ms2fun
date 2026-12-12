// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ERC404BondingStorage,
    RerollFailed,
    TierOpFailed,
    InvalidBand,
    BandIdOverflow,
    NothingToClaim,
    EscrowReleaseFailed,
    BondingEnded,
    BondingNotConfigured,
    TooEarly,
    GatingNotAllowed,
    StakingModuleNotSet,
    FreeMintFailed,
    ClaimFeesFailed,
    WithdrawDustFailed,
    StakeFailed,
    UnstakeFailed,
    ClaimRewardsFailed,
    OnlyFactory,
    AlreadyInitialized,
    InvalidOwner,
    InitProtocolFailed,
    SetMetadataURIFailed,
    SetContractURIFailed,
    InitFreeMintFailed,
    InitTierBandsFailed,
    InitStakingFailed,
    InitModuleFailed,
    SetAgentDelegationFailed,
    SetAgentDelegationFromFactoryFailed,
    SetBondingOpenTimeFailed,
    SetBondingMaturityTimeFailed,
    SetBondingActiveFailed,
    ActivateStakingFailed,

    // Graduation errors: the body runs on the Ops side, so they are declared in the shared base.
    AlreadyDeployed,
    NoReserve,
    GraduationFailed
} from "./ERC404BondingStorage.sol";
import { LibString } from "solady/utils/LibString.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { BondingCurveMath } from "./libraries/BondingCurveMath.sol";
import { ILiquidityDeployerModule, IGraduationSkipNFTTarget } from "../../interfaces/ILiquidityDeployerModule.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { IGlobalMessageRegistry } from "../../registry/interfaces/IGlobalMessageRegistry.sol";
import {
    IInstanceLifecycle,
    TYPE_ERC404,
    STATE_BONDING,
    STATE_PAUSED,
    STATE_GRADUATED
} from "../../interfaces/IInstanceLifecycle.sol";
import { IGatingModule, GatingScope } from "../../gating/IGatingModule.sol";
import { IERC404StakingModule } from "../../interfaces/IERC404StakingModule.sol";
import { SafeResolverLib } from "../../metadata/SafeResolverLib.sol";

// ── Errors ────────────────────────────────────────────────────────────────────
// Errors raised by the Ops-side bodies, and the generic per-trampoline errors, are declared in
// `ERC404BondingStorage.sol` so both sides compile them.
error BondingNotActive();
error ExceedsBonding();
error InsufficientBalance();
error InvalidLiquidityDeployer();
error InvalidMaxSupply();
error InvalidMirror();
/// @dev The `ops` delegatecall target has no code. A `delegatecall` to a code-less address
///      succeeds and writes nothing, so every trampoline would be a silent no-op.
error InvalidOps();
error InvalidRefund();
error InvalidVault();
error LowETHValue();
error MaxCostExceeded();
error TransactionExpired();
error AmountMustBePositive();
error FreeMintNotInitialized();
error PurchaseTooSmall();
error MetadataAlreadySet();
error InvalidDeclaredMaxAllowance();

/// @notice Read-side of the ERC404Factory's graduation-carve math, read live at graduation so
///         owner-tuned brackets and pool floor apply to every graduation.
/// @dev Declared in this file, not the shared base, because the app's binding generator globs this
///      file for the `ICarveParamsSource` binding.
interface ICarveParamsSource {
    function effectiveCarveEth(uint256 raise, uint256 declaredMaxBps, uint256 carveRequestBps)
        external
        view
        returns (uint256);
}

/**
 * @title ERC404BondingInstance
 * @notice AMM-agnostic ERC404 bonding token. Graduation delegates to an ILiquidityDeployerModule.
 */
contract ERC404BondingInstance is ERC404BondingStorage, IInstanceLifecycle, IGraduationSkipNFTTarget {
    // ============ Types ============

    /// @dev Factory-computed from profile + nftCount.
    struct BondingParams {
        uint256 maxSupply;
        uint256 unit;
        uint256 liquidityReserveBps;
        // Creator's immutable disclosure: fraction (bps, <= 10000) of the protocol carve
        // allowance this creator may ever take at graduation.
        uint16 declaredMaxAllowanceBps;
        BondingCurveMath.Params curve;
    }

    /// @dev Factory's own config — protocol-controlled.
    struct ProtocolParams {
        address globalMessageRegistry;
        address protocolTreasury;
        address masterRegistry;
        uint256 bondingFeeBps;
        address weth;
    }

    // ============ State Variables ============
    // All instance state lives in `ERC404BondingStorage` so `ERC404BondingOps` shares a
    // byte-identical layout under delegatecall. Declare no state var here.

    // Delegatecall target for the externalized bodies. Immutable, so every EIP-1167 clone reads
    // the same shared Ops from the master's code.
    address internal immutable _ops;

    // ── Events ────────────────────────────────────────────────────────────────
    event BondingSale(address indexed user, uint256 amount, uint256 cost, bool isBuy);
    event BondingFeePaid(address indexed buyer, uint256 feeAmount);

    // Events emitted by Ops-side bodies are declared in `ERC404BondingStorage`; under delegatecall
    // they emit from this instance's address.

    // ============ Constructor ============

    /// @dev Sets the shared, immutable `ERC404BondingOps` delegatecall target to `ops` and locks the
    ///      master against initialization. Reverts {InvalidOps} if `ops` carries no code.
    constructor(address ops) {
        if (ops.code.length == 0) revert InvalidOps();
        _initialized = true;
        _ops = ops;
    }

    // ============ Initialize ============

    /// @dev Initializes a clone, recording `msg.sender` as `factory` and linking the DN404 `mirror`
    ///      the factory just deployed. First caller wins; reverts {AlreadyInitialized} on a second call.
    ///
    ///      Note: Safety of `mirror` rests on atomicity, not on DN404's guards:
    ///      `ERC404Factory.createInstance` clones and initializes in one call, so no external caller can
    ///      hand a fresh clone a mirror of its own. The mirror is deployed outside this contract because
    ///      its creation code would not fit this contract's EIP-170 budget.
    function initialize(
        address owner,
        address vault_,
        BondingParams calldata bonding,
        address _liquidityDeployer,
        address _gatingModule,
        address mirror
    ) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;

        if (bonding.maxSupply == 0) revert InvalidMaxSupply();
        if (owner == address(0)) revert InvalidOwner();
        if (vault_ == address(0)) revert InvalidVault();
        if (_liquidityDeployer == address(0)) revert InvalidLiquidityDeployer();
        if (mirror == address(0)) revert InvalidMirror();

        _initializeOwner(owner);

        factory = msg.sender;
        vault = IAlignmentVault(payable(vault_));

        if (bonding.declaredMaxAllowanceBps > 10000) revert InvalidDeclaredMaxAllowance();

        maxSupply = bonding.maxSupply;
        liquidityReserve = (bonding.maxSupply * bonding.liquidityReserveBps) / 10000; // round down: slightly less reserved for LP
        curveParams = bonding.curve;
        unit = bonding.unit;
        declaredMaxAllowanceBps = bonding.declaredMaxAllowanceBps;

        liquidityDeployer = ILiquidityDeployerModule(_liquidityDeployer);
        gatingModule = IGatingModule(_gatingModule);
        gatingActive = _gatingModule != address(0);

        _initializeDN404(bonding.maxSupply, address(this), mirror);
    }

    // ── Config trampolines ────────────────────────────────────────────────────────────────────────
    // Every trampoline in this contract follows one shape:
    //   * the body lives in `ERC404BondingOps` and runs in this instance's storage under
    //     `delegatecall`; selector and parameter types match, so raw `msg.data` forwards verbatim;
    //   * no guard sits on this side: factory, owner, agent and `nonReentrant` checks live on the Ops
    //     side against the same `msg.sender`, Ownable slot and shared reentrancy slot, so guarding both
    //     ends would self-revert;
    //   * returndata is discarded (bubbling it trips a via_ir size cliff past EIP-170), so Ops's
    //     specific revert surfaces as the entry point's own generic error and stays visible in traces.

    /// @dev Sets protocol params. Factory-only, after {initialize}. Reverts {InitProtocolFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function initializeProtocol(ProtocolParams calldata) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert InitProtocolFailed();
    }

    /// @dev Sets name, symbol, style and both metadata URIs once. `tokenBaseURI_` is the per-token
    ///      prefix `tokenURI` composes against; `contractURI_` is the collection-level ERC-7572 URI.
    ///      Reverts {OnlyFactory} for any caller but `factory`, {MetadataAlreadySet} on a second call.
    function initializeMetadata(
        string calldata name_,
        string calldata symbol_,
        string calldata styleUri_,
        string calldata tokenBaseURI_,
        string calldata contractURI_
    ) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (bytes(_name).length != 0) revert MetadataAlreadySet();
        _name = name_;
        _symbol = symbol_;
        styleUri = styleUri_;
        metadataURI = tokenBaseURI_;
        contractURI = contractURI_;
    }

    /// @dev Sets the per-token base URI for `tokenURI`. Owner or delegated agent.
    // slither-disable-next-line low-level-calls,unused-return
    function setMetadataURI(string calldata) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetMetadataURIFailed();
    }

    /// @dev Sets the collection-level ERC-7572 `contractURI`. Owner or delegated agent.
    // slither-disable-next-line low-level-calls,unused-return
    function setContractURI(string calldata) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetContractURIFailed();
    }

    /// @dev Sets free mint params. Factory-only, once. Reverts {InitFreeMintFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function initializeFreeMint(uint256, GatingScope) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert InitFreeMintFailed();
    }

    /// @dev Seals this instance's Token Tiers ladder; `bands[i]` describes tier `i + 1`. Factory-only,
    ///      set-once: mutable weights would reprice every outstanding band NFT. Reverts {InitTierBandsFailed}.
    ///
    ///      Note: Every band sits above `idLimit = totalSupply / unit`, which DN404 never auto-mints into,
    ///      so a band carves nothing out of the sellable supply. A band smaller than `idLimit / w_N` can
    ///      sell out while coin remains (`BandExhausted`), and reopens as holders `mintDown`.
    // slither-disable-next-line low-level-calls,unused-return
    function initTierBands(TierBand[] calldata) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert InitTierBandsFailed();
    }

    /// @dev Wires in a staking module, dormant until {activateStaking}. Factory-only.
    ///      Reverts {InitStakingFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function initializeStaking(address) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert InitStakingFailed();
    }

    /// @dev Wires a keyed module pointer (e.g. `METADATA_RESOLVER`). Factory-only, set-once per role.
    ///      Reverts {InitModuleFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function initModule(bytes32, address) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert InitModuleFailed();
    }

    /// @dev Returns the owner of NFT `id`, for metadata modules authorizing holder writes.
    ///      Reverts `TokenDoesNotExist` on an unminted id.
    function ownerOf(uint256 id) public view returns (address) {
        return _ownerOf(id);
    }

    /// @dev Toggles agent delegation. Owner-only. Reverts {SetAgentDelegationFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function setAgentDelegation(bool) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetAgentDelegationFailed();
    }

    /// @dev Enables agent delegation for an agent-created instance. Factory-only.
    // slither-disable-next-line low-level-calls,unused-return
    function setAgentDelegationFromFactory() external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetAgentDelegationFromFactoryFailed();
    }

    /// @dev Claims one free mint (one NFT's worth of tokens) at zero ETH cost.
    ///      Reverts {FreeMintFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function claimFreeMint(bytes calldata) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert FreeMintFailed();
    }

    // ============ Owner Functions ============

    // slither-disable-next-line low-level-calls,unused-return
    function setBondingOpenTime(uint256) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetBondingOpenTimeFailed();
    }

    // slither-disable-next-line low-level-calls,unused-return
    function setBondingMaturityTime(uint256) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetBondingMaturityTimeFailed();
    }

    /// @dev Sets whether bonding is active. Emits a `StateChanged` event from this instance.
    // slither-disable-next-line low-level-calls,unused-return
    function setBondingActive(bool) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert SetBondingActiveFailed();
    }

    /// @dev Sets the collection's cosmetic style pointer to `uri`. Owner or delegated agent.
    ///
    ///      Note: The body stays here, not in `ERC404BondingOps`, because Ops is the contract against
    ///      the EIP-170 ceiling; an unauthorized caller gets `Unauthorized` verbatim.
    function setStyle(string memory uri) external {
        _requireOwnerOrAgent();
        styleUri = uri;
    }

    function migrateVault(address newVault) external onlyOwner {
        vault = IAlignmentVault(payable(newVault));
        masterRegistry.migrateVault(address(this), newVault);
    }

    /// @dev Activates staking. Irreversible; requires a staking module. Reverts {ActivateStakingFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function activateStaking() external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert ActivateStakingFailed();
    }

    /// @dev Pulls fees from every vault registered to this instance and settles the staking stream.
    ///      Owner-only. Reverts {ClaimFeesFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function claimAllFees() external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert ClaimFeesFailed();
    }

    /// @dev Recovers ETH held above the locked `reserve + stakingReserve`. Owner-only.
    ///      Reverts {WithdrawDustFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function withdrawDust() external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert WithdrawDustFailed();
    }

    // ============ Staking Functions ============

    /// @dev Stakes the caller's tokens, held by this contract while staked. Reverts {StakeFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function stake(uint256) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert StakeFailed();
    }

    /// @dev Unstakes tokens and claims pending ETH rewards. Reverts {UnstakeFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function unstake(uint256) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert UnstakeFailed();
    }

    /// @dev Claims pending ETH staking rewards without unstaking. Reverts {ClaimRewardsFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function claimStakingRewards() external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert ClaimRewardsFailed();
    }

    // ============ Buy/Sell Functions ============

    // slither-disable-next-line reentrancy-benign,reentrancy-no-eth,timestamp
    function buyBonding(
        uint256 amount,
        uint256 maxCost,
        bool mintNFT,
        bytes calldata gatingData, // module payload: password hash, or merkle (tierId, maxQty, proof)
        bytes calldata messageData,
        uint256 deadline
    ) external payable nonReentrant {
        if (deadline != 0 && block.timestamp > deadline) revert TransactionExpired();
        if (!bondingActive) revert BondingNotActive();
        // bondingOpenTime is the open reference for every cohort: no ETH is taken before it, gated or
        // not. A `<` comparison, so an unset (zero) open time reads as open.
        if (block.timestamp < bondingOpenTime) revert TooEarly();
        if (graduated) revert BondingEnded();
        if (totalBondingSupply + amount > maxSupply - liquidityReserve - (freeMintAllocation * unit)) {
            revert ExceedsBonding();
        }

        // Gating (address(0) or gatingActive==false = open). Single curve → editionId 0;
        // gatingData carries the raw module payload.
        if (address(gatingModule) != address(0) && gatingActive && gatingScope != GatingScope.FREE_MINT_ONLY) {
            (bool allowed, bool permanent) = gatingModule.canMint(msg.sender, 0, amount, bondingOpenTime, gatingData);
            if (!allowed) revert GatingNotAllowed();
            if (permanent) gatingActive = false;
            gatingModule.onMint(msg.sender, 0, amount);
        }

        uint256 totalCost = BondingCurveMath.calculateCost(curveParams, totalBondingSupply, amount);
        if (totalCost == 0) revert PurchaseTooSmall();
        // No buy-side fee: entering the curve costs exactly the curve price; bondingFeeBps is taken
        // on exit only (see sellBonding).
        if (maxCost < totalCost) revert MaxCostExceeded();
        if (msg.value < totalCost) revert LowETHValue();

        bool originalSkipNFT = mintNFT ? getSkipNFT(msg.sender) : false;
        if (originalSkipNFT) {
            _setSkipNFT(msg.sender, false);
        }

        totalBondingSupply += amount;
        _transfer(address(this), msg.sender, amount);
        reserve += totalCost;

        // Revocation must not brick the trade: `postForAction` refuses a revoked instance, so the
        // message is skipped for one. Every other `postForAction` revert still reverts the buy.
        if (messageData.length > 0 && masterRegistry.isInstanceFromApprovedFactory(address(this))) {
            globalMessageRegistry.postForAction(msg.sender, address(this), messageData);
        }

        if (originalSkipNFT) {
            _setSkipNFT(msg.sender, true);
        }

        if (msg.value > totalCost) {
            SmartTransferLib.smartTransferETH(msg.sender, msg.value - totalCost, weth);
        }

        emit BondingSale(msg.sender, amount, totalCost, true);
    }

    // slither-disable-next-line timestamp
    function sellBonding(
        uint256 amount,
        uint256 minRefund,
        bytes32 passwordHash,
        bytes calldata messageData,
        uint256 deadline
    ) external nonReentrant {
        if (deadline != 0 && block.timestamp > deadline) revert TransactionExpired();
        if (!bondingActive) revert BondingNotActive();
        if (graduated) revert BondingEnded();

        // Strict `>`, so a holder who bought exactly to the cap can still sell back down the curve.
        uint256 maxBondingSupply = maxSupply - liquidityReserve - (freeMintAllocation * unit);
        if (totalBondingSupply > maxBondingSupply) revert ExceedsBonding();

        uint256 balance = balanceOf(msg.sender);
        if (balance < amount) revert InsufficientBalance();

        uint256 refund = BondingCurveMath.calculateRefund(curveParams, totalBondingSupply, amount);
        // Sell fee: bondingFeeBps of the seller's proceeds goes to the protocol treasury; buys are
        // fee-free. Curve solvency is untouched: the full `refund` leaves `reserve`, split between
        // seller and treasury, so reserve == balance is preserved. No treasury set ⇒ no fee.
        uint256 sellFee = protocolTreasury != address(0) ? (refund * bondingFeeBps) / 10000 : 0; // round down: favors seller
        uint256 netRefund = refund - sellFee;
        // minRefund is the seller's slippage floor on what they RECEIVE (net of fee); `reserve` must
        // still cover the gross `refund` it is debited by.
        if (netRefund < minRefund || reserve < refund) revert InvalidRefund();

        _transfer(msg.sender, address(this), amount);
        totalBondingSupply -= amount;
        reserve -= refund;

        if (sellFee > 0) {
            SafeTransferLib.safeTransferETH(protocolTreasury, sellFee);
            emit BondingFeePaid(msg.sender, sellFee);
        }

        // Revocation must not brick the trade; see buyBonding. Every other `postForAction` revert
        // still reverts the sell.
        if (messageData.length > 0 && masterRegistry.isInstanceFromApprovedFactory(address(this))) {
            globalMessageRegistry.postForAction(msg.sender, address(this), messageData);
        }

        SmartTransferLib.smartTransferETH(msg.sender, netRefund, weth);
        emit BondingSale(msg.sender, amount, netRefund, false);
    }

    // ============ Reroll Functionality ============

    /// @dev Rerolls the caller's selected NFTs. Reverts {RerollFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function rerollSelectedNFTs(uint256, uint256[] calldata) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert RerollFailed();
    }

    // ============ Token Tiers ============

    /// @dev Converts `w_N` units' worth of holdings into one tier-N band NFT. Reverts {TierOpFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function mintUp(uint8, uint256) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert TierOpFailed();
    }

    /// @dev Inverse of {mintUp}: the band NFT becomes an ordinary NFT and its escrow returns to the
    ///      caller's liquid balance. Reverts {TierOpFailed}.
    // slither-disable-next-line low-level-calls,unused-return
    function mintDown(uint256) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert TierOpFailed();
    }

    /// @dev Returns `holder`'s liquid balance plus `(w_N - 1) * unit` escrowed behind each band NFT
    ///      they own. `balanceOf` stays the transferable amount.
    ///
    ///      Note: O(ownedLength × bandCount). An off-chain view; MUST NOT be called on a write path.
    function coinBalanceOf(address holder) external view returns (uint256 total) {
        total = balanceOf(holder);
        uint256 n = tierBands.length;
        if (n == 0) return total;
        uint256[] memory ids = _ownedIds(holder, 0, type(uint256).max);
        uint256 u = unit;
        for (uint256 i = 0; i < ids.length; i++) {
            // Shared band walk, the same code the burn-safety hook uses to size a release, so this
            // view and the escrow accounting agree on what an id is worth.
            (bool isBand,, uint256 weight) = _bandOf(ids[i]);
            if (isBand) total += (weight - 1) * u;
        }
    }

    /// @dev Returns the ids `holder` owns, in `owned[holder]` order, the tail last.
    ///
    ///      Note: The order matters: DN404 burns ids LIFO off the tail on every debit, and Transfer logs
    ///      carry no order, so this is how a caller tells which pieces a debit will burn. Unbounded in
    ///      `ownedLength`; MUST NOT be called on a write path.
    function ownedIdsOf(address holder) external view returns (uint256[] memory ids) {
        ids = _ownedIds(holder, 0, type(uint256).max);
    }

    /// @dev Pays the caller the coin `_afterNFTTransfers` recorded in `pendingEscrowRelease` when a
    ///      band NFT they owned was burned. Reverts {NothingToClaim} with nothing pending.
    ///
    ///      Note: The hook runs inside DN404's accounting and never moves value; this pull leg is the
    ///      only place that coin moves. The credit is zeroed before the transfer.
    function claimReleasedEscrow() external nonReentrant {
        uint256 amount = pendingEscrowRelease[msg.sender];
        if (amount == 0) revert NothingToClaim();
        // Solvency assert: escrowed coin sits in this instance's balance; if it is short, the tier
        // accounting is broken and paying out would raid the curve's own tokens.
        if (balanceOf(address(this)) < amount) revert EscrowReleaseFailed();

        pendingEscrowRelease[msg.sender] = 0;
        totalPendingEscrowRelease -= amount;

        _transfer(address(this), msg.sender, amount);
    }

    /// @dev Returns the band ids outstanding for 1-based tier `tierN`: the high-water cursor minus the
    ///      returned-id stack. Reverts {InvalidBand} for an unknown tier.
    function bandOutstanding(uint8 tierN) external view returns (uint256) {
        if (tierN == 0 || tierN > tierBands.length) revert InvalidBand();
        uint256 idx = uint256(tierN) - 1;
        return (bandNextFree[idx] - tierBands[idx].idStart) - bandFreed[idx].length;
    }

    // ============ Liquidity Deployment ============

    /// @dev Graduates through the `ILiquidityDeployerModule`, taking `carveRequestBps` of the
    ///      protocol carve allowance for the creator (0 takes none). Owner or delegated agent, not
    ///      before bonding opens. Reverts {GraduationFailed}.
    ///
    ///      Note: The parameter is named only for the published ABI; it is read on the Ops side.
    // slither-disable-next-line low-level-calls,unused-return
    function deployLiquidity(uint256 carveRequestBps) external {
        (bool ok,) = _ops.delegatecall(msg.data);
        if (!ok) revert GraduationFailed();
    }

    /// @inheritdoc IGraduationSkipNFTTarget
    /// @dev Sets skipNFT for `counterparty`, so the venue legs of graduation are not minted one NFT
    ///      per `unit` (`_skipNFTDefault` is false for every address). Reverts {NotLiquidityDeployer}
    ///      for any caller but `liquidityDeployer`.
    ///
    ///      Note: No reentrancy guard: the module calls this from inside `deployLiquidity`'s
    ///      `nonReentrant` frame, and Solady's lock is shared.
    function markGraduationSkipNFT(address counterparty) external {
        if (msg.sender != address(liquidityDeployer)) revert NotLiquidityDeployer();
        _setSkipNFT(counterparty, true);
    }

    /// @dev Returns the carve ETH `carveRequestBps` takes at the current `reserve` (pass 10000 for
    ///      the max).
    ///
    ///      Note: The pool floor clamps the carve and never gates graduation, so a curve can always
    ///      graduate. A zero request or declaration returns 0 without calling the factory.
    function previewCarve(uint256 carveRequestBps) external view returns (uint256) {
        return _effectiveCarve(reserve, carveRequestBps);
    }

    function _effectiveCarve(uint256 raise, uint256 carveRequestBps) private view returns (uint256) {
        uint256 declared = declaredMaxAllowanceBps;
        if (carveRequestBps == 0 || declared == 0 || raise == 0) return 0;
        return ICarveParamsSource(factory).effectiveCarveEth(raise, declared, carveRequestBps);
    }

    // ── IInstanceLifecycle ─────────────────────────────────────────────────────

    function instanceType() external pure override returns (bytes32) {
        return TYPE_ERC404;
    }

    // ============ DN404 Overrides ============

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    // `_unit()` is inherited from ERC404BondingStorage (shared by the instance and Ops).

    /// @dev Returns the resolver's non-empty augmentation for `tokenId` when a `METADATA_RESOLVER`
    ///      is wired, else `metadataURI` + `tokenId`.
    ///
    ///      Note: Any resolver failure (revert, gas bomb, undecodable return, no code) falls back to
    ///      base via {SafeResolverLib.tryResolve}, so a misbehaving module cannot brick `tokenURI`.
    function _tokenURI(uint256 tokenId) internal view override returns (string memory) {
        string memory base = string.concat(metadataURI, LibString.toString(tokenId));
        address m = modules[METADATA_RESOLVER];
        if (m != address(0)) {
            (, string memory aug) = SafeResolverLib.tryResolve(m, address(this), tokenId, _ownerAt(tokenId));
            if (bytes(aug).length != 0) return aug; // augmented wins
        }
        return base;
    }

    function _skipNFTDefault(address) internal pure override returns (bool) {
        return false;
    }

    receive() external payable override { }
}
