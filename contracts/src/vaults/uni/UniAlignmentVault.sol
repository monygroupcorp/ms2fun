// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/types/BalanceDelta.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { CurrencySettler } from "../../libraries/v4/CurrencySettler.sol";
import { LiquidityAmounts } from "../../libraries/v4/LiquidityAmounts.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IVaultPriceValidator } from "../../interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../master/interfaces/IAlignmentRegistry.sol";
import { IReferenceCheckpoint } from "../../interfaces/IReferenceCheckpoint.sol";
import { IRouteAcquirer } from "../../shared/RouteAcquirer.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { ReferenceQuote } from "../../shared/libraries/ReferenceQuote.sol";

interface IzRouterV4 {
    function swapV4(
        address to,
        bool exactOut,
        uint24 swapFee,
        int24 tickSpace,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut);
}

/// @dev ERC20 `decimals`, read once at {UniAlignmentVault.initialize}.
interface IERC20Metadata {
    function decimals() external view returns (uint8);
}

/// @title UniAlignmentVault
/// @notice Share-based vault that turns contributed ETH into a full-range Uniswap V4 position for an
/// alignment token and pays the position's LP fees out to benefactors.
///
/// @dev Note:
/// - An EIP-1167 clone, set up by {initialize}; the owner is the deploying factory.
/// - LP fees split 80/19/1: benefactors by share, the registry-pinned target sink, the protocol
///   treasury. The bps are constants with no setter.
/// - Every swap is floored against the DAO-pinned reference pool, so a permissionless caller cannot
///   loosen slippage on the vault's own swaps.
/// - Invariant: `sum(pendingETH) == totalPendingETH`.
contract UniAlignmentVault is ReentrancyGuard, Ownable, IUnlockCallback, IAlignmentVault {
    using CurrencyLibrary for Currency;
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencySettler for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    // ========== Custom Errors ==========

    error InvalidAddress();
    error TargetNotActive();
    error TokenNotInTarget();
    error AmountMustBePositive();
    error NoPendingETH();
    error NoAlignmentTarget();
    error PoolKeyNotSet();
    error InsufficientLiquidity();
    error InvalidPoolKey();
    error InvalidFeeTier();
    error InvalidTickSpacing();
    error AlignmentTokenNotInPool();
    error PoolMustContainETH();
    error InvalidCurrencyOrdering();
    error NoShares();
    error NoFeesToClaim();
    error InsufficientBalance();
    error TransferFailed();
    error NotBenefactor();
    error NotDelegate();
    /// @dev {setV4PoolKey} was called while this vault already holds a v4 position.
    error PoolKeyLocked();
    error DeviationTooHigh();
    error ExceedsMaxBps();
    error TreasuryNotSet();
    error AmountMismatch();
    error ContributionBelowMinimum();
    error TooManyConversionParticipants();
    error NoReferencePool();
    /// @dev The registry has no per-target sink pinned (`getCommunityPayout == address(0)`).
    error TargetSinkNotSet();
    error InsufficientOutput();
    error AcquirerEthMismatch();

    // ── Anti-DoS constants ────────────────────────────────────────────────
    uint256 public constant MIN_CONTRIBUTION = 0.001 ether;
    uint256 public constant MAX_CONVERSION_PARTICIPANTS = 500;

    // ── Solady ReentrancyGuard slot mirror ────────────────────────────────
    // Solady stores address(this) in this slot while a nonReentrant call is active, so
    // `sload(_RG_SLOT) == address(this)` means "mid-operation". The assert below fails the build if
    // the slot ever differs from `uint72(bytes9(keccak256("_REENTRANCY_GUARD_SLOT")))`.
    uint256 private constant _RG_SLOT = 0x929eee149b4bd21268;
    uint256 private constant _RG_SLOT_ASSERT =
        1 / (_RG_SLOT == uint256(uint72(bytes9(keccak256("_REENTRANCY_GUARD_SLOT")))) ? 1 : 0);

    function _isLocked() internal view returns (bool locked) {
        assembly { locked := eq(sload(_RG_SLOT), address()) }
    }

    // ========== Data Structures ==========

    /// @dev Callback data for V4 `modifyLiquidity` operations.
    struct ModifyLiquidityCallbackData {
        IPoolManager.ModifyLiquidityParams params;
    }

    // ========== Mappings ==========

    // Track total ETH contributed per benefactor (for bragging rights)
    mapping(address => uint256) public benefactorTotalETH;

    // Track shares issued to benefactors (for fee claims)
    mapping(address => uint256) public benefactorShares;

    // Track last claim state for multi-claim support
    mapping(address => uint256) public shareValueAtLastClaim;
    mapping(address => uint256) public lastClaimTimestamp;

    // Track pending contributions in current dragnet (reset after each conversion)
    mapping(address => uint256) public pendingETH;

    // Benefactor delegation (fee routing)
    mapping(address => address) public benefactorDelegate;

    // ========== Global State ==========

    uint256 public totalShares;
    uint256 public totalPendingETH;
    uint256 public accumulatedFees;
    /// @dev Cumulative fees per share, scaled by 1e18 (MasterChef accumulator).
    ///      `shareValueAtLastClaim[b]` is benefactor `b`'s reward debt against it.
    uint256 public accFeesPerShare;
    uint256 public totalLPUnits;
    uint256 public totalEthLocked;
    uint256 public totalUniqueBenefactors;
    uint256 public lastVaultFeeCollectionTime;
    uint256 public vaultFeeCollectionInterval = 1 days;

    /// @dev The protocol treasury's share of LP yield, in basis points.
    uint256 public constant PROTOCOL_CUT_BPS = 100;
    /// @dev The target sink's share of LP yield, in basis points.
    ///
    ///      Note: Benefactors have no constant: they take what the other two legs leave, rounding dust
    ///      included.
    uint256 public constant TARGET_CUT_BPS = 1900;
    /// @dev Destination of the protocol cut, set once at {initialize}.
    address public protocolTreasury;
    uint256 public accumulatedProtocolFees;
    /// @dev The accrued target cut awaiting {withdrawTargetFees}.
    uint256 public accumulatedTargetFees;

    // Dust accumulation
    uint256 public accumulatedDustShares;
    uint256 public dustDistributionThreshold = 1e18;

    // Conversion participants tracking (dragnet)
    address[] public conversionParticipants;
    mapping(address => uint256) public lastConversionParticipantIndex;

    // External contracts (storage, not immutable — required for clone pattern)
    address public weth;
    address public poolManager;
    address public alignmentToken;
    uint8 public alignmentTokenDecimals;
    PoolKey public v4PoolKey;

    // zRouter swap config (set once at initialize)
    address public zRouter;
    uint24 public zRouterFee;
    int24 public zRouterTickSpacing;

    // ETH -> alignment-token acquisition leg (owner-set, never zero once deployed by the factory).
    // The fixed zRouterFee/zRouterTickSpacing pool is the fallback it is handed on every call.
    IRouteAcquirer public acquirer;

    // Peripherals (set once at initialize, owner can update)
    IVaultPriceValidator public priceValidator;

    // Alignment target binding (set once at initialize)
    IAlignmentRegistry public alignmentRegistry;
    uint256 public alignmentTargetId;

    // Clone guard
    bool private _initialized;

    // ========== Configuration ==========

    uint24 public v3PreferredFee = 3000;
    uint256 public maxPriceDeviationBps = 500;

    // Position tracking
    int24 public lastTickLower;
    int24 public lastTickUpper;

    // ========== Events ==========

    event LiquidityAdded(uint256 ethSwapped, uint256 tokenReceived, uint256 lpPositionValue, uint256 sharesIssued);
    event DustDistributed(address indexed recipient, uint256 dustShares);

    event ProtocolYieldCollected(uint256 amount);
    event TargetYieldCollected(uint256 amount);
    event ProtocolFeesWithdrawn(uint256 amount);
    event TargetFeesWithdrawn(uint256 amount);

    event V4PoolKeyUpdated(bytes32 indexed poolId);
    event AcquirerUpdated(address indexed acquirer);
    event PriceValidatorUpdated(address indexed validator);
    event MaxPriceDeviationUpdated(uint256 newBps);
    event DustDistributionThresholdUpdated(uint256 newThreshold);
    event BenefactorDelegateSet(address indexed benefactor, address indexed delegate);

    // ========== Initialize (clone pattern) ==========

    /// @dev Initializes the clone once, owned by `_initialOwner`, serving `_alignmentToken` in target
    ///      `_alignmentTargetId`. Reverts {AlreadyInitialized} on a second call, {InvalidAddress} on a zero
    ///      dependency, {TreasuryNotSet} on a zero treasury, {TargetNotActive} or {TokenNotInTarget}.
    // slither-disable-next-line events-maths
    function initialize(
        address _initialOwner,
        address _weth,
        address _poolManager,
        address _alignmentToken,
        address _zRouter,
        uint24 _zRouterFee,
        int24 _zRouterTickSpacing,
        IVaultPriceValidator _priceValidator,
        IAlignmentRegistry _alignmentRegistry,
        uint256 _alignmentTargetId,
        address _protocolTreasury
    ) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;

        _initializeOwner(_initialOwner);

        if (_weth == address(0)) revert InvalidAddress();
        if (_poolManager == address(0)) revert InvalidAddress();
        if (_alignmentToken == address(0)) revert InvalidAddress();
        // zRouter has no setter, so a zero here would be permanent.
        if (_zRouter == address(0)) revert InvalidAddress();
        if (address(_alignmentRegistry) == address(0)) revert InvalidAddress();
        // The treasury has no setter, so a zero one would accrue the protocol cut into a bucket with no exit.
        if (_protocolTreasury == address(0)) revert TreasuryNotSet();
        if (!_alignmentRegistry.isAlignmentTargetActive(_alignmentTargetId)) revert TargetNotActive();
        if (!_alignmentRegistry.isTokenInTarget(_alignmentTargetId, _alignmentToken)) revert TokenNotInTarget();

        weth = _weth;
        poolManager = _poolManager;
        alignmentToken = _alignmentToken;
        zRouter = _zRouter;
        zRouterFee = _zRouterFee;
        zRouterTickSpacing = _zRouterTickSpacing;
        priceValidator = _priceValidator;
        alignmentRegistry = _alignmentRegistry;
        alignmentTargetId = _alignmentTargetId;
        protocolTreasury = _protocolTreasury;

        // Defaults that declaration initializers cannot set on a clone
        v3PreferredFee = 3000;
        maxPriceDeviationBps = 500;
        vaultFeeCollectionInterval = 1 days;
        dustDistributionThreshold = 1e18;

        try IERC20Metadata(_alignmentToken).decimals() returns (uint8 decimals) {
            alignmentTokenDecimals = decimals;
        } catch {
            alignmentTokenDecimals = 18;
        }
    }

    // ========== Fee Reception ==========

    /// @dev Credits `msg.sender` with a direct ETH contribution.
    ///
    ///      Note: ETH arriving while the reentrancy guard is held (a swap refund, the PoolManager settling
    ///      native ETH) is accepted untracked; rejecting it would revert the operation in progress.
    receive() external payable {
        if (!_isLocked()) _receiveExternalContribution();
    }

    function _receiveExternalContribution() private nonReentrant {
        if (msg.value == 0) revert AmountMustBePositive();
        _trackBenefactorContribution(msg.sender, msg.value);
        emit ContributionReceived(msg.sender, msg.value);
    }

    /// @dev Credits `benefactor` with `amount` of native ETH; `currency` is unused. Reverts
    ///      {AmountMismatch} unless `msg.value == amount`. Emits a {ContributionReceived} event.
    function receiveContribution(Currency currency, uint256 amount, address benefactor)
        external
        payable
        override
        nonReentrant
    {
        if (amount == 0) revert AmountMustBePositive();
        if (msg.value != amount) revert AmountMismatch();
        if (benefactor == address(0)) revert InvalidAddress();
        _trackBenefactorContribution(benefactor, amount);
        emit ContributionReceived(benefactor, amount);
    }

    function _trackBenefactorContribution(address benefactor, uint256 amount) internal {
        if (amount < MIN_CONTRIBUTION) revert ContributionBelowMinimum();
        if (pendingETH[benefactor] == 0) {
            if (conversionParticipants.length >= MAX_CONVERSION_PARTICIPANTS) revert TooManyConversionParticipants();
            conversionParticipants.push(benefactor);
        }
        if (benefactorTotalETH[benefactor] == 0) {
            totalUniqueBenefactors++;
        }
        benefactorTotalETH[benefactor] += amount;
        pendingETH[benefactor] += amount;
        totalPendingETH += amount;
    }

    // ========== Conversion & Liquidity ==========

    /// @dev Result of {_doSwapAndLP}. `ethUnabsorbed` is ETH offered to the position that
    ///      `modifyLiquidity` did not pull; it is re-credited to `totalPendingETH`.
    struct SwapLPResult {
        uint256 targetTokenReceived;
        uint256 liquidityUnitsAdded;
        uint256 ethDeployed;
        uint256 ethUnabsorbed;
    }

    /// @dev Converts all pending ETH into the V4 position and mints shares to its contributors.
    ///      Returns the swapped ETH plus tokens received, with the token side floored at
    ///      `max(minOutTarget, oracle floor)`. Permissionless; the caller is paid nothing.
    ///
    ///      Note: Against a V4 reference too short of history to price from, it records the pool, emits
    ///      {ReferenceQuote.ReferenceWarming} and returns 0 having converted nothing.
    // slither-disable-next-line reentrancy-benign,reentrancy-eth
    function convertAndAddLiquidity(uint256 minOutTarget) external nonReentrant returns (uint256 lpPositionValue) {
        if (minOutTarget == 0) revert AmountMustBePositive();
        if (totalPendingETH == 0) revert NoPendingETH();
        // A residual with no tracked participant waits for the next contribution and rides along.
        if (conversionParticipants.length == 0) revert NoPendingETH();
        if (alignmentToken == address(0)) revert NoAlignmentTarget();
        if (Currency.unwrap(v4PoolKey.currency0) == address(0) && Currency.unwrap(v4PoolKey.currency1) == address(0)) {
            revert PoolKeyNotSet();
        }
        // Before anything reads the price, so a cold V4 reference returns here and keeps its new record.
        if (!_referenceReady()) return 0;

        // Crystallize accrued LP fees before new shares mint, so a benefactor arriving in this convert
        // cannot dilute incumbents' uncollected fees. Bypasses the claim paths' collection interval.
        if (totalShares > 0 && totalLPUnits > 0) {
            _collectAndAccrueNow(true); // the reference was found ready above
        }

        int24 tickLower = TickMath.minUsableTick(v4PoolKey.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(v4PoolKey.tickSpacing);
        uint256 ethToAdd = totalPendingETH;

        uint256 proportionToSwap = priceValidator.calculateSwapProportion(
            alignmentToken, lastTickLower, lastTickUpper, poolManager, bytes32(PoolId.unwrap(v4PoolKey.toId()))
        );
        uint256 ethToSwap = (ethToAdd * proportionToSwap) / 1e18; // round down: excess stays as ethForLP

        // Floor the caller's slippage bound to an oracle-derived minimum so a permissionless caller
        // cannot pass loose minOut and sandwich the vault's own ETH->token swap.
        uint256 effMinOut = _floorTokenOut(ethToSwap, minOutTarget);
        SwapLPResult memory r = _doSwapAndLP(ethToAdd, ethToSwap, effMinOut, tickLower, tickUpper);

        address[] memory activeBenefactors = _getActiveBenefactors();
        _distributeSharesAndCleanup(ethToAdd, r.ethDeployed, r.ethUnabsorbed, r.liquidityUnitsAdded, activeBenefactors);

        lpPositionValue = ethToSwap + r.targetTokenReceived;
        emit LiquidityAdded(ethToSwap, r.targetTokenReceived, lpPositionValue, r.liquidityUnitsAdded);
    }

    // slither-disable-next-line arbitrary-send-eth,reentrancy-benign,unused-return
    function _doSwapAndLP(uint256 ethToAdd, uint256 ethToSwap, uint256 minOutTarget, int24 tickLower, int24 tickUpper)
        private
        returns (SwapLPResult memory r)
    {
        // The acquirer is not trusted: the vault checks its own token delta against the oracle floor and
        // its ETH balance against the exact spend, so a bad acquirer can fail a convert but never take or
        // strand the vault's ETH (a refund under the guard would go uncredited by `receive()`).
        uint256 tokenBefore = SafeTransferLib.balanceOf(alignmentToken, address(this));
        uint256 ethBefore = address(this).balance;
        acquirer.acquireV4{ value: ethToSwap }(alignmentToken, minOutTarget, zRouterFee, zRouterTickSpacing);
        r.targetTokenReceived = SafeTransferLib.balanceOf(alignmentToken, address(this)) - tokenBefore;
        if (r.targetTokenReceived < minOutTarget) revert InsufficientOutput();
        if (address(this).balance != ethBefore - ethToSwap) revert AcquirerEthMismatch();

        uint256 ethRemaining = ethToAdd - ethToSwap;
        (uint256 amount0, uint256 amount1) = Currency.unwrap(v4PoolKey.currency0) == alignmentToken
            ? (r.targetTokenReceived, ethRemaining)
            : (ethRemaining, r.targetTokenReceived);

        (uint128 liquidityUnits, uint256 ethDeposited) = _addToLpPosition(amount0, amount1, tickLower, tickUpper);
        r.liquidityUnitsAdded = uint256(liquidityUnits);
        totalLPUnits += r.liquidityUnitsAdded;

        // Clamped: fee credits can net the ETH delta up past `ethRemaining`.
        r.ethUnabsorbed = ethRemaining > ethDeposited ? ethRemaining - ethDeposited : 0;
        r.ethDeployed = ethToAdd - r.ethUnabsorbed;
    }

    // slither-disable-next-line divide-before-multiply
    function _distributeSharesAndCleanup(
        uint256 ethToAdd,
        uint256 ethDeployed,
        uint256 ethUnabsorbed,
        uint256 totalSharesIssued,
        address[] memory activeBenefactors
    ) private {
        uint256 totalSharesActuallyIssued = 0;
        address largestContributor = activeBenefactors[0];
        uint256 largestContribution = 0;

        // Cleared first (`activeBenefactors` is a memory copy), so the loop's re-registrations of
        // benefactors carrying a residual are the whole new participant set.
        _clearConversionParticipants();

        // `carriedTotal` sums the per-benefactor carries and `dustTaker` is the last benefactor eligible
        // for one, so the round-down remainder settles after the loop and
        // `sum(pendingETH) == totalPendingETH` (`invariant_pendingSumConsistency`).
        uint256 carriedTotal;
        address dustTaker;

        for (uint256 i = 0; i < activeBenefactors.length; i++) {
            address benefactor = activeBenefactors[i];
            uint256 contribution = pendingETH[benefactor];

            if (contribution > largestContribution) {
                largestContribution = contribution;
                largestContributor = benefactor;
            }

            uint256 sharePercent = (contribution * 1e18) / ethToAdd; // round down: dust tracked separately
            uint256 sharesToIssue = (totalSharesIssued * sharePercent) / 1e18; // round down: dust accumulated and redistributed

            benefactorShares[benefactor] += sharesToIssue;
            totalShares += sharesToIssue;
            // New shares carry debt at the current accumulator → cannot claim pre-existing fees,
            // and prior holders are NOT diluted (accFeesPerShare is unchanged by minting).
            shareValueAtLastClaim[benefactor] += (sharesToIssue * accFeesPerShare) / 1e18;
            totalSharesActuallyIssued += sharesToIssue;

            // Each benefactor's pro-rata share of the unabsorbed residual stays theirs and buys them
            // shares in the batch that deploys it.
            if (ethUnabsorbed != 0) {
                uint256 carried = (contribution * ethUnabsorbed) / ethToAdd; // round down; remainder settled below
                pendingETH[benefactor] = carried;
                if (carried != 0) {
                    conversionParticipants.push(benefactor);
                    carriedTotal += carried;
                }
                dustTaker = benefactor;
            } else {
                pendingETH[benefactor] = 0;
            }
        }

        if (ethUnabsorbed != 0) {
            // The round-down remainder goes to the last eligible benefactor, so carries sum to
            // `ethUnabsorbed` exactly.
            uint256 dust = ethUnabsorbed - carriedTotal;
            if (dust != 0 && dustTaker != address(0)) {
                if (pendingETH[dustTaker] == 0) conversionParticipants.push(dustTaker);
                pendingETH[dustTaker] += dust;
            }
        }

        uint256 dust = totalSharesIssued - totalSharesActuallyIssued;
        accumulatedDustShares += dust;

        if (accumulatedDustShares >= dustDistributionThreshold) {
            uint256 dustToDistribute = accumulatedDustShares;
            benefactorShares[largestContributor] += dustToDistribute;
            totalShares += dustToDistribute;
            shareValueAtLastClaim[largestContributor] += (dustToDistribute * accFeesPerShare) / 1e18;
            accumulatedDustShares = 0;
            emit DustDistributed(largestContributor, dustToDistribute);
        }

        // Informational only: share math keys off shares and `accFeesPerShare`.
        totalEthLocked += ethDeployed;
        // Equals the sum of the `pendingETH` carries written above.
        totalPendingETH = ethUnabsorbed;
    }

    // ========== Fee Claims ==========

    function _claimVaultFees() internal virtual returns (uint256 ethCollected, uint256 tokenCollected) {
        if (totalLPUnits == 0) {
            return (0, 0);
        }

        if (poolManager.code.length == 0) {
            return (0, 0);
        }

        IPoolManager.ModifyLiquidityParams memory params = IPoolManager.ModifyLiquidityParams({
            tickLower: lastTickLower, tickUpper: lastTickUpper, liquidityDelta: 0, salt: 0
        });

        ModifyLiquidityCallbackData memory lpData = ModifyLiquidityCallbackData({ params: params });

        bytes memory result = IPoolManager(poolManager).unlock(abi.encode(lpData));
        BalanceDelta delta = abi.decode(result, (BalanceDelta));

        int128 delta0 = delta.amount0();
        int128 delta1 = delta.amount1();

        bool currency0IsETH = v4PoolKey.currency0.isAddressZero();

        if (currency0IsETH) {
            ethCollected = delta0 > 0 ? uint256(int256(delta0)) : 0;
            tokenCollected = delta1 > 0 ? uint256(int256(delta1)) : 0;
        } else {
            ethCollected = delta1 > 0 ? uint256(int256(delta1)) : 0;
            tokenCollected = delta0 > 0 ? uint256(int256(delta0)) : 0;
        }

        return (ethCollected, tokenCollected);
    }

    /// @dev Returns the DAO-pinned {ReferencePool} for this (target, token), poking a kind-1 (ZAMM
    ///      checkpoint) reference first. Reverts {NoReferencePool} if unset.
    ///
    ///      Note: The poke keeps an in-use checkpoint's averaging window close to its nominal length;
    ///      the observation it records is under a window old, so it never feeds this read.
    // slither-disable-next-line unused-return
    function _referencePool() internal returns (IAlignmentRegistry.ReferencePool memory ref) {
        ref = alignmentRegistry.getReferencePool(alignmentTargetId, alignmentToken);
        if (ref.pool == address(0)) revert NoReferencePool();
        if (ref.kind == 1) IReferenceCheckpoint(ref.pool).checkpoint();
    }

    /// @dev Returns whether the reference can price now; a V4 one is recorded first ({ReferenceQuote.v4Ready}).
    function _referenceReady() internal returns (bool) {
        return ReferenceQuote.v4Ready(
            alignmentRegistry,
            alignmentTargetId,
            alignmentToken,
            alignmentRegistry.getReferencePool(alignmentTargetId, alignmentToken)
        );
    }

    // slither-disable-next-line unused-return
    /// @dev Returns `max(callerMin, floor)`, where `floor` is the reference-priced token out for `ethIn`
    ///      less `maxPriceDeviationBps`.
    ///
    ///      Note: Fails closed: an unset reference reverts {NoReferencePool} and an unusable one reverts in
    ///      {ReferenceQuote.ethFor}, so a permissionless caller cannot disable the floor.
    function _floorTokenOut(uint256 ethIn, uint256 callerMin) internal returns (uint256) {
        IAlignmentRegistry.ReferencePool memory ref = _referencePool();
        uint256 ethPerTokenUnit =
            ReferenceQuote.ethFor(alignmentRegistry, priceValidator, alignmentTargetId, alignmentToken, ref, 1e18);
        uint256 expectedOut = ethIn * 1e18 / ethPerTokenUnit;
        uint256 floor = expectedOut * (10000 - maxPriceDeviationBps) / 10000; // round down: lenient floor
        return callerMin > floor ? callerMin : floor;
    }

    function _convertVaultFeesToEth(uint256 tokenAmount) internal returns (uint256 ethReceived) {
        if (tokenAmount == 0) return 0;

        // Sell-side minimum from the same reference as {_floorTokenOut}, failing closed the same way, so
        // a permissionless fee-collection caller cannot sandwich the vault's token->ETH swap.
        IAlignmentRegistry.ReferencePool memory ref = _referencePool();
        uint256 ethEstimate = ReferenceQuote.ethFor(
            alignmentRegistry, priceValidator, alignmentTargetId, alignmentToken, ref, tokenAmount
        );
        uint256 minEthOut = ethEstimate * (10000 - maxPriceDeviationBps) / 10000; // round down: lenient floor

        // Sold into the vault's own pool tier, which holds its position and so has depth. The
        // factory-wide zRouter tier need not hold liquidity for this token, and a swap there reverts
        // `CurrencyNotSettled`.
        SafeTransferLib.safeApproveWithRetry(alignmentToken, zRouter, tokenAmount);
        (, ethReceived) = IzRouterV4(zRouter)
            .swapV4(
                address(this),
                false,
                v4PoolKey.fee,
                v4PoolKey.tickSpacing,
                alignmentToken,
                address(0),
                tokenAmount,
                minEthOut,
                type(uint256).max
            );
    }

    // slither-disable-next-line incorrect-equality,reentrancy-benign,reentrancy-no-eth,timestamp
    function _collectAndAccumulateVaultFees() internal {
        if (
            block.timestamp >= lastVaultFeeCollectionTime + vaultFeeCollectionInterval
                || lastVaultFeeCollectionTime == 0
        ) {
            // A V4 reference too short of history leaves the token side for a later collect instead
            // of reverting the claim.
            _collectAndAccrueNow(_referenceReady());
        }
    }

    /// @dev Collects LP fees and splits them via {_splitAndAccrueVaultFees}, with no interval gate.
    ///      With `sellTokens` false only the ETH side is split; the token balance waits for a collect
    ///      whose reference can price it.
    function _collectAndAccrueNow(bool sellTokens) internal {
        (uint256 ethCollected,) = _claimVaultFees();
        // The whole token balance: no token is in flight at either call site, so it is exactly fees
        // plus LP-add residue (and any earlier unsold side), all of which belong to the split.
        uint256 ethFromTokens =
            sellTokens ? _convertVaultFeesToEth(SafeTransferLib.balanceOf(alignmentToken, address(this))) : 0;

        uint256 totalCollected = ethCollected + ethFromTokens;
        if (totalCollected > 0) {
            _splitAndAccrueVaultFees(totalCollected);
            lastVaultFeeCollectionTime = block.timestamp;
        }
    }

    /// @dev Splits `totalCollected` ETH into the protocol and target buckets by bps and accrues the
    ///      remainder to benefactors. Emits {FeesAccumulated}, and {ProtocolYieldCollected} and
    ///      {TargetYieldCollected} when nonzero.
    function _splitAndAccrueVaultFees(uint256 totalCollected) internal {
        uint256 protocolCut = (totalCollected * PROTOCOL_CUT_BPS) / 10000; // 1% — round down
        uint256 targetCut = (totalCollected * TARGET_CUT_BPS) / 10000; // 19% — round down
        uint256 benefactorAmount = totalCollected - protocolCut - targetCut; // 80% remainder-safe

        _accrueFees(benefactorAmount);
        accumulatedProtocolFees += protocolCut;
        accumulatedTargetFees += targetCut;

        emit FeesAccumulated(benefactorAmount);
        if (protocolCut > 0) emit ProtocolYieldCollected(protocolCut);
        if (targetCut > 0) emit TargetYieldCollected(targetCut);
    }

    /// @dev Collects vault fees, then pays the caller's unclaimed fees to their delegate, or to them
    ///      if none. Returns the amount paid. Reverts {NoShares} or {NoFeesToClaim}.
    // slither-disable-next-line reentrancy-benign
    function claimFees() external override nonReentrant returns (uint256 ethClaimed) {
        _collectAndAccumulateVaultFees();

        address benefactor = msg.sender;

        if (benefactorShares[benefactor] == 0) revert NoShares();
        if (accumulatedFees == 0) revert NoFeesToClaim();

        uint256 currentShareValue = (benefactorShares[benefactor] * accFeesPerShare) / 1e18; // round down: favors vault (MasterChef accumulator)

        ethClaimed = currentShareValue > shareValueAtLastClaim[benefactor]
            ? currentShareValue - shareValueAtLastClaim[benefactor]
            : 0;

        if (ethClaimed == 0) revert NoFeesToClaim();

        shareValueAtLastClaim[benefactor] = currentShareValue;
        lastClaimTimestamp[benefactor] = block.timestamp;

        address recipient = benefactorDelegate[benefactor];
        if (recipient == address(0)) recipient = benefactor;

        if (address(this).balance < ethClaimed) revert InsufficientBalance();
        // A recipient rejecting plain ETH receives WETH instead of bricking the claim.
        SmartTransferLib.smartTransferETH(recipient, ethClaimed, weth);

        emit FeesClaimed(benefactor, ethClaimed);

        return ethClaimed;
    }

    // ========== Fee Accumulation ==========

    /// @dev Adds `amount` to `accumulatedFees` and, when shares exist, to `accFeesPerShare`.
    ///
    ///      Note: Minting raises only the new holder's debt, so incumbents' entitlement is preserved.
    function _accrueFees(uint256 amount) internal {
        accumulatedFees += amount;
        if (totalShares > 0) {
            accFeesPerShare += (amount * 1e18) / totalShares;
        }
    }

    // ========== Internal Helpers ==========

    function _getActiveBenefactors() internal view returns (address[] memory) {
        return conversionParticipants;
    }

    function _clearConversionParticipants() internal {
        while (conversionParticipants.length > 0) {
            conversionParticipants.pop();
        }
    }

    // slither-disable-next-line unused-return
    function _addToLpPosition(uint256 amount0, uint256 amount1, int24 tickLower, int24 tickUpper)
        internal
        virtual
        returns (uint128 liquidityUnits, uint256 ethDeposited)
    {
        if (amount0 == 0 || amount1 == 0) revert AmountMustBePositive();

        lastTickLower = tickLower;
        lastTickUpper = tickUpper;

        Currency currency0 = v4PoolKey.currency0;
        Currency currency1 = v4PoolKey.currency1;

        if (!currency0.isAddressZero()) {
            SafeTransferLib.safeApproveWithRetry(Currency.unwrap(currency0), address(poolManager), amount0);
        }
        if (!currency1.isAddressZero()) {
            SafeTransferLib.safeApproveWithRetry(Currency.unwrap(currency1), address(poolManager), amount1);
        }

        PoolId poolId = v4PoolKey.toId();
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(IPoolManager(poolManager), poolId);
        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(tickUpper);
        uint128 liquidityToAdd =
            LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, amount0, amount1);
        if (liquidityToAdd == 0) revert InsufficientLiquidity();
        int256 liquidityDelta = int256(uint256(liquidityToAdd));

        IPoolManager.ModifyLiquidityParams memory params = IPoolManager.ModifyLiquidityParams({
            tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: liquidityDelta, salt: 0
        });

        ModifyLiquidityCallbackData memory lpData = ModifyLiquidityCallbackData({ params: params });

        bytes memory result = IPoolManager(poolManager).unlock(abi.encode(lpData));

        BalanceDelta delta = abi.decode(result, (BalanceDelta));

        // ETH pulled is the negative (owed) delta on the ETH leg; a non-negative one means none.
        int128 ethDelta = currency0.isAddressZero() ? delta.amount0() : delta.amount1();
        ethDeposited = ethDelta < 0 ? uint256(uint128(-ethDelta)) : 0;

        liquidityUnits = liquidityToAdd;

        return (liquidityUnits, ethDeposited);
    }

    /// @dev Runs the `modifyLiquidity` encoded in `data`, settles its deltas and returns the encoded
    ///      `BalanceDelta`. Reverts {Unauthorized} for any caller but the PoolManager.
    // slither-disable-next-line unused-return
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();

        ModifyLiquidityCallbackData memory lpData = abi.decode(data, (ModifyLiquidityCallbackData));

        (BalanceDelta delta,) = IPoolManager(poolManager).modifyLiquidity(v4PoolKey, lpData.params, "");

        _settleLPDelta(delta);

        return abi.encode(delta);
    }

    function _settleLPDelta(BalanceDelta delta) internal {
        int128 delta0 = delta.amount0();
        int128 delta1 = delta.amount1();

        IPoolManager pm = IPoolManager(poolManager);

        if (delta0 < 0) {
            v4PoolKey.currency0.settle(pm, address(this), uint128(-delta0), false);
        } else if (delta0 > 0) {
            v4PoolKey.currency0.take(pm, address(this), uint128(delta0), false);
        }

        if (delta1 < 0) {
            v4PoolKey.currency1.settle(pm, address(this), uint128(-delta1), false);
        } else if (delta1 > 0) {
            v4PoolKey.currency1.take(pm, address(this), uint128(delta1), false);
        }
    }

    // ========== Pool Validation ==========

    function _validateV4Pool(PoolKey memory poolKey) internal view {
        if (Currency.unwrap(poolKey.currency0) == address(0) && Currency.unwrap(poolKey.currency1) == address(0)) {
            revert InvalidPoolKey();
        }

        if (poolKey.fee != 500 && poolKey.fee != 3000 && poolKey.fee != 10000) revert InvalidFeeTier();

        if (poolKey.fee == 500) {
            if (poolKey.tickSpacing != 10) revert InvalidTickSpacing();
        } else if (poolKey.fee == 3000) {
            if (poolKey.tickSpacing != 60) revert InvalidTickSpacing();
        } else if (poolKey.fee == 10000) {
            if (poolKey.tickSpacing != 200) revert InvalidTickSpacing();
        }

        address currency0Addr = Currency.unwrap(poolKey.currency0);
        address currency1Addr = Currency.unwrap(poolKey.currency1);

        if (currency0Addr != alignmentToken && currency1Addr != alignmentToken) revert AlignmentTokenNotInPool();

        bool hasNativeETH = currency0Addr == address(0) || currency1Addr == address(0);
        if (!hasNativeETH) revert PoolMustContainETH();

        if (currency0Addr >= currency1Addr) revert InvalidCurrencyOrdering();
    }

    /// @dev Reverts if the configured V4 pool key is invalid.
    function validateCurrentPoolKey() external view {
        PoolKey memory key = v4PoolKey;
        _validateV4Pool(key);
    }

    /// @dev Returns whether a V4 pool key and a price validator are configured, so an LP add will not
    ///      revert on missing config. `currency1` is the token side; native ETH sorts to `currency0`.
    function isLiquidityReady() external view returns (bool) {
        return Currency.unwrap(v4PoolKey.currency1) != address(0) && address(priceValidator) != address(0);
    }

    // ========== Query Functions ==========

    function getBenefactorContribution(address benefactor) external view override returns (uint256) {
        return benefactorTotalETH[benefactor];
    }

    function getBenefactorShares(address benefactor) external view override returns (uint256) {
        return benefactorShares[benefactor];
    }

    function calculateClaimableAmount(address benefactor) external view override returns (uint256) {
        uint256 currentShareValue = (benefactorShares[benefactor] * accFeesPerShare) / 1e18; // round down: favors vault (MasterChef accumulator)
        return currentShareValue > shareValueAtLastClaim[benefactor]
            ? currentShareValue - shareValueAtLastClaim[benefactor]
            : 0;
    }

    /// @dev Returns `benefactor`'s unclaimed fees, net of reward debt.
    function getUnclaimedFees(address benefactor) external view returns (uint256) {
        uint256 currentShareValue = (benefactorShares[benefactor] * accFeesPerShare) / 1e18; // round down: favors vault (MasterChef accumulator)
        return currentShareValue > shareValueAtLastClaim[benefactor]
            ? currentShareValue - shareValueAtLastClaim[benefactor]
            : 0;
    }

    // ========== Vault Info (IAlignmentVault Interface) ==========

    function vaultType() external pure override returns (string memory) {
        return "UniswapV4LP";
    }

    function description() external pure override returns (string memory) {
        return
            "Full-range liquidity provision on Uniswap V4 with automated fee compounding and benefactor share distribution";
    }

    function supportsCapability(bytes32 capability) external pure override returns (bool) {
        return capability == keccak256("YIELD_GENERATION") || capability == keccak256("BENEFACTOR_DELEGATION");
    }

    function currentPolicy() external pure override returns (bytes memory) {
        return "";
    }

    function validateCompliance(address) external pure override returns (bool) {
        return true;
    }

    // ========== Benefactor Delegation ==========

    /// @dev Sets `delegate` to receive the caller's fee claims; zero removes it. Reverts {NotBenefactor}
    ///      for a non-benefactor. Emits a {BenefactorDelegateSet} event.
    function delegateBenefactor(address delegate) external override {
        if (benefactorShares[msg.sender] == 0 && benefactorTotalETH[msg.sender] == 0) revert NotBenefactor();
        benefactorDelegate[msg.sender] = delegate;
        emit BenefactorDelegateSet(msg.sender, delegate);
    }

    function getBenefactorDelegate(address benefactor) external view override returns (address) {
        address delegate = benefactorDelegate[benefactor];
        return delegate == address(0) ? benefactor : delegate;
    }

    /// @dev Claims fees for every one of `benefactors` and pays the total to the caller in one
    ///      transfer. Reverts {NotDelegate} unless the caller is each one's delegate.
    // slither-disable-next-line reentrancy-benign
    function claimFeesAsDelegate(address[] calldata benefactors)
        external
        override
        nonReentrant
        returns (uint256 totalClaimed)
    {
        _collectAndAccumulateVaultFees();

        for (uint256 i = 0; i < benefactors.length; i++) {
            address benefactor = benefactors[i];

            if (benefactorDelegate[benefactor] != msg.sender) revert NotDelegate();
            if (benefactorShares[benefactor] == 0) revert NoShares();

            if (accumulatedFees == 0) continue;

            uint256 currentShareValue = (benefactorShares[benefactor] * accFeesPerShare) / 1e18; // round down: favors vault (MasterChef accumulator)

            uint256 ethClaimed = currentShareValue > shareValueAtLastClaim[benefactor]
                ? currentShareValue - shareValueAtLastClaim[benefactor]
                : 0;

            if (ethClaimed > 0) {
                shareValueAtLastClaim[benefactor] = currentShareValue;
                lastClaimTimestamp[benefactor] = block.timestamp;
                totalClaimed += ethClaimed;
                emit FeesClaimed(benefactor, ethClaimed);
            }
        }

        if (totalClaimed == 0) revert NoFeesToClaim();
        if (address(this).balance < totalClaimed) revert InsufficientBalance();

        // WETH fallback, as in {claimFees}.
        SmartTransferLib.smartTransferETH(msg.sender, totalClaimed, weth);
    }

    // ========== Configuration ==========

    /// @dev Sets the V4 pool key after validating it. Owner-only. Reverts {PoolKeyLocked} once a
    ///      position exists. Emits a {V4PoolKeyUpdated} event.
    ///
    ///      Note: Only the ticks are stored; the poolId comes from `v4PoolKey` live. Re-pointing it under
    ///      a position would orphan the position and revert every fee collect, claim and convert.
    function setV4PoolKey(PoolKey calldata newPoolKey) external onlyOwner {
        if (totalLPUnits != 0) revert PoolKeyLocked();
        _validateV4Pool(newPoolKey);
        v4PoolKey = newPoolKey;
        emit V4PoolKeyUpdated(keccak256(abi.encode(newPoolKey)));
    }

    /// @dev Sets the acquirer that buys the alignment token on convert. Owner-only; reverts
    ///      {InvalidAddress} on zero. Emits an {AcquirerUpdated} event.
    function setAcquirer(address newAcquirer) external onlyOwner {
        if (newAcquirer == address(0)) revert InvalidAddress();
        acquirer = IRouteAcquirer(newAcquirer);
        emit AcquirerUpdated(newAcquirer);
    }

    /// @dev Sets the price validator that floors swaps. Owner-only. Emits a {PriceValidatorUpdated} event.
    function setPriceValidator(address validator) external onlyOwner {
        priceValidator = IVaultPriceValidator(validator);
        emit PriceValidatorUpdated(validator);
    }

    /// @dev Sets the swap floor's allowed deviation to `newBps`. Owner-only; reverts {DeviationTooHigh}
    ///      above 2000.
    function setMaxPriceDeviationBps(uint256 newBps) external onlyOwner {
        if (newBps > 2000) revert DeviationTooHigh();
        maxPriceDeviationBps = newBps;
        emit MaxPriceDeviationUpdated(newBps);
    }

    /// @dev Sets the dust-share distribution threshold to `newThreshold`. Owner-only; reverts
    ///      {AmountMustBePositive} on zero.
    ///
    ///      Note: The 1e18 default assumes an 18-decimal alignment token.
    function setDustDistributionThreshold(uint256 newThreshold) external onlyOwner {
        if (newThreshold == 0) revert AmountMustBePositive();
        dustDistributionThreshold = newThreshold;
        emit DustDistributionThresholdUpdated(newThreshold);
    }

    // ========== Protocol / Target Yield ==========

    /// @dev Sends `accumulatedProtocolFees` to `protocolTreasury`. Permissionless.
    // slither-disable-next-line arbitrary-send-eth,reentrancy-events
    function withdrawProtocolFees() external {
        if (protocolTreasury == address(0)) revert TreasuryNotSet();
        uint256 amount = accumulatedProtocolFees;
        if (amount == 0) revert NoFeesToClaim();
        accumulatedProtocolFees = 0;
        (bool success,) = payable(protocolTreasury).call{ value: amount }("");
        if (!success) revert TransferFailed();
        emit ProtocolFeesWithdrawn(amount);
    }

    /// @dev Sends `accumulatedTargetFees` to `alignmentRegistry.getCommunityPayout(alignmentTargetId)`.
    ///      Permissionless; the destination is never caller-supplied. Reverts {TargetSinkNotSet} when
    ///      unset, while the cut keeps accruing.
    // slither-disable-next-line reentrancy-events
    function withdrawTargetFees() external {
        address sink = alignmentRegistry.getCommunityPayout(alignmentTargetId);
        if (sink == address(0)) revert TargetSinkNotSet();
        uint256 amount = accumulatedTargetFees;
        accumulatedTargetFees = 0;
        SafeTransferLib.forceSafeTransferETH(sink, amount);
        emit TargetFeesWithdrawn(amount);
    }
}
