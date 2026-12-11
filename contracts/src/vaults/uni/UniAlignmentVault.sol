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

/// @notice ERC20 interface with decimals (used only for token setup)
interface IERC20Metadata {
    function decimals() external view returns (uint8);
}

/**
 * @title UniAlignmentVault
 * @notice Share-based vault for collecting and distributing fees from ms2fun ecosystem
 * @dev Clone-compatible (EIP-1167): initialized via initialize() instead of constructor.
 *      Swap and price validation are delegated to peripheral contracts.
 *      Implements IAlignmentVault interface for governance compliance.
 */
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
    /// @notice `setV4PoolKey` was called while this vault already holds a v4 position.
    error PoolKeyLocked();
    error DeviationTooHigh();
    error ExceedsMaxBps();
    error TreasuryNotSet();
    error AmountMismatch();
    error ContributionBelowMinimum();
    error TooManyConversionParticipants();
    error NoReferencePool();
    /// @dev withdrawTargetFees: the registry has no per-target alignment sink pinned
    ///      (`getCommunityPayout == address(0)`). Accrual still happens; only the push is gated.
    error TargetSinkNotSet();
    error InsufficientOutput();
    error AcquirerEthMismatch();

    // ── Anti-DoS constants ────────────────────────────────────────────────
    uint256 public constant MIN_CONTRIBUTION = 0.001 ether;
    uint256 public constant MAX_CONVERSION_PARTICIPANTS = 500;

    // ── Solady ReentrancyGuard slot mirror ────────────────────────────────
    // Solady stores address(this) in this slot while a nonReentrant call is active (codesize() when
    // idle), so `sload(_RG_SLOT) == address(this)` means "mid-operation". Compile-time asserted so a
    // Solady change that moves the slot breaks the build instead of silently disabling the check.
    uint256 private constant _RG_SLOT = 0x929eee149b4bd21268;
    uint256 private constant _RG_SLOT_ASSERT =
        1 / (_RG_SLOT == uint256(uint72(bytes9(keccak256("_REENTRANCY_GUARD_SLOT")))) ? 1 : 0);

    function _isLocked() internal view returns (bool locked) {
        assembly { locked := eq(sload(_RG_SLOT), address()) }
    }

    // ========== Data Structures ==========

    /// @notice Callback data for V4 modifyLiquidity operations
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
    /// @notice Cumulative fees-per-share scaled by 1e18 (MasterChef accumulator).
    ///         `shareValueAtLastClaim[b]` is reinterpreted as benefactor b's reward debt.
    uint256 public accFeesPerShare;
    uint256 public totalLPUnits;
    uint256 public totalEthLocked;
    uint256 public totalUniqueBenefactors;
    uint256 public lastVaultFeeCollectionTime;
    uint256 public vaultFeeCollectionInterval = 1 days;

    // Protocol yield cut: the 80/19/1 alignment law
    /// @notice Protocol treasury cut of LP yield: 1%. Compile-time constant with no owner setter. The
    ///         destination is fixed too: `protocolTreasury` is set once at `initialize` from the
    ///         deploying factory's immutable.
    uint256 public constant PROTOCOL_CUT_BPS = 100;
    /// @notice Per-target alignment sink cut of LP yield: 19%. Compile-time constant.
    uint256 public constant TARGET_CUT_BPS = 1900;
    // Benefactors take the remainder (8000 bps = 80%), computed as total - protocol - target so the
    // three legs can never exceed the collected fees (rounding dust favors benefactors).
    address public protocolTreasury;
    uint256 public accumulatedProtocolFees;
    /// @notice The accrued 19% target-alignment cut awaiting push to the registry-pinned sink.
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

    /// @notice Initialize the vault clone with all required dependencies
    /// @dev Called once by the factory after EIP-1167 cloning. Sets owner to msg.sender (factory).
    /// @param _weth WETH contract address
    /// @param _poolManager Uniswap V4 PoolManager address
    /// @param _alignmentToken Target community token to buy and LP
    /// @param _zRouter zRouter V4 swap router address
    /// @param _zRouterFee Fee tier for zRouter swaps
    /// @param _zRouterTickSpacing Tick spacing for zRouter swaps
    /// @param _priceValidator Oracle/TWAP price validator for manipulation protection
    /// @param _alignmentRegistry Registry that manages approved alignment targets
    /// @param _alignmentTargetId ID of the alignment target this vault serves
    /// @param _protocolTreasury Destination of the 1% protocol yield cut; fixed for the vault's life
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
        // No setter exists for zRouter after initialize; a zero here permanently kills this vault's
        // acquisition path with no repair possible post-deploy.
        if (_zRouter == address(0)) revert InvalidAddress();
        if (address(_alignmentRegistry) == address(0)) revert InvalidAddress();
        // The 1% protocol cut accrues from the first fee collection and the destination has no setter, so
        // a zero treasury would accrue into a bucket with no exit (mirrors ZAMMAlignmentVault.initialize).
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

    /// @notice Accept direct ETH contributions, crediting msg.sender as the benefactor.
    /// @dev ETH arriving during an active vault operation (the reentrancy guard is held), e.g. a zRouter
    ///      swap-dust refund or the V4 PoolManager settling native ETH, is accepted without being tracked;
    ///      rejecting it would revert mid-convertAndAddLiquidity and brick the conversion. Only ETH
    ///      arriving outside an operation is a contribution (mirrors ZAMMAlignmentVault.receive).
    receive() external payable {
        if (!_isLocked()) _receiveExternalContribution();
    }

    function _receiveExternalContribution() private nonReentrant {
        if (msg.value == 0) revert AmountMustBePositive();
        _trackBenefactorContribution(msg.sender, msg.value);
        emit ContributionReceived(msg.sender, msg.value);
    }

    /// @notice Receive an alignment contribution, crediting the specified benefactor
    /// @dev Called by project instances routing their alignment tax to this vault.
    /// @param currency Currency of the contribution (unused — vault only accepts native ETH)
    /// @param amount Contribution amount in wei
    /// @param benefactor Address to credit for this contribution (typically the project instance)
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

    /**
     * @notice Convert accumulated pending ETH to alignment token and add liquidity to V4.
     * @dev Permissionless — the caller is paid nothing for the call.
     *      Uses priceValidator for manipulation checks and proportion calculation.
     *      Uses swapRouter for the actual DEX swap.
     * @param minOutTarget Minimum alignment tokens to receive (slippage protection)
     *      Against a V4 reference too short of history to price from, it records the pool, emits
     *      {ReferenceQuote.ReferenceWarming} and returns 0 having converted nothing; retry it later.
     * @return lpPositionValue Total value of LP position added (ethSwapped + tokenReceived), or 0 when warming
     */
    // ── Internal result structs for convertAndAddLiquidity helpers ──────────────
    struct SwapLPResult {
        uint256 targetTokenReceived;
        uint256 liquidityUnitsAdded;
        // ETH actually deployed into the position this convert (swapped leg + ETH leg genuinely LP'd).
        uint256 ethDeployed;
        // ETH offered to the position but not pulled by modifyLiquidity (rounding residual); this is
        // re-credited to totalPendingETH so it is never stranded.
        uint256 ethUnabsorbed;
    }

    // slither-disable-next-line reentrancy-benign,reentrancy-eth
    function convertAndAddLiquidity(uint256 minOutTarget) external nonReentrant returns (uint256 lpPositionValue) {
        if (minOutTarget == 0) revert AmountMustBePositive();
        if (totalPendingETH == 0) revert NoPendingETH();
        // A rounding residual re-credited to totalPendingETH (see _distributeSharesAndCleanup) can
        // leave totalPendingETH > 0 with no tracked participant. Converting that alone would revert on
        // the empty activeBenefactors[0] access, so it counts as nothing to convert until a real
        // contribution re-registers a participant, and the residual rides along.
        if (conversionParticipants.length == 0) revert NoPendingETH();
        if (alignmentToken == address(0)) revert NoAlignmentTarget();
        if (Currency.unwrap(v4PoolKey.currency0) == address(0) && Currency.unwrap(v4PoolKey.currency1) == address(0)) {
            revert PoolKeyNotSet();
        }
        // Before anything reads the price, so a cold V4 reference returns here and keeps its new record.
        if (!_referenceReady()) return 0;

        // Crystallize LP fees accrued in the existing position into `accFeesPerShare` before the new
        // shares mint in `_distributeSharesAndCleanup`, so a benefactor arriving in this convert cannot
        // dilute incumbents' earned but uncollected fees. It bypasses the 1-day collection interval that
        // the claim paths keep. Gated on a position existing with incumbents to protect; the first
        // convert has neither, and `_claimVaultFees` returns zero when no fee is owed.
        if (totalShares > 0 && totalLPUnits > 0) {
            _collectAndAccrueNow(true); // the reference was found ready above
        }

        int24 tickLower = TickMath.minUsableTick(v4PoolKey.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(v4PoolKey.tickSpacing);
        uint256 ethToAdd = totalPendingETH;

        // The oracle floor (Via-quote + minOut, enforced below via `_floorTokenOut`) is the uniform
        // anti-fail-open guard across every vault family.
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
        // The acquirer picks the route, falling back to the fixed zRouterFee/zRouterTickSpacing swapV4
        // pool. It is not trusted: the vault measures its own token delta against the oracle floor and
        // its own ETH balance against the exact spend, so a bad acquirer can fail a convert but never
        // take or strand the vault's ETH. A refund would otherwise vanish from the books, since
        // `receive()` does not credit ETH that arrives under the reentrancy guard.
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

        // ETH offered to the position (ethRemaining) that modifyLiquidity did not pull is rounding
        // residual; re-credit it (via ethUnabsorbed) so it is spendable on the next convert.
        // ethDeposited <= ethRemaining (liquidity is sized by the binding leg), but clamp against fee
        // credits that could net the ETH delta up.
        r.ethUnabsorbed = ethRemaining > ethDeposited ? ethRemaining - ethDeposited : 0;
        // ETH actually deployed = everything offered minus what came back as residual. Equivalently
        // ethToSwap (spent to acquire the token leg) + ethDeposited (ETH leg genuinely LP'd).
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

        // Cleared before the loop, which re-registers the benefactors that carry a residual.
        // `activeBenefactors` is a memory copy (`_getActiveBenefactors` returns the storage array by
        // value), so emptying storage first makes the re-registrations the whole new participant set.
        _clearConversionParticipants();

        // Carry-forward bookkeeping for the unabsorbed ETH, as in `ZAMMAlignmentVault._addLiquidity`:
        // `carriedTotal` is the sum of the per-benefactor carries and `dustTaker` the last benefactor
        // eligible for one, so the round-down remainder settles after the loop and `sum(pendingETH)`
        // stays exactly equal to `totalPendingETH`.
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

            // Each benefactor's own pro-rata share of the unabsorbed residual is carried forward, so ETH
            // that did not become liquidity stays theirs and buys them shares in the batch that deploys
            // it. Zeroing instead would leave `totalPendingETH` with no `pendingETH` backing it, and the
            // next batch's attribution shortfall would land in `accumulatedDustShares`.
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
            // Hand the round-down remainder to the last eligible benefactor so the carried amounts sum to
            // `ethUnabsorbed` exactly; no wei of `totalPendingETH` is left unowned
            // (`invariant_pendingSumConsistency`).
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

        // Reward debt for newly-issued shares is set inline at issuance above (MasterChef pattern);
        // existing holders are not re-watermarked, so their accrued entitlement is preserved.
        //
        // totalEthLocked credits ETH actually deployed into the position, not the ethToAdd offered.
        // Only its public getter reads it; share math keys off shares and accFeesPerShare.
        totalEthLocked += ethDeployed;
        // Re-credit the unabsorbed residual so no ETH becomes unspendable. The carry-forward loop owns it
        // per benefactor, so this total is exactly the sum of the `pendingETH` entries it wrote, and the
        // participants carrying them are already pushed.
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

    /// @dev The owner-pinned {ReferencePool} for this (target, token); an unset one reverts {NoReferencePool}.
    ///      A kind-1 reference is a ZAMM checkpoint, which only remembers the price when someone calls it, and
    ///      a read averages from the newest observation at least the window old. Left to a keeper, an idle
    ///      checkpoint's newest such observation can be days old, and the floor then averages over days.
    ///      Poking it here records an observation on every floor read, so while the vault is in use a later
    ///      read averages over its window plus at most the gap between two vault actions or one `PERIOD`,
    ///      whichever is longer. The observation this records is under a window old, so it never feeds this
    ///      read; recording mid-block is safe (see the checkpoint), and a poke within `PERIOD` is a no-op.
    // slither-disable-next-line unused-return
    function _referencePool() internal returns (IAlignmentRegistry.ReferencePool memory ref) {
        ref = alignmentRegistry.getReferencePool(alignmentTargetId, alignmentToken);
        if (ref.pool == address(0)) revert NoReferencePool();
        if (ref.kind == 1) IReferenceCheckpoint(ref.pool).checkpoint();
    }

    /// @dev Whether the reference can price a convert now; a V4 one is recorded first ({ReferenceQuote.v4Ready}).
    function _referenceReady() internal returns (bool) {
        return ReferenceQuote.v4Ready(
            alignmentRegistry,
            alignmentTargetId,
            alignmentToken,
            alignmentRegistry.getReferencePool(alignmentTargetId, alignmentToken)
        );
    }

    // slither-disable-next-line unused-return
    /// @dev Floor a caller-supplied token-out minimum to a canonical-reference-derived value for the
    ///      vault's ETH->token swap. Reads the owner-pinned {ReferencePool} for this (target, token) from
    ///      the registry and prices it via the validator's pinned-pool TWAP path. Fails closed: an
    ///      unset reference reverts {NoReferencePool}, and an unusable one reverts inside
    ///      the oracle {ReferenceQuote.ethFor} reads, so a permissionless caller can never disable the floor by pointing at
    ///      a thin pool. 1e18 is the reference token amount; the pinned quote is linear so the per-unit
    ///      price cancels the decimals.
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

        // Derive the sell-side minimum from the same canonical reference as the buy-side floor, so a
        // permissionless fee-collection caller cannot sandwich the vault's token->ETH swap. Fails
        // closed: an unset reference reverts {NoReferencePool} and an unusable one reverts inside
        // the oracle {ReferenceQuote.ethFor} reads. The registry setter guarantees a usable reference for any approved target.
        IAlignmentRegistry.ReferencePool memory ref = _referencePool();
        uint256 ethEstimate = ReferenceQuote.ethFor(
            alignmentRegistry, priceValidator, alignmentTargetId, alignmentToken, ref, tokenAmount
        );
        uint256 minEthOut = ethEstimate * (10000 - maxPriceDeviationBps) / 10000; // round down: lenient floor

        // Sold into the vault's own pool tier, the pool its position sits in and so one with depth,
        // not the factory-wide zRouterFee/zRouterTickSpacing tier: that tier is network-wide and need
        // not hold any liquidity for this token (on mainnet the ETH/CULT and ETH/MS2 3000/60 pools hold
        // none), and a swap there settles the input against nothing and reverts CurrencyNotSettled,
        // bricking every convert after the first and every claim. zRouter builds a hookless key, which
        // every vault pool key is.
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
            // A claim marks a V4 reference the way a sweep does. One too short of history to price the
            // token side leaves that side here for a later collect instead of reverting the claim.
            _collectAndAccrueNow(_referenceReady());
        }
    }

    /// @dev Collect LP fees and route them through the 80/19/1 split with no collection-interval gate.
    ///      The interval throttles only the user-facing `claimFees`/`claimFeesAsDelegate` paths; the
    ///      pre-weight-change crystallization in `convertAndAddLiquidity` calls this directly, because
    ///      deferring the collect past a share mint dilutes incumbents. `_claimVaultFees` returns zero
    ///      when no fees are owed, so a convert with nothing to crystallize accrues nothing.
    ///      `sellTokens` false collects and splits the ETH side only: the alignment-token balance needs the
    ///      reference to price its sale, and stays in the vault until a collect that can price it.
    function _collectAndAccrueNow(bool sellTokens) internal {
        (uint256 ethCollected,) = _claimVaultFees();
        // Convert the vault's whole alignment-token balance, not just what this collect returned.
        // `_doSwapAndLP` offers the acquired tokens to the position, which consumes only what the binding
        // leg needs; the difference stays in the vault (the ETH side of that rounding is re-credited
        // through `ethUnabsorbed`). The vault holds no alignment token in flight at either call site
        // (this runs before `_doSwapAndLP` inside `convertAndAddLiquidity`, and outside it on the claim
        // paths), so the balance is exactly fees plus residue, and both belong to the 80/19/1 split.
        // A balance left by an earlier collect that could not price it is swept up here the same way.
        uint256 ethFromTokens =
            sellTokens ? _convertVaultFeesToEth(SafeTransferLib.balanceOf(alignmentToken, address(this))) : 0;

        uint256 totalCollected = ethCollected + ethFromTokens;
        if (totalCollected > 0) {
            _splitAndAccrueVaultFees(totalCollected);
            lastVaultFeeCollectionTime = block.timestamp;
        }
    }

    /// @dev Apply the 80/19/1 alignment law to a freshly-collected `totalCollected` ETH: 1% to the
    ///      protocol bucket, 19% to the per-target sink bucket, and the remainder (80%) accrued to
    ///      benefactors. Protocol + target are computed by bps; benefactors take the remainder so the
    ///      three legs can never exceed `totalCollected` (rounding dust favors benefactors).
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

    /// @notice Claim accumulated LP yield fees for the caller
    /// @dev Triggers vault fee collection first, then pays the caller's unclaimed delta.
    ///      Fees are routed to the benefactor's delegate if one is set.
    /// @return ethClaimed ETH transferred to caller (or their delegate)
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
        // WETH-fallback transfer: a benefactor/delegate that is a smart wallet rejecting plain ETH
        // still receives its yield as WETH instead of bricking the claim.
        SmartTransferLib.smartTransferETH(recipient, ethClaimed, weth);

        emit FeesClaimed(benefactor, ethClaimed);

        return ethClaimed;
    }

    // ========== Fee Accumulation ==========

    /// @dev Accrue fees into both the lifetime total and the per-share accumulator.
    ///      Existing holders' entitlement (shares*accFeesPerShare - debt) is preserved when new
    ///      shares mint later, because minting only raises the new holder's debt, not accPerShare.
    ///      If totalShares == 0 the amount is recorded in accumulatedFees but not attributable; fees only
    ///      accrue after a conversion has minted shares, so that path is not reached in normal operation.
    ///      `internal` rather than `private` so test harnesses can drive the accumulator through the same
    ///      arithmetic production uses.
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

        // ETH actually pulled by modifyLiquidity for this add = the negative (owed) delta on the ETH
        // leg. currency0 is native ETH for every valid pool key here (address(0) is the smallest
        // address, so it sorts to currency0). A non-negative delta means the position took no ETH
        // (e.g. fully token-bound, or fee credits netted the leg up) → ethDeposited = 0.
        int128 ethDelta = currency0.isAddressZero() ? delta.amount0() : delta.amount1();
        ethDeposited = ethDelta < 0 ? uint256(uint128(-ethDelta)) : 0;

        liquidityUnits = liquidityToAdd;

        return (liquidityUnits, ethDeposited);
    }

    /// @notice Uniswap V4 PoolManager unlock callback for modifyLiquidity operations
    /// @dev Only callable by the PoolManager. Executes the liquidity modification and settles deltas.
    /// @param data ABI-encoded ModifyLiquidityCallbackData
    /// @return ABI-encoded BalanceDelta from the liquidity modification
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

    /// @notice Validate the currently configured V4 pool key (reverts if invalid)
    function validateCurrentPoolKey() external view {
        PoolKey memory key = v4PoolKey;
        _validateV4Pool(key);
    }

    /// @notice Whether this vault is operationally wired for liquidity provision.
    /// @dev True once a V4 pool key (token side set) and a price validator are configured, so the
    ///      wizard only offers a venue whose graduation LP add will not revert on missing config.
    ///      `currency1` is the alignment-token side (native ETH is always `currency0 == address(0)`);
    ///      an unset pool key leaves both currencies zero.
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
        // Net of the reward-debt watermark, matching getUnclaimedFees and the claimFees write path.
        uint256 currentShareValue = (benefactorShares[benefactor] * accFeesPerShare) / 1e18; // round down: favors vault (MasterChef accumulator)
        return currentShareValue > shareValueAtLastClaim[benefactor]
            ? currentShareValue - shareValueAtLastClaim[benefactor]
            : 0;
    }

    /// @notice Get the unclaimed fee delta for a benefactor since their last claim
    /// @param benefactor Address to query
    /// @return Unclaimed ETH amount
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

    /// @notice Set a delegate to receive fee claims on behalf of the caller
    /// @dev Caller must be an existing benefactor. Set to address(0) to remove delegation.
    /// @param delegate Address that will receive fee payouts for the caller
    function delegateBenefactor(address delegate) external override {
        if (benefactorShares[msg.sender] == 0 && benefactorTotalETH[msg.sender] == 0) revert NotBenefactor();
        benefactorDelegate[msg.sender] = delegate;
        emit BenefactorDelegateSet(msg.sender, delegate);
    }

    function getBenefactorDelegate(address benefactor) external view override returns (address) {
        address delegate = benefactorDelegate[benefactor];
        return delegate == address(0) ? benefactor : delegate;
    }

    /// @notice Batch claim fees for multiple benefactors as their registered delegate
    /// @dev Caller must be the delegate for every benefactor in the array. Sends one lump-sum payment.
    /// @param benefactors Array of benefactor addresses to claim for
    /// @return totalClaimed Total ETH sent to the caller (delegate)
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

        // WETH-fallback transfer (see claimFees): the delegate may be a smart wallet rejecting ETH.
        SmartTransferLib.smartTransferETH(msg.sender, totalClaimed, weth);
    }

    // ========== Configuration ==========

    /// @notice Set the Uniswap V4 pool key for liquidity operations
    /// @dev Validates fee tier, tick spacing, currency ordering, and alignment token presence.
    ///
    ///      Locked once a position exists. The position is identified by (poolId, tickLower, tickUpper),
    ///      but only the ticks are stored; `unlockCallback` reads `v4PoolKey` live for the poolId.
    ///      Re-pointing the key while `totalLPUnits != 0` leaves the real position orphaned under the old
    ///      poolId and aims every later call at a position that was never opened. The fee poke
    ///      `_claimVaultFees` makes is a zero-`liquidityDelta` `modifyLiquidity`, which v4 refuses on an
    ///      empty position with `Position.CannotUpdateEmptyPosition`, so `claimFees`,
    ///      `claimFeesAsDelegate` and `convertAndAddLiquidity` would all revert and the benefactors' 80%
    ///      leg would be unreachable until the key is put back, with nothing on chain saying so.
    ///
    ///      `ZAMMAlignmentVault.setPoolKey` has the same guard against `principalInvariant`. Wiring an
    ///      unwired vault is unaffected: `totalLPUnits` is zero until the first `convertAndAddLiquidity`.
    /// @param newPoolKey V4 PoolKey struct identifying the target pool
    function setV4PoolKey(PoolKey calldata newPoolKey) external onlyOwner {
        if (totalLPUnits != 0) revert PoolKeyLocked();
        _validateV4Pool(newPoolKey);
        v4PoolKey = newPoolKey;
        emit V4PoolKeyUpdated(keccak256(abi.encode(newPoolKey)));
    }

    /// @notice Set the acquirer that buys the alignment token on convert (owner = deploying factory,
    ///         reached through `setVaultAcquirer`).
    /// @dev Only the acquire (ETH->alignment token) leg calls it; the vault-fee token->ETH swap does
    ///      not. `minOut` is always the vault's own oracle floor, and the vault checks its token delta
    ///      and ETH spend itself, so a mis-set acquirer can fail a convert but never widen slippage.
    /// @param newAcquirer The acquirer contract; never zero
    function setAcquirer(address newAcquirer) external onlyOwner {
        if (newAcquirer == address(0)) revert InvalidAddress();
        acquirer = IRouteAcquirer(newAcquirer);
        emit AcquirerUpdated(newAcquirer);
    }

    /// @notice Wire the independent price validator used to floor swaps and read the reference TWAP.
    /// @dev Owner is the deploying factory; rotation routes through the factory passthrough, so a
    ///      broken validator can be replaced. Mirrors ZAMMAlignmentVault.setPriceValidator.
    function setPriceValidator(address validator) external onlyOwner {
        priceValidator = IVaultPriceValidator(validator);
        emit PriceValidatorUpdated(validator);
    }

    /// @notice Set maximum allowed price deviation for manipulation protection
    /// @param newBps Deviation in basis points (max 2000 = 20%)
    function setMaxPriceDeviationBps(uint256 newBps) external onlyOwner {
        if (newBps > 2000) revert DeviationTooHigh();
        maxPriceDeviationBps = newBps;
        emit MaxPriceDeviationUpdated(newBps);
    }

    /// @notice Set the threshold at which accumulated dust shares are distributed
    /// @dev Owner is the deploying factory, so this is reached through
    ///      UniAlignmentVaultFactory.setVaultDustDistributionThreshold. The default (1e18) assumes an
    ///      18-decimal alignment token; vaults aligned to a token with other decimals retune it here.
    /// @param newThreshold Minimum accumulated dust before redistribution (must be > 0)
    function setDustDistributionThreshold(uint256 newThreshold) external onlyOwner {
        if (newThreshold == 0) revert AmountMustBePositive();
        dustDistributionThreshold = newThreshold;
        emit DustDistributionThresholdUpdated(newThreshold);
    }

    // ========== Protocol / Target Yield ==========

    /// @notice Withdraw accumulated protocol yield cut to the treasury
    /// @dev Callable by anyone. Sends accumulatedProtocolFees to protocolTreasury.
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

    /// @notice Push the accrued 19% target-alignment cut to the registry-pinned per-target sink.
    /// @dev Permissionless. The destination is always
    ///      `alignmentRegistry.getCommunityPayout(alignmentTargetId)`, never caller-supplied (no
    ///      redirect surface). Reverts `TargetSinkNotSet` when the sink is unset; the 19% keeps
    ///      accruing so an unwired sink never blocks the benefactors' 80% claim path.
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
