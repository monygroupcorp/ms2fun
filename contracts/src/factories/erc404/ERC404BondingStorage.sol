// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { DN404 } from "dn404/src/DN404.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { BondingCurveMath } from "./libraries/BondingCurveMath.sol";
import { ILiquidityDeployerModule } from "../../interfaces/ILiquidityDeployerModule.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { IGlobalMessageRegistry } from "../../registry/interfaces/IGlobalMessageRegistry.sol";
import { IGatingModule, GatingScope } from "../../gating/IGatingModule.sol";
import { IERC404StakingModule } from "../../interfaces/IERC404StakingModule.sol";

// ── Reroll errors (shared by the instance trampoline + the delegatecall Ops) ────────────────────
// Raised by the reroll body in ERC404BondingOps. The instance's delegatecall trampoline discards
// returndata (bubbling crosses a via_ir size cliff), so a caller sees `RerollFailed()`; the specific
// error stays visible in traces. The same holds for every trampoline below.
error InsufficientTokenBalance();
error TokenAmountMustBePositive();
error TokenAmountMustRepresentNFT();
error BalanceMismatchAfterReroll();
error RerollFailed();

// ── Token Tiers errors (shared by the instance seal/trampolines + the delegatecall Ops) ─────────
// Raised by `mintUp` / `mintDown` in ERC404BondingOps and surfaced as `TierOpFailed()`. `InvalidBand`
// comes from the `initTierBands` seal and surfaces as `InitTierBandsFailed()`. `BandIdOverflow` is
// raised by `ERC404Factory._deriveTierBands` and surfaces verbatim.
error TiersNotConfigured();
error InvalidBand();
error BandExhausted();
error NotBandId();
error NotTierZeroId();
error TierOpFailed();
error BandIdOverflow();

// ── Escrow release errors — raised by the instance's own `claimReleasedEscrow`, so they surface
// verbatim (no trampoline in that path).
error NothingToClaim();
error EscrowReleaseFailed();

// ── Value-path errors (shared by the instance + the delegatecall Ops) ───────────────────────────
// Raised by the value-path bodies in ERC404BondingOps and surfaced as the generic error for each
// entry point (below). `BondingEnded` and `GatingNotAllowed` are also raised by `buyBonding` in the
// instance, verbatim. On the graduation path `TooEarly` / `BondingNotConfigured` surface as
// `GraduationFailed`.
error BondingEnded();
error BondingNotConfigured();
error TooEarly();
error GatingNotAllowed();
error FreeMintDisabled();
error FreeMintAlreadyClaimed();
error FreeMintExhausted();
error StakingModuleNotSet();
error NothingToWithdraw();
error WithdrawFailed();

// ── Generic errors surfaced by the value-path trampolines ───────────────────────────────────────
error FreeMintFailed();
error ClaimFeesFailed();
error WithdrawDustFailed();
error StakeFailed();
error UnstakeFailed();
error ClaimRewardsFailed();

// ── Config-path errors (shared by the instance + the delegatecall Ops) ──────────────────────────
// Raised by the init/admin/setter bodies in ERC404BondingOps and surfaced as the generic error for
// each entry point (below). `AlreadyInitialized` / `InvalidOwner` (in `initialize`) and `OnlyFactory`
// (in `initializeMetadata`) are raised in the instance and surface verbatim. `initialize` records
// `factory = msg.sender` rather than checking it, so it cannot raise `OnlyFactory`.
error OnlyFactory();
error NotInitialized();
error AlreadyInitialized();
error InvalidOwner();
error InvalidGlobalMessageRegistry();
error ModuleAlreadySet();
error TimeMustBeInFuture();
error OpenTimeMustBeSetFirst();
error MaturityMustBeAfterOpenTime();
error MaturityTooFarAfterOpenTime();
error OpenTimeNotSet();
error CannotActivateAfterLiquidityDeployed();
error StakingAlreadyActive();
error NoFeeClaimingVault();

