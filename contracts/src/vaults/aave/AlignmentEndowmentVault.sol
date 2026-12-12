// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { IAlignmentRegistry } from "../../master/interfaces/IAlignmentRegistry.sol";

/// @dev Minimal WETH surface used by the vault.
interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
    function approve(address, uint256) external returns (bool);
}

/// @dev Minimal ERC-4626 surface of the Aave `StaticATokenV2` (waEthWETH) — the non-rebasing yield engine.
interface IStataToken {
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
    function convertToAssets(uint256 shares) external view returns (uint256 assets);
    function maxWithdraw(address owner) external view returns (uint256 assets);
    function balanceOf(address) external view returns (uint256);
    function asset() external view returns (address);
}

/// @dev Read the current owner of a benefactor (collection instance) — follows ownership transfers.
interface IOwnable {
    function owner() external view returns (address);
}

/// @title AlignmentEndowmentVault
/// @notice Per-target Aave endowment: benefactors pool permanently donated principal into one
/// `StaticATokenV2` position, and its yield is split 80 creator / 19 target / 1 protocol.
///
/// @dev Note:
/// - Principal is a permanent donation. There is no refund path.
/// - Principal is pooled in `totalPrincipal`; a benefactor holds `principalShares` of it, so a
///   withdrawal or an impairment write-down lands on every benefactor pro-rata, in O(1).
/// - Every harvest splits the yield by the constant bps. The creator leg goes to a MasterChef
///   accumulator pulled through {claimYieldPurse}; the target leg goes to the registry's community
///   payout, read at send time; the protocol leg goes to `protocolTreasury`.
/// - Only a seated ambassador for `targetId`, while the target is curated, can withdraw principal,
///   through {execute}. Ambassador assignment gates nothing else.
/// - After de-curation, which is one-way, {releaseCorpusToCommunity} delivers what is left to the
///   community's registry-pinned sink.
/// - A withdrawal that leaves the pool priced under the share floor closes the round: the residual
///   principal is redeemed into `roundResidue` before the basis is zeroed, so `totalPrincipal == 0`
///   with ETH still in the position is unreachable.
/// - {migratePosition} is the owner's (the factory's) Aave-reserve-deprecation emergency; it
///   keeps per-benefactor accounting on-chain and closes intake.
/// - EIP-1167 clone, initialized once via {initialize}. The tradable-share and delegation methods of
///   `IAlignmentVault` revert `NotSupported`.
contract AlignmentEndowmentVault is ReentrancyGuard, Ownable, IAlignmentVault {
    // ============ Custom Errors ============
    // `AlreadyInitialized()` is inherited from solady Ownable.
    error InvalidAddress();
    error AmountMustBePositive();
    error AmountMismatch();
    error NativeOnly();
    error NoPrincipal();
    error NotAuthorized();
    error CommunityPayoutNotSet();
    error NotSupported();
    error BenefactorNotContract();
    error RedeemShortfall();
    error ExceedsDeployableCorpus();
    /// @dev {execute} targeted the stataToken, WETH, the vault itself, or the alignment registry.
    error ForbiddenExecuteTarget();
    /// @dev The vault has been migrated: intake is permanently closed.
    error VaultMigrated();
    /// @dev The alignment target is de-curated, so the ambassadors' deploy power is frozen. De-curation
    /// is one-way; what is still here leaves only through {releaseCorpusToCommunity}.
    error TargetDecurated();
    /// @dev {releaseCorpusToCommunity} was called while the target is still curated.
    error TargetStillCurated();
    /// @dev A deposit found the pool priced under the share floor with principal still in it: a round
    /// close is owed and has not run. Clears when the Aave liquidity crunch that caused it does.
    error RoundClosePending();

    // ============ Constants ============
    uint256 internal constant BPS = 10_000;
    /// @dev The protocol's share of each harvest, in basis points.
    uint256 internal constant PROTOCOL_BPS = 100; // 1%
    /// @dev The target's share of each harvest, in basis points.
    ///
    /// Note: The creator leg has no constant: it is what the other two legs leave, rounding dust
    /// included.
    uint256 internal constant TARGET_BPS = 1_900; // 19%

    /// @dev Fixed-point precision for the per-benefactor yield accumulator (MasterChef-style).
    uint256 internal constant ACC_PRECISION = 1e18;

    /// @dev A redemption short of the request by ≤ REDEEM_DUST is absorbed as ERC-4626 floor-rounding;
    /// a larger shortfall is an Aave liquidity event and reverts so the caller can retry.
    uint256 internal constant REDEEM_DUST = 1e6; // wei

    /// @dev The floor under the pool's price per share, as a reciprocal: a round ends once its principal
    /// is below `1 / MIN_SHARE_PRICE_INVERSE` of its share count.
    ///
    /// Note: Shares mint at `amount · shares / principal`, so a pool withdrawn to a sliver mints ever more
    /// shares until `amount · shares` overflows and intake bricks. The floor keeps the price in [1e-9, 1]
    /// and the share count under `Σ deposits · 1e9`. It is an overflow bound only.
    uint256 internal constant MIN_SHARE_PRICE_INVERSE = 1e9;

    // ============ Storage ============
    bool private _initialized;
    IStataToken public stataToken; // this clone's Aave position (waEthWETH)
    IWETH public weth;
    address public protocolTreasury; // 1% protocol cut sink
    IMasterRegistry public masterRegistry; // agent authorization
    address public alignmentToken; // satisfies registerVault's alignmentToken() check
    uint256 public targetId; // the alignment target this clone serves (for the stat surface / events)

    /// @dev Set once by {migratePosition}: the vault is decommissioned and intake is closed.
    bool public migrated;

    // ── Per-benefactor accounting ─────────────────────────────────────────────
    /// @dev A benefactor's weight in the pooled corpus, minted at deposit against the pool's live price
    /// (`totalPrincipal / totalPrincipalShares`). Live principal is {principalOf}.
    ///
    /// Note: Never burned or rescaled within a round: a withdrawal moves the price, not the shares, which
    /// keeps withdrawal O(1) over an unbounded benefactor set.
    mapping(address => uint256) public principalShares;
    /// @dev MasterChef reward debt (settled snapshot of `principalShares * acc / 1e18`).
    mapping(address => uint256) public rewardDebt;
    /// @dev Accrued, unclaimed creator yield (native ETH wei) held by the vault for the benefactor.
    mapping(address => uint256) public yieldPurse;
    /// @dev The funding round a benefactor's shares were minted in (see `fundingRound`).
    mapping(address => uint256) public fundingRoundOf;

    // ── Aggregates / accumulator ──────────────────────────────────────────────
    /// @dev The live principal basis: every wei of principal still in the Aave position. Grows on
    /// deposit; shrinks when principal is withdrawn ({execute}, {releaseCorpusToCommunity},
    /// {migratePosition}), on a round close, or on an impairment write-down.
    uint256 public totalPrincipal;
    /// @dev Σ live `principalShares` — the accumulator's weight denominator.
    uint256 public totalPrincipalShares;
    /// @dev Creator-yield-per-share accumulator, scaled by 1e18 (MasterChef).
    uint256 public accCreatorYieldPerShare;
    /// @dev Creator-leg yield (native ETH wei) the per-share accumulator could not yet express, held for
    /// a later harvest to credit (see {_creditCreatorLeg}).
    ///
    /// Note: Creator money, not corpus or a fee: no flush reaches it, and {totalYieldToCreators}
    /// excludes it.
    uint256 public creatorYieldRemainder;
    /// @dev Target-leg yield (native ETH wei) held because {_targetSink} was unset at crystallize time.
    /// Delivered by {flushTargetFees}.
    uint256 public accumulatedTargetFees;
    /// @dev Corpus a round close redeemed out of the Aave position, held as ETH until
    /// {flushRoundResidue} or {releaseCorpusToCommunity} delivers it.
    ///
    /// Note: Outside `totalPrincipal`, every {principalOf} and {currentPositionValue}. Kept apart
    /// from `accumulatedTargetFees` because only corpus is gated on curation and booked in
    /// {totalDeployedByTarget}; merged, a fee flush would move corpus past that gate, unbooked.
    uint256 public roundResidue;

    /// @dev The pool's funding round. A corpus spent to the last wei and then re-funded starts a new
    /// round, so the old shares do not price or dilute the new money.
    ///
    /// Note: Bookkeeping only; it gates nothing. Old shares retire lazily at each benefactor's next touch,
    /// settled against `_accAtRoundEnd`, so no earned creator yield is lost.
    uint256 public fundingRound;
    /// @dev `accCreatorYieldPerShare` as it stood when each closed round ended — the value a stale-round
    /// benefactor's final settlement is computed against.
    mapping(uint256 => uint256) internal _accAtRoundEnd;

    // ── Cumulative stat counters ──────────────────────────────────────────────
    uint256 internal _totalPrincipalCommittedAllTime; // monotonic Σ of all principal ever deposited
    uint256 internal _totalDeployedByTarget; // Σ principal that left the vault on the target's behalf
    uint256 internal _totalYieldToCreators; // Σ creator leg routed to the accumulator
    uint256 internal _totalYieldToTarget; // Σ target leg routed to the target sink
    uint256 internal _totalProtocolFees; // Σ protocol leg routed to protocolTreasury

    // ============ Events ============
    event PrincipalDeposited(address indexed benefactor, uint256 amount, uint256 indexed targetId, uint256 timestamp);
    event YieldDistributed(uint256 creatorLeg, uint256 targetLeg, uint256 protocolLeg, uint256 timestamp);
    event YieldClaimed(address indexed benefactor, address indexed recipient, uint256 amount);
    event ImpairmentRealized(uint256 shortfallBps, uint256 timestamp);
    event Migrated(address indexed to, uint256 amount);
    /// @dev Emitted when a fully-spent corpus is re-funded and a new share round opens.
    event FundingRoundOpened(uint256 indexed round, uint256 timestamp);
    /// @dev Emitted when a crystallized target leg is held in the vault because the target sink is unset.
    event TargetFeesAccrued(uint256 amount, uint256 totalAccrued);
    /// @dev Emitted when the accrued target leg is delivered to the community sink.
    event TargetFeesFlushed(address indexed payout, uint256 amount);
    /// @dev Emitted when a round close redeems the residual corpus out of the position into `roundResidue`.
    event RoundResidueAccrued(uint256 indexed round, uint256 amount, uint256 totalResidue);
    /// @dev Emitted when `roundResidue` is delivered to the curated target's sink by {flushRoundResidue}.
    event RoundResidueFlushed(address indexed payout, uint256 amount);
    /// @dev Emitted when an ambassador deploys corpus capital. `selector` is the first 4 bytes of `data`
    /// (0x00000000 for a plain value transfer).
    event CapitalDeployed(
        address indexed ambassador, address indexed to, uint256 value, bytes4 selector, uint256 timestamp
    );
    /// @dev Emitted when a de-curated target's remaining corpus is delivered to its community sink.
    /// Distinct from {CapitalDeployed} so the two exits stay separable off-chain despite sharing a counter.
    event CorpusReleased(address indexed payout, uint256 amount);

    constructor() {
        // Lock the implementation; clones initialize via initialize().
        _initialized = true;
    }

    /// @dev Initializes a freshly deployed clone and makes `_owner` its owner. Callable once.
    /// Reverts {InvalidAddress} if any address argument is zero.
    function initialize(
        address _owner,
        address _weth,
        address _stataToken,
        address _protocolTreasury,
        address _masterRegistry,
        address _alignmentToken,
        uint256 _targetId
    ) external {
        if (_initialized) revert AlreadyInitialized();
        if (
            _owner == address(0) || _weth == address(0) || _stataToken == address(0) || _protocolTreasury == address(0)
                || _masterRegistry == address(0) || _alignmentToken == address(0)
        ) revert InvalidAddress();
        _initialized = true;
        _initializeOwner(_owner);

        weth = IWETH(_weth);
        stataToken = IStataToken(_stataToken);
        protocolTreasury = _protocolTreasury;
        masterRegistry = IMasterRegistry(_masterRegistry);
        alignmentToken = _alignmentToken;
        targetId = _targetId;

        // The only token approval the vault ever grants; {execute}'s denylist relies on that.
        IWETH(_weth).approve(_stataToken, type(uint256).max);
    }

    // ============ Intake (deposit) ============

    /// @inheritdoc IAlignmentVault
    /// @dev Native ETH only: `currency` must be the zero Currency and `msg.value == amount`. Open to any
    /// caller. `benefactor` must be a contract, because the claim path reads `IOwnable(benefactor).owner()`.
    function receiveContribution(Currency currency, uint256 amount, address benefactor)
        external
        payable
        override
        nonReentrant
    {
        if (migrated) revert VaultMigrated(); // no intake into a decommissioned vault
        if (Currency.unwrap(currency) != address(0)) revert NativeOnly();
        if (amount == 0) revert AmountMustBePositive();
        if (msg.value != amount) revert AmountMismatch();
        if (benefactor == address(0)) revert InvalidAddress();
        if (benefactor.code.length == 0) revert BenefactorNotContract();
        _deposit(benefactor, amount);
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Direct ETH (e.g. from `weth.withdraw`) is accepted but NOT credited: principal is created only
    /// through {receiveContribution}.
    receive() external payable override { }

    /// @dev Crystallizes pending yield, writes down any impairment, then mints `benefactor` shares for
    /// `amount` at the pool's price. Reverts {RoundClosePending} under the share floor.
    function _deposit(address benefactor, uint256 amount) internal {
        // Harvest first, so pending yield is split at the pre-deposit weight and a newcomer captures none of it.
        _crystallizeYield();
        // Write an impaired basis down before pricing, so a newcomer buys in at what the position holds.
        _realizeImpairment();

        // A pool under the share floor with principal in it owes a round close. Every withdrawal closes
        // it except a partial {releaseCorpusToCommunity} during an Aave liquidity crunch on a de-curated
        // target. Minting here would break the `Σ · 1e9` share bound, so intake reverts until it clears.
        if (totalPrincipal != 0 && totalPrincipal * MIN_SHARE_PRICE_INVERSE < totalPrincipalShares) {
            revert RoundClosePending();
        }

        weth.deposit{ value: amount }(); // approval is set once in initialize
        stataToken.deposit(amount, address(this));

        // Re-funding a corpus spent to the last wei opens a new round: the old shares have no principal
        // behind them. Their accumulator is frozen so they still settle in full.
        if (totalPrincipal == 0 && totalPrincipalShares != 0) {
            _accAtRoundEnd[fundingRound] = accCreatorYieldPerShare;
            unchecked {
                ++fundingRound;
            }
            totalPrincipalShares = 0;
            emit FundingRoundOpened(fundingRound, block.timestamp);
        }

        // Settle at the old weight (retiring closed-round shares), then mint and re-baseline `rewardDebt`
        // so the new principal earns only future yield.
        _settle(benefactor);

        // `amount · shares / principal`: 1:1 on an untouched pool, more shares per ETH after a withdrawal.
        uint256 newShares = totalPrincipalShares == 0 ? amount : (amount * totalPrincipalShares) / totalPrincipal;

        principalShares[benefactor] += newShares;
        totalPrincipalShares += newShares;
        totalPrincipal += amount;
        rewardDebt[benefactor] = (principalShares[benefactor] * accCreatorYieldPerShare) / ACC_PRECISION;

        _totalPrincipalCommittedAllTime += amount;

        emit ContributionReceived(benefactor, amount);
        emit PrincipalDeposited(benefactor, amount, targetId, block.timestamp);
    }

    // ============ Yield (harvest) ============

    /// @dev Realizes the Aave yield above the principal basis and splits it 80 creator / 19 target /
    /// 1 protocol. Permissionless: the split and its destinations are fixed.
    function harvest() external nonReentrant {
        _crystallizeYield();
    }

    /// @dev The harvest body. Every path that moves principal runs it first, so pending yield is split
    /// rather than swept out with the principal.
    ///
    /// Note: Sends ETH. MUST be called only from a `nonReentrant` entrypoint.
    function _crystallizeYield() internal {
        // Spend any carried creator remainder before the early returns, so a vault with no further yield
        // (migrated, or closed under the floor) still credits it.
        _creditCreatorLeg(0);

        uint256 y = _pendingYield();
        if (y == 0) return;

        // `y > 0` implies position value > principal basis, which requires basis > 0. Guarded defensively.
        if (totalPrincipal == 0) return;

        uint256 got = _redeem(y);
        if (got == 0) return;

        // The creator leg absorbs the rounding dust.
        uint256 protocolLeg = (got * PROTOCOL_BPS) / BPS;
        uint256 targetLeg = (got * TARGET_BPS) / BPS;
        uint256 creatorLeg = got - protocolLeg - targetLeg;

        _creditCreatorLeg(creatorLeg);

        // Target + protocol legs are pushed out now (creator leg stays as ETH for `claimYieldPurse`).
        if (targetLeg > 0) {
            // Booked at accrual: the counter means "routed to this class", and a flush is a pure delivery.
            _totalYieldToTarget += targetLeg;
            address payout = _targetSink();
            if (payout == address(0)) {
                // No sink: hold the leg rather than revert, since a revert here would close deposit,
                // harvest and execute.
                accumulatedTargetFees += targetLeg;
                emit TargetFeesAccrued(targetLeg, accumulatedTargetFees);
            } else {
                // force-send: a target sink that rejects ETH must not brick harvest for everyone else.
                SafeTransferLib.forceSafeTransferETH(payout, targetLeg);
            }
        }
        if (protocolLeg > 0) {
            _totalProtocolFees += protocolLeg;
            SafeTransferLib.forceSafeTransferETH(protocolTreasury, protocolLeg);
        }

        emit YieldDistributed(creatorLeg, targetLeg, protocolLeg, block.timestamp);
        emit FeesAccumulated(got);
    }

    /// @dev Credits `leg` plus `creatorYieldRemainder` to the accumulator as far as whole per-share units
    /// can carry it, and carries the rest in `creatorYieldRemainder`. Pure accounting.
    ///
    /// Note: Near the share floor a pool carries ~1e27 shares per ETH, so a small leg buys no unit of
    /// movement. `_totalYieldToCreators` takes what the movement can demand, rounded up, so it is an upper
    /// bound on what creators can claim; with `creatorYieldRemainder` it sums to the creator legs exactly.
    function _creditCreatorLeg(uint256 leg) internal {
        uint256 pot = creatorYieldRemainder + leg;
        if (pot == 0) return;

        uint256 shares = totalPrincipalShares;
        if (shares == 0) {
            // No weight to divide by: hold the whole pot rather than strand it.
            creatorYieldRemainder = pot;
            return;
        }

        // The most accumulator movement `pot` can buy.
        uint256 perShare = (pot * ACC_PRECISION) / shares;
        if (perShare == 0) {
            // Not even one unit: hold the whole pot for a later harvest, and book nothing.
            creatorYieldRemainder = pot;
            return;
        }

        // What that movement can demand across the whole weight, rounded up so a sub-wei fraction is not
        // paid for once and credited again on every later harvest. `perShare · shares ≤ pot · ACC_PRECISION`,
        // so `cost ≤ pot`.
        uint256 cost = (perShare * shares + ACC_PRECISION - 1) / ACC_PRECISION;

        accCreatorYieldPerShare += perShare;
        _totalYieldToCreators += cost;
        // Strictly less than one unit's worth of wei (`shares / ACC_PRECISION`).
        creatorYieldRemainder = pot - cost;
    }

    // ============ Yield claim (creator) ============

    /// @dev Pays `benefactor`'s accrued creator yield in native ETH to `benefactor`'s current owner and
    /// returns the amount. Reverts {NotAuthorized} unless the caller is that owner or a platform agent.
    function claimYieldPurse(address benefactor) external nonReentrant returns (uint256 amount) {
        address creator = IOwnable(benefactor).owner();
        if (msg.sender != creator && !masterRegistry.isAgent(msg.sender)) revert NotAuthorized();

        // Settle any accrued-but-unmoved creator yield into the purse (effects) before paying it out.
        _settle(benefactor);
        amount = yieldPurse[benefactor];
        if (amount == 0) return 0;
        yieldPurse[benefactor] = 0; // effect before interaction (CEI)

        // force-send: a creator contract that rejects ETH must not be able to brick its own claim path.
        SafeTransferLib.forceSafeTransferETH(creator, amount);
        emit YieldClaimed(benefactor, creator, amount);
        emit FeesClaimed(benefactor, amount);
        return amount;
    }

    // ============ Target fee flush ============

    /// @dev Delivers `accumulatedTargetFees` to {_targetSink} and returns the amount. Permissionless; the
    /// destination is never caller-supplied. Reverts {CommunityPayoutNotSet} while the sink is unset.
    function flushTargetFees() external nonReentrant returns (uint256 amount) {
        address payout = _targetSink();
        if (payout == address(0)) revert CommunityPayoutNotSet();

        amount = accumulatedTargetFees;
        if (amount == 0) return 0;
        accumulatedTargetFees = 0; // effect before interaction (CEI)

        SafeTransferLib.forceSafeTransferETH(payout, amount);
        emit TargetFeesFlushed(payout, amount);
        return amount;
    }

    /// @dev Delivers `roundResidue` to {_targetSink} and returns the amount. Permissionless. Reverts
    /// {TargetDecurated} once the target is de-curated, and {CommunityPayoutNotSet} while no sink is set.
    ///
    /// Note: While curated this gives the ambassadors nothing new: an {execute} of the same value to the
    /// same sink is already theirs. After de-curation the residue's only exit is {releaseCorpusToCommunity}.
    function flushRoundResidue() external nonReentrant returns (uint256 amount) {
        if (!masterRegistry.alignmentRegistry().isAlignmentTargetActive(targetId)) revert TargetDecurated();
        address payout = _targetSink();
        if (payout == address(0)) revert CommunityPayoutNotSet();

        amount = roundResidue;
        if (amount == 0) return 0;
        roundResidue = 0; // effect before interaction (CEI)
        _totalDeployedByTarget += amount; // booked at departure, like every other booking on this counter

        SafeTransferLib.forceSafeTransferETH(payout, amount);
        emit RoundResidueFlushed(payout, amount);
        return amount;
    }

    // ============ Internal helpers ============

    /// @dev Returns the target's community payout, read live from the alignment registry's
    /// `getCommunityPayout(targetId)`. Zero means no sink exists yet.
    ///
    /// Note: The vault keeps no copy and no owner-writable fallback. The registry's write-once pin and
    /// payee-only `rotateCommunityPayout` bind only if this is the one address consulted.
    function _targetSink() internal view returns (address) {
        return masterRegistry.alignmentRegistry().getCommunityPayout(targetId);
    }

    /// @dev The accumulator value a benefactor's claim is measured against: the live one while their shares
    /// belong to the open round, otherwise the value frozen when their round closed.
    function _accFor(address benefactor) internal view returns (uint256) {
        uint256 round = fundingRoundOf[benefactor];
        return round == fundingRound ? accCreatorYieldPerShare : _accAtRoundEnd[round];
    }

    /// @dev Moves `benefactor`'s unsettled creator yield into their purse and re-baselines `rewardDebt`.
    /// Shares from a closed round are retired here, after settling in full against that round's frozen
    /// accumulator.
    function _settle(address benefactor) internal {
        uint256 round = fundingRoundOf[benefactor];
        uint256 acc = round == fundingRound ? accCreatorYieldPerShare : _accAtRoundEnd[round];
        uint256 accumulated = (principalShares[benefactor] * acc) / ACC_PRECISION;
        uint256 debt = rewardDebt[benefactor];
        if (accumulated > debt) {
            yieldPurse[benefactor] += accumulated - debt;
        }
        if (round == fundingRound) {
            rewardDebt[benefactor] = accumulated;
        } else {
            principalShares[benefactor] = 0;
            rewardDebt[benefactor] = 0;
            fundingRoundOf[benefactor] = fundingRound;
        }
    }

    /// @dev WETH value the vault could redeem from its stataToken position right now.
    function _stataValue() internal view returns (uint256) {
        return stataToken.convertToAssets(stataToken.balanceOf(address(this)));
    }

    /// @dev Yield = position value above the tracked principal basis, guarded against rounding underflow.
    function _pendingYield() internal view returns (uint256) {
        uint256 v = _stataValue();
        uint256 basis = totalPrincipal;
        return v > basis ? v - basis : 0;
    }

    /// @dev Redeems up to `assets` WETH from the stataToken, capped at `maxWithdraw`, unwraps it to native
    /// ETH and returns the amount redeemed.
    function _redeem(uint256 assets) internal returns (uint256) {
        uint256 avail = stataToken.maxWithdraw(address(this));
        uint256 amt = assets < avail ? assets : avail;
        if (amt > 0) {
            stataToken.withdraw(amt, address(this), address(this));
            weth.withdraw(amt);
        }
        return amt;
    }

    /// @dev If the pool is under the share floor (`MIN_SHARE_PRICE_INVERSE`), redeems the residual basis
    /// into `roundResidue` and zeroes `totalPrincipal`. Reverts {RedeemShortfall} on a shortfall above
    /// `REDEEM_DUST`. Emits {RoundResidueAccrued}.
    ///
    /// Note: Redeeming before zeroing keeps the residue from reading as yield, 80% of which would go to
    /// whoever opens the next round. Shares stay outstanding and retire lazily against `_accAtRoundEnd`.
    function _closeRoundIfPriceCollapsed() internal {
        uint256 shares = totalPrincipalShares;
        if (shares == 0) return;
        uint256 basis = totalPrincipal;
        if (basis == 0) return;
        if (basis * MIN_SHARE_PRICE_INVERSE >= shares) return;

        // ── Interaction with the trusted position only: the residue leaves Aave. ──
        uint256 got = _redeem(basis);
        if (got + REDEEM_DUST < basis) revert RedeemShortfall();

        // ── Effects: it is now vault-held corpus, and the basis behind the shares is gone. ──
        // Not booked in `_totalDeployedByTarget`: it has left the position but not the vault.
        roundResidue += got;
        totalPrincipal = 0;
        emit RoundResidueAccrued(fundingRound, got, roundResidue);
    }

    /// @dev Writes `totalPrincipal` down to the position's redeemable value if it is impaired. Emits
    /// {ImpairmentRealized}.
    ///
    /// Note: Runs on every path that reads or moves the basis, so no withdraw bound promises ETH the
    /// position cannot deliver and no emptied share keeps a ghost basis. A later Aave recovery is
    /// split as yield, not restored as principal.
    function _realizeImpairment() internal {
        uint256 basis = totalPrincipal;
        if (basis == 0) return;
        uint256 value = _stataValue();
        if (value >= basis) return;

        emit ImpairmentRealized(((basis - value) * BPS) / basis, block.timestamp);
        totalPrincipal = value;
    }

    // ============ Admin ============

    // The vault has no owner-side community-payout setter: the target sink is the registry's answer
    // alone (see `_targetSink`).

    /// @dev Owner-only Aave-reserve-deprecation emergency: redeems the whole principal and force-sends it
    /// to `to`, keeping per-benefactor accounting on-chain and closing intake. Reverts {NoPrincipal}
    /// when the basis is zero and {RedeemShortfall} on a shortfall above `REDEEM_DUST`. Emits {Migrated}.
    ///
    /// Note: `roundResidue` is not swept; it is already out of Aave, and {flushRoundResidue} and
    /// {releaseCorpusToCommunity} still reach it after a migrate.
    function migratePosition(address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert InvalidAddress();
        if (totalPrincipal == 0) revert NoPrincipal();

        // Harvest first, so pending yield is split rather than sent to `to` with the principal.
        _crystallizeYield();
        _realizeImpairment();

        uint256 amount = totalPrincipal;
        uint256 got = _redeem(amount);
        if (got + REDEEM_DUST < amount) revert RedeemShortfall();

        // Zero the basis, since the principal has left the position, and close intake. Per-benefactor
        // entries stay as the on-chain record for reconstructing each stake at the new venue.
        totalPrincipal = 0;
        migrated = true;

        if (got > 0) SafeTransferLib.forceSafeTransferETH(to, got);
        emit Migrated(to, got);
    }

    // ============ Target-sovereign deployment ============

    /// @dev Returns the ETH an ambassador may {execute}: `totalPrincipal`, clamped to the position's
    /// live value.
    ///
    /// Note: Value above the basis is unharvested yield and stays out of reach; on an impaired position
    /// the clamp keeps the bound within what the redeem can deliver.
    function deployableCorpus() public view returns (uint256) {
        uint256 basis = totalPrincipal;
        if (basis == 0) return 0;
        uint256 value = _stataValue();
        return value < basis ? value : basis;
    }

    /// @dev Redeems `value` of corpus and calls `to` with it and `data`, returning the call's result.
    /// Reverts {NotAuthorized} unless the caller is a seated ambassador for `targetId`, {TargetDecurated}
    /// once de-curated, {ForbiddenExecuteTarget}, {ExceedsDeployableCorpus} above {deployableCorpus}, and
    /// {RedeemShortfall} on a shortfall above `REDEEM_DUST`. Emits {CapitalDeployed}.
    ///
    /// Note: Trust: no whitelist and no creator approval; the target is sovereign over the corpus while it
    /// is curated. Unseating or de-curating stops the next withdrawal, never one already made.
    function execute(address to, uint256 value, bytes calldata data)
        external
        nonReentrant
        returns (bytes memory result)
    {
        // Harvest first: pending yield is split at the pre-deploy weight, and draining the last principal
        // would otherwise trap it behind `_crystallizeYield`'s `totalPrincipal == 0` guard.
        _crystallizeYield();
        _realizeImpairment();

        IAlignmentRegistry ar = masterRegistry.alignmentRegistry();
        if (!ar.isAmbassador(targetId, msg.sender)) revert NotAuthorized();
        if (!ar.isAlignmentTargetActive(targetId)) revert TargetDecurated();

        // The `value` bound does not bind what `data` can do. A zero-value call could move the vault's
        // stataToken or WETH without debiting `totalPrincipal`, leaving purses, `accumulatedTargetFees` and
        // `roundResidue` unbacked; or call the registry as this vault, which is the rotation key when a
        // community's payout is pinned to it (`rotateCommunityPayout`). The denylist is sufficient only
        // while the vault grants no approval but WETH → stataToken and has no EIP-1271
        // `isValidSignature`. A new contract that trusts msg.sender-is-a-vault joins this list.
        if (to == address(stataToken) || to == address(weth) || to == address(this) || to == address(ar)) {
            revert ForbiddenExecuteTarget();
        }

        if (value > deployableCorpus()) revert ExceedsDeployableCorpus();

        // The redeem is against the trusted stataToken/WETH, so it may precede the effects; the arbitrary
        // call stays last.
        uint256 got = _redeem(value);
        if (got + REDEEM_DUST < value) revert RedeemShortfall();

        // ── Effects (before the arbitrary external call) ──
        // Debit `got`, not `value`: the dust stays deployable principal instead of leaking into the next
        // harvest as yield. `got ≤ value ≤ deployableCorpus() ≤ totalPrincipal`, so no underflow.
        totalPrincipal -= got;
        _totalDeployedByTarget += got;
        _closeRoundIfPriceCollapsed();

        bytes4 selector;
        if (data.length >= 4) selector = bytes4(data[:4]);
        emit CapitalDeployed(msg.sender, to, got, selector, block.timestamp);

        // ── Interaction: the arbitrary external call ──
        // Forward `got`, not `value`, so a dusty redeem is not topped up from the creator purses.
        bool ok;
        (ok, result) = to.call{ value: got }(data);
        if (!ok) {
            // Bubble the callee's revert reason verbatim.
            assembly {
                revert(add(result, 0x20), mload(result))
            }
        }
        return result;
    }

    /// @dev Delivers a de-curated target's remaining corpus, plus `roundResidue`, to {_targetSink} and
    /// returns the amount. Permissionless; amount and destination are fixed. Reverts {TargetStillCurated}
    /// while curated and {CommunityPayoutNotSet} while no sink is set. Emits {CorpusReleased}.
    ///
    /// Note: Unlike {execute} it accepts a partial redeem, so an Aave liquidity crunch cannot hold the
    /// corpus hostage; the rest stays basis for the next call.
    function releaseCorpusToCommunity() external nonReentrant returns (uint256 amount) {
        IAlignmentRegistry ar = masterRegistry.alignmentRegistry();
        if (ar.isAlignmentTargetActive(targetId)) revert TargetStillCurated();

        address payout = _targetSink();
        if (payout == address(0)) revert CommunityPayoutNotSet();

        // Harvest first, as {execute} does.
        _crystallizeYield();
        _realizeImpairment();

        uint256 corpus = totalPrincipal;
        uint256 got;
        if (corpus != 0) {
            got = _redeem(corpus);

            // ── Effects before the send (CEI) ──
            // Debit `got`, as {execute} does.
            totalPrincipal -= got;
            _totalDeployedByTarget += got;
            // Close only on a full drain: a close after a partial would need a second redeem the same
            // crunch refuses. On a full drain the close moves dust basis into `roundResidue`, so a
            // repeated release cannot compound a dust-priced pool toward overflow.
            if (got + REDEEM_DUST >= corpus) _closeRoundIfPriceCollapsed(); // dust → `roundResidue`, swept below
        }

        // Sweep the residue of closed rounds into the same delivery, zeroed before the send (CEI).
        uint256 residue = roundResidue;
        if (residue != 0) {
            roundResidue = 0;
            _totalDeployedByTarget += residue;
        }
        amount = got + residue;
        if (amount == 0) return 0;

        // Force-send: a community sink that rejects ETH must not make its own corpus unreleasable.
        SafeTransferLib.forceSafeTransferETH(payout, amount);
        emit CorpusReleased(payout, amount);
        return amount;
    }

    // ============ Stat surface ============

    /// @dev Returns `totalPrincipal`, the live principal still in the Aave position.
    function totalPrincipalLocked() external view returns (uint256) {
        return totalPrincipal;
    }

    /// @dev Returns the monotonic sum of all principal ever committed to this vault.
    function totalPrincipalCommittedAllTime() external view returns (uint256) {
        return _totalPrincipalCommittedAllTime;
    }

    /// @dev Returns the principal that has left the vault on the target's behalf through {execute},
    /// {releaseCorpusToCommunity} and {flushRoundResidue}, booked at departure.
    function totalDeployedByTarget() external view returns (uint256) {
        return _totalDeployedByTarget;
    }

    /// @dev Returns the creator-leg yield the accumulator has credited: the split's creator legs less
    /// `creatorYieldRemainder`.
    function totalYieldToCreators() external view returns (uint256) {
        return _totalYieldToCreators;
    }

    /// @dev Returns the cumulative target-leg yield routed to the target sink.
    function totalYieldToTarget() external view returns (uint256) {
        return _totalYieldToTarget;
    }

    /// @dev Returns the cumulative protocol-leg yield routed to `protocolTreasury`.
    function totalProtocolFees() external view returns (uint256) {
        return _totalProtocolFees;
    }

    /// @dev Returns the live redeemable WETH value of the Aave position.
    function currentPositionValue() external view returns (uint256) {
        return _stataValue();
    }

    /// @dev Returns `benefactor`'s live principal: their share of `totalPrincipal`, or 0 for shares of a
    /// closed round.
    function principalOf(address benefactor) public view returns (uint256) {
        if (fundingRoundOf[benefactor] != fundingRound) return 0;
        uint256 shares = totalPrincipalShares;
        if (shares == 0) return 0;
        return (principalShares[benefactor] * totalPrincipal) / shares;
    }

    /// @dev Returns `benefactor`'s claimable creator yield in native ETH (see {_claimable}).
    function pendingYieldOf(address benefactor) external view returns (uint256) {
        return _claimable(benefactor);
    }

    /// @dev Total claimable creator yield = settled purse + live-unsettled accrual at current weight.
    function _claimable(address benefactor) internal view returns (uint256) {
        uint256 accumulated = (principalShares[benefactor] * _accFor(benefactor)) / ACC_PRECISION;
        uint256 debt = rewardDebt[benefactor];
        uint256 live = accumulated > debt ? accumulated - debt : 0;
        return yieldPurse[benefactor] + live;
    }

    // ============ IAlignmentVault views ============
    // Note: `alignmentToken()` (required by MasterRegistry.registerVault's staticcall) is the
    // auto-generated getter of the public `alignmentToken` storage var above — not in IAlignmentVault.

    /// @inheritdoc IAlignmentVault
    function vaultType() external pure override returns (string memory) {
        return "AaveEndowment";
    }

    /// @dev Returns true: the Aave position is wired at initialize and needs no pool key.
    function isLiquidityReady() external pure returns (bool) {
        return true;
    }

    /// @inheritdoc IAlignmentVault
    function description() external pure override returns (string memory) {
        return "Per-target endowment: permanent creator donations in Aave; yield 80/19/1.";
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Returns the harvestable yield still in the Aave position, a preview realized by {harvest}.
    function accumulatedFees() external view override returns (uint256) {
        return _pendingYield();
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Not tradable shares — the live principal basis still in the position.
    function totalShares() external view override returns (uint256) {
        return totalPrincipal;
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Returns `benefactor`'s live principal, which is never returned to them.
    function getBenefactorContribution(address benefactor) external view override returns (uint256) {
        return principalOf(benefactor);
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Not tradable shares — the benefactor's live principal, in wei.
    function getBenefactorShares(address benefactor) external view override returns (uint256) {
        return principalOf(benefactor);
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Returns `benefactor`'s claimable creator yield, pulled via {claimYieldPurse}. Principal is
    /// never claimable.
    function calculateClaimableAmount(address benefactor) external view override returns (uint256) {
        return _claimable(benefactor);
    }

    /// @inheritdoc IAlignmentVault
    function supportsCapability(bytes32 capability) external pure override returns (bool) {
        return capability == keccak256("YIELD_GENERATION");
    }

    /// @inheritdoc IAlignmentVault
    function currentPolicy() external pure override returns (bytes memory) {
        return "";
    }

    /// @inheritdoc IAlignmentVault
    function validateCompliance(address) external pure override returns (bool) {
        return true;
    }

    /// @inheritdoc IAlignmentVault
    /// @dev No delegation on an endowment — returns the benefactor itself.
    function getBenefactorDelegate(address benefactor) external pure override returns (address) {
        return benefactor;
    }

    // ============ Unsupported legacy API ============
    // An endowment has no tradable shares, per-caller fee claims or delegation: these revert {NotSupported}.

    /// @inheritdoc IAlignmentVault
    function claimFees() external pure override returns (uint256) {
        revert NotSupported();
    }

    /// @inheritdoc IAlignmentVault
    function delegateBenefactor(address) external pure override {
        revert NotSupported();
    }

    /// @inheritdoc IAlignmentVault
    function claimFeesAsDelegate(address[] calldata) external pure override returns (uint256) {
        revert NotSupported();
    }
}