// ── The "no pull-claim model" signal ────────────────────────────────────────────────────────────
// `AlignmentEndowmentVault.claimFees()` reverts `NotSupported()`: an endowment never hands ETH back
// on a pull. `claimAllFees` skips that revert and `activateStaking` reads it. Declared here because
// core contracts never import a concrete vault; the selector is fixed by the signature, and
// `ERC404EndowmentStakingGuard.t.sol` pins the two equal.
error NotSupported();

// ── Bonding schedule bound ──────────────────────────────────────────────────────────────────────
// The longest bonding period `setBondingMaturityTime` accepts, from `bondingOpenTime`: the
// `DeployBondEscrow` defaults `maxBondDuration` (180 days) plus `graceDays` (30 days), past which the
// creator bond is forfeit. A constant rather than a live read: the escrow's terms are owner-tunable,
// and a live read would let a later change invalidate a maturity that was legal when set.
uint256 constant MAX_BONDING_DURATION = 210 days;

// ── Generic errors surfaced by the config trampolines ───────────────────────────────────────────
// One per entry point, so a failed `createInstance` identifies which init step broke.
error InitProtocolFailed();
error SetMetadataURIFailed();
error SetContractURIFailed();
error InitFreeMintFailed();
error InitTierBandsFailed();
error InitStakingFailed();
error InitModuleFailed();
error SetAgentDelegationFailed();
error SetAgentDelegationFromFactoryFailed();
error SetBondingOpenTimeFailed();
error SetBondingMaturityTimeFailed();
error SetBondingActiveFailed();
error ActivateStakingFailed();

// ── Graduation errors (raised on the Ops side; surfaced by the instance trampoline) ─────────────
// Raised by the `deployLiquidity` body in `ERC404BondingOps`. `NothingForPool`: the parity clamp
// left no placeable coin, so there is no pool to open.
error AlreadyDeployed();
error NoReserve();
error NothingForPool();
/// @dev Generic surfaced by the instance's `deployLiquidity` trampoline.
error GraduationFailed();

/// @dev The staking-module calls the instance makes beyond `IERC404StakingModule`.
interface IStakingTotals {
    /// @dev Settles the instance's stream and returns its `totalStaked` and the `leaked` wei a stream
    /// scheduled during a zero-stake gap, which no staker can accrue.
    ///
    /// Note: The instance credits `stakingReserve` only while `totalStaked > 0`, and debits `leaked`
    /// so `withdrawDust` can recover it.
    function settleAndReleaseLeak() external returns (uint256 totalStaked, uint256 leaked);
    /// @dev Coin custodied for stakers of `instance`. Graduation excludes it from the placeable balance.
    function totalStaked(address instance) external view returns (uint256);
}

/// @title ERC404BondingStorage
/// @notice The storage layout shared by `ERC404BondingInstance` and its delegatecall `ERC404BondingOps`.
///
/// @dev Note:
/// - All instance state MUST be declared here, in this order, and only appended to. A state variable
///   declared in the instance or Ops directly collides across the delegatecall boundary. The
///   storage-layout check in `test/factories/erc404/eip170-diet-gate.sh` enforces this.
/// - DN404, Ownable and ReentrancyGuard keep their state at fixed hashed slots, so they never collide
///   with the sequential slots below.
abstract contract ERC404BondingStorage is DN404, Ownable, ReentrancyGuard {
    // ============ State Variables ============

    bool internal _initialized;

    string internal _name;
    string internal _symbol;

    uint256 public maxSupply;
    uint256 public liquidityReserve;
    BondingCurveMath.Params public curveParams;
    uint256 public unit;

    address public factory;
    IAlignmentVault public vault;
    IMasterRegistry public masterRegistry;
    IGlobalMessageRegistry public globalMessageRegistry;

    address public protocolTreasury;
    address public weth;
    uint256 public bondingFeeBps;

    string public styleUri;
    /// @dev Per-token base URI, consumed by `tokenURI(tokenId)`. Distinct from {contractURI}.
    string public metadataURI;

    uint256 public bondingOpenTime;
    uint256 public bondingMaturityTime;
    bool public bondingActive;
    uint256 public totalBondingSupply;
    uint256 public reserve;

    // Gating module (address(0) = open gating)
    IGatingModule public gatingModule;
    bool public agentDelegationEnabled;
    bool public gatingActive;

    // Liquidity deployer — set once in initialize(), AMM-agnostic
    ILiquidityDeployerModule public liquidityDeployer;

    // Graduation flag
    bool public graduated;

    // Creator carve disclosure — set once at initialize, immutable thereafter (public getter).
    uint16 public declaredMaxAllowanceBps;

    // Free mint tranche
    uint256 public freeMintAllocation; // NFT count reserved (0 = disabled)
    uint256 public freeMintsClaimed; // running counter (in NFTs, not tokens)
    mapping(address => bool) public freeMintClaimed;
    GatingScope public gatingScope;
    bool internal _freeMintInitialized;

    // Staking module (address(0) = staking not available for this instance)
    IERC404StakingModule public stakingModule;
    bool public stakingActive;

    // ETH owed to stakers, held in this balance but outside the bonding `reserve`. Credited by
    // `claimAllFees` while `totalStaked > 0`, debited as stakers are paid. `withdrawDust` subtracts it,
    // so the owner can never sweep staker-owed ETH.
    uint256 public stakingReserve;

    // Generic keyed module slots: role => module, 0 = absent. Wired once by the factory at create;
    // there is no owner setter.
    mapping(bytes32 => address) public modules;
    bytes32 internal constant METADATA_RESOLVER = keccak256("metadata.resolver");

    // ── Token Tiers ─────────────────────────────────────────────────────────────────────────────
    // Tiers are coin denominations: a tier-N NFT is exactly one DN404 unit of balance (DN404's
    // `ownedLength == balance / unit` invariant is absolute) plus `(w_N - 1) * unit` of the holder's own
    // coin escrowed in this instance. The escrow is derived from the id's band, never stored per holder.

    /// @dev One reserved band of ids, all carrying denomination `weight` (in units, `w_0 = 1`).
    /// `idStart`/`idEnd` are inclusive and lie above `idLimit = totalSupply / unit`, out of reach of
    /// ordinary minting. uint32 because DN404's `_restrictNFTId` bounds ids to uint32.
    struct TierBand {
        uint32 idStart;
        uint32 idEnd;
        uint32 weight;
    }

    /// @dev The sealed ladder: `tierBands[i]` describes tier `i + 1`. Tier 0 is the ordinary id space
    /// and is never stored. Sealed once by the factory at create, since mutable weights would reprice
    /// every outstanding band NFT.
    TierBand[] public tierBands;

    /// @dev Per-band high-water cursor: the next never-issued id in `tierBands[i]`.
    mapping(uint256 => uint256) public bandNextFree;

    /// @dev Per-band LIFO stack of freed ids, popped before the high-water cursor.
    mapping(uint256 => uint32[]) internal bandFreed;

    /// @dev Coin escrowed behind outstanding band NFTs. Held in this balance but outside the curve:
    /// the buy cap is counted by `totalBondingSupply`, so escrow cannot inflate the buyable pool.
    uint256 public totalTierEscrow;

    /// @dev Set-once seal flag for `initTierBands`.
    bool internal _tiersSealed;

    // ── Burn-safety escrow release ───────────────────────────────────────────────────────────────
    // DN404's balance reconciliation burns ids off the tail of `owned[holder]` without regard to
    // bands, so a band NFT can be burned out from under its holder. {_afterNFTTransfers} records the
    // escrow as a credit; `ERC404BondingInstance.claimReleasedEscrow()` pays it out.

    /// @dev Coin owed to a holder whose band NFT DN404's reconciliation burned, paid by
    /// `claimReleasedEscrow`. The amount moves out of {totalTierEscrow} into this liability, so the
    /// two never double-count.
    mapping(address => uint256) public pendingEscrowRelease;

    /// @dev Sum of {pendingEscrowRelease}, the coin this balance already owes to holders.
    uint256 public totalPendingEscrowRelease;

    // ── ERC-7572 collection metadata ─────────────────────────────────────────────────────────────

    /// @dev The collection-level metadata URI (ERC-7572), the same string the master registry is
    /// handed at create. Distinct from {metadataURI}, the per-token base URI.
    string public contractURI;

    // ── Reroll events (emitted by Ops in the instance's context under delegatecall) ─────────────
    event RerollInitiated(address indexed user, uint256 tokenAmount, uint256[] exemptedNFTIds);
    event RerollCompleted(address indexed user, uint256 tokensReturned);

    // ── Token Tiers events (emitted by Ops in the instance's context under delegatecall) ─────────
    event MintedUp(address indexed holder, uint8 indexed tierN, uint256 tierZeroId, uint256 bandId);
    event MintedDown(address indexed holder, uint8 indexed tierN, uint256 bandId, uint256 tierZeroId);
    event TierBandsSealed(uint256 bandCount);

    /// @dev DN404's reconciliation burned band NFT `bandId`; `holder` can claim `amount` of escrow and
    /// the id is back on its band's free list.
    event EscrowReleased(address indexed holder, uint256 indexed bandId, uint256 amount);

    // ── Value-path events (emitted by Ops in the instance's context under delegatecall) ──────────
    event FreeMintClaimed(address indexed user);
    event Staked(address indexed user, uint256 amount);
    event Unstaked(address indexed user, uint256 amount, uint256 rewardPaid);
    event StakingRewardsClaimed(address indexed user, uint256 amount);

    // ── Graduation events (emitted by Ops in the instance's context under delegatecall) ──────────
    event LiquidityDeployed(address indexed deployer, uint256 amountToken, uint256 amountETH);

    /// @dev How graduation sized the pool's coin side. `availableCoin - tokensToPool == burned`, always.
    /// `availableCoin` is the live balance net of custodial liabilities (staking, tier escrow, unclaimed
    /// escrow release).
    event GraduationSupplyBurned(uint256 availableCoin, uint256 tokensToPool, uint256 burned);

    /// @dev Coin the venue was offered and declined, burned on its way back. Not emitted when zero.
    ///
    /// Note: A separate topic so {GraduationSupplyBurned}'s three fields keep summing.
    event GraduationResidueBurned(uint256 burned);

    /// @dev How graduation sized the pool's ETH side. `ethToPool` is the coin side valued at the curve's
    /// marginal price. `excessEth` is LP-share ETH the clamp could not place for lack of coin; it rides
    /// the 80/19/1 rail with `creatorCarveEth` and is reported apart from it.
    event GraduationEthDiverted(uint256 ethToPool, uint256 excessEth, uint256 creatorCarveEth);

    // ── Config-path events (emitted by Ops in the instance's context under delegatecall) ─────────
    event BondingOpenTimeSet(uint256 openTime);
    event BondingMaturityTimeSet(uint256 maturityTime);
    event BondingActiveChanged(bool active);
    event AgentDelegationChanged(bool enabled);
    event StakingActivated(address indexed stakingModule);
    event ModuleSet(bytes32 indexed role, address module);

    // ── DN404 unit override (shared: DN404 internals in both the instance and Ops read this) ────
    function _unit() internal view override returns (uint256) {
        return unit;
    }

    // ============ Staking-liability debit (shared) ============

    /// @dev Debits {stakingReserve} by `amount` paid to a staker, clamped at zero: a payout may exceed
    /// the tracked liability by truncation dust.
    function _debitStakingReserve(uint256 amount) internal {
        stakingReserve = amount >= stakingReserve ? 0 : stakingReserve - amount;
    }

    // ============ Config auth gate (shared) ============

    /// @dev Reverts `Unauthorized()` unless the caller is the owner, or a registry agent while
    /// {agentDelegationEnabled}. Gates non-custodial config and lifecycle actions only.
    ///
    /// Note: `isAgent` is read at call time, so a revoked agent is blocked at once. Value-extracting
    /// functions use bare `onlyOwner`, not this gate.
    function _requireOwnerOrAgent() internal view {
        if (msg.sender == owner()) return;
        if (agentDelegationEnabled && masterRegistry.isAgent(msg.sender)) return;
        revert Unauthorized();
    }

    // ============ Band lookup (shared) ============

    /// @dev Returns whether `id` lies in a band, and that band's index and weight. Does not revert,
    /// so each caller picks its own failure mode. O(bandCount).
    function _bandOf(uint256 id) internal view returns (bool found, uint256 idx, uint256 weight) {
        uint256 n = tierBands.length;
        for (uint256 i; i < n; ++i) {
            TierBand storage b = tierBands[i];
            if (id >= b.idStart && id <= b.idEnd) return (true, i, b.weight);
        }
    }

    // ============ Burn-safety hook (shared, hot path) ============
    // DN404 reaches these hooks by internal jump, so under `delegatecall` Ops runs its own compiled
    // copy. Both contracts MUST compile the same body, or `mintUp`'s escrow leg would run unhooked.

    /// @dev Returns true: enables {_afterNFTTransfers}.
    function _useAfterNFTTransfers() internal pure override returns (bool) {
        return true;
    }

    /// @dev Returns true only on an untiered instance. On a tiered one every coin-path debit burns the
    /// holder's tier NFT and credits its escrow; only an ERC721 transfer moves the NFT itself.
    ///
    /// Note: DN404's direct transfer moves ids off the sender's tail whenever the recipient crosses a
    /// whole-unit boundary, so a 1-wei ERC20 send (or an approved spender's `transferFrom`) could
    /// carry a tier NFT and its escrow. `tierBands.length == 0` equals `!_tiersSealed` (the seal
    /// pushes at least one band) and reads a slot {_afterNFTTransfers} has already warmed.
    function _useDirectTransfersIfPossible() internal view override returns (bool) {
        return tierBands.length == 0;
    }

    /// @dev Credits {pendingEscrowRelease} with the escrow behind each band NFT DN404 just burned,
    /// returns the id to its band's free list and moves the amount from {totalTierEscrow} to
    /// {totalPendingEscrowRelease}. Emits {EscrowReleased} per id.
    ///
    /// Note: Records only, with no external call: it runs mid-way through DN404's accounting, so
    /// moving value here would re-enter it. A burn is exactly `to[i] == address(0)`; a band id
    /// changing hands keeps its escrow. Bands lie above `idLimit` in ascending order, so
    /// `id < floor_` rules out a band without a walk.
    function _afterNFTTransfers(address[] memory from, address[] memory to, uint256[] memory ids)
        internal
        virtual
        override
    {
        uint256 bandCount = tierBands.length;
        if (bandCount == 0) return;

        uint256 floor_ = tierBands[0].idStart;
        uint256 unitSize = _unit();
        uint256 released;

        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            if (to[i] != address(0)) continue; // not a burn: mint or ordinary transfer
            uint256 id = ids[i];
            if (id < floor_) continue; // ordinary id space — the O(1) early-out
            (bool isBand, uint256 idx, uint256 weight) = _bandOf(id);
            if (!isBand) continue; // above the ordinary space but between bands: not reachable, cheap
            unchecked {
                uint256 amount = (weight - 1) * unitSize; // weight >= 2 is a seal invariant
                address holder = from[i];
                pendingEscrowRelease[holder] += amount;
                released += amount;
                bandFreed[idx].push(uint32(id)); // back on the free list; outstanding count falls with it
                emit EscrowReleased(holder, id, amount);
            }
        }

        if (released != 0) {
            // Checked: each outstanding band id added exactly `(w - 1) * unit` when issued and burns
            // once, so an underflow is a broken invariant and reverting is correct.
            totalTierEscrow -= released;
            totalPendingEscrowRelease += released;
        }
    }
}
