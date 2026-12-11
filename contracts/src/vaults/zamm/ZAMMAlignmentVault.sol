// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "solady/auth/Ownable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IVaultPriceValidator } from "../../interfaces/IVaultPriceValidator.sol";
import { IAlignmentRegistry } from "../../master/interfaces/IAlignmentRegistry.sol";
import { IReferenceCheckpoint } from "../../interfaces/IReferenceCheckpoint.sol";
import { IRouteAcquirer } from "../../shared/RouteAcquirer.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { ReferenceQuote } from "../../shared/libraries/ReferenceQuote.sol";

/// @notice Minimal ZAMM interface (mirrors ZAMM.sol ABI without requiring its compiler version)
interface IZAMM {
    struct PoolKey {
        uint256 id0;
        uint256 id1;
        address token0;
        address token1;
        uint256 feeOrHook;
    }

    struct Pool {
        uint112 reserve0;
        uint112 reserve1;
        uint32 blockTimestampLast;
        uint256 price0CumulativeLast;
        uint256 price1CumulativeLast;
        uint256 kLast;
        uint256 supply;
    }

    function pools(uint256 poolId) external view returns (Pool memory);
    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function addLiquidity(
        PoolKey calldata poolKey,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amount0, uint256 amount1, uint256 liquidity);
    function removeLiquidity(
        PoolKey calldata poolKey,
        uint256 liquidity,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external returns (uint256 amount0, uint256 amount1);
    function swapExactIn(
        PoolKey calldata poolKey,
        uint256 amountIn,
        uint256 amountOutMin,
        bool zeroForOne,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amountOut);
}

/// @title ZAMMAlignmentVault
/// @notice ZAMM-backed alignment vault. ETH in, ETH out. No peripherals.
contract ZAMMAlignmentVault is IAlignmentVault, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using FixedPointMathLib for uint256;

    // ── Solady ReentrancyGuard slot ─────────────────────────────────────
    // Mirrors Solady's `_REENTRANCY_GUARD_SLOT` (private constant).
    // Derived as: uint72(bytes9(keccak256("_REENTRANCY_GUARD_SLOT")))
    uint256 private constant _RG_SLOT = 0x929eee149b4bd21268;
    // Compile-time assert: if the derivation changes, the denominator is 0 → compilation fails.
    uint256 private constant _RG_SLOT_ASSERT =
        1 / (_RG_SLOT == uint256(uint72(bytes9(keccak256("_REENTRANCY_GUARD_SLOT")))) ? 1 : 0);

    // ── Errors ────────────────────────────────────────────────────────────
    error VaultAlreadyInitialized();
    error ETHOnly();
    /// @dev receiveContribution: the declared `amount` does not match the ETH actually sent.
    error AmountMismatch();
    error NoPendingETH();
    error NotDelegate();
    error ZeroContributions();
    error InsufficientOutput();
    error AcquirerEthMismatch();
    error TransferFailed();
    error ExceedsMaxBps();
    /// @dev Init: a required address argument (the WETH fallback rail) was the zero address.
    error InvalidAddress();
    error TreasuryNotSet();
    error ContributionBelowMinimum();
    error TooManyPendingBenefactors();
    error HarvestSameBlock();
    error PoolKeyLocked();
    error NoReferencePool();
    /// @dev withdrawTargetFees: the registry has no per-target alignment sink pinned
    ///      (`getCommunityPayout == address(0)`). Accrual continues; only the push is gated.
    error TargetSinkNotSet();

    // ── Anti-DoS constants ────────────────────────────────────────────────
    uint256 public constant MIN_CONTRIBUTION = 0.001 ether;
    uint256 public constant MAX_PENDING_BENEFACTORS = 500;

    // ── Events ────────────────────────────────────────────────────────────
    event LiquidityAdded(uint256 ethSwapped, uint256 tokenReceived, uint256 lpMinted);
    /// @notice ETH the vault sent to ZAMM's addLiquidity that the pool ratio did not consume, and
    ///         which has been re-credited to `pendingETH` for the next conversion.
    event LiquidityResidualRecredited(uint256 ethResidual);
    event Harvested(uint256 totalFees, uint256 benefactorFees, uint256 protocolFees, uint256 targetFees);
    event DelegateSet(address indexed benefactor, address indexed delegate);
    event PriceValidatorUpdated(address indexed validator);
    event AcquirerUpdated(address indexed acquirer);
    event MaxPriceDeviationUpdated(uint256 newBps);
    event ProtocolTreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event ProtocolFeesWithdrawn(uint256 amount);
    event TargetFeesWithdrawn(uint256 amount);
    event PoolKeyUpdated(uint256 indexed poolId);

    // ── Core config (locked post-init) ───────────────────────────────────
    address public zamm;
    address public zRouter;
    address public alignmentToken;
    IZAMM.PoolKey internal _poolKey;
    uint256 public poolId;

    // ETH -> alignment-token acquisition leg (owner-set, never zero once deployed by the factory).
    // The factory wires it after deploy; the fixed _poolKey.feeOrHook ZAMM pool is the fallback.
    IRouteAcquirer public acquirer;

    // ── Protocol economics — the 80/19/1 alignment split ──
    address public protocolTreasury;
    /// @notice Protocol treasury cut of LP yield: 1%. Compile-time constant — there is deliberately
    ///         NO owner setter (the ratio is locked; only `setProtocolTreasury` moves the destination).
    uint256 public constant PROTOCOL_CUT_BPS = 100;
    /// @notice Per-target alignment sink cut of LP yield: 19%. Compile-time constant.
    uint256 public constant TARGET_CUT_BPS = 1900;
    // Benefactors take the remainder (8000 bps = 80%), computed as fees - protocol - target so the
    // three legs can never exceed the harvested fees (rounding dust favors benefactors).

    // ── Price-manipulation guard ─────────────────────────────────────
    /// @notice Independent price source (Uniswap TWAP) used to floor swap slippage on the
    ///         permissionless convert/harvest paths. address(0) = no floor (caller minOut only).
    IVaultPriceValidator public priceValidator;
    uint256 public maxPriceDeviationBps; // default 500 (5%)

    // ── Alignment target binding (set once at init) ──────────
    /// @notice Registry holding the owner-pinned canonical {ReferencePool} the anti-sandwich floor reads.
    IAlignmentRegistry public alignmentRegistry;
    /// @notice ID of the alignment target this vault serves; keys the reference-pool lookup.
    uint256 public alignmentTargetId;

    // ── Principal tracking ────────────────────────────────────────────────
    uint256 public principalETH; // nominal cumulative ETH deposited (reporting)
    uint256 public principalToken; // nominal cumulative token deposited (reporting)
    /// @notice Geometric-mean (constant-product) invariant baseline of the vault's LP principal:
    ///         Σ sqrt(ethUsed_i * tokenUsed_i) over every deposit. Fee detection compares the pool's
    ///         current per-share invariant against this fixed baseline so that price movement (which
    ///         leaves sqrt(k)/share unchanged) is NOT mistaken for fee growth. Never reduced on harvest —
    ///         a full-fee harvest pulls currentInvariant back down to exactly this value.
    uint256 public principalInvariant;

    // ── Pending (between conversions) ─────────────────────────────────────
    uint256 public pendingETH;
    mapping(address => uint256) public pendingContribution;
    address[] internal _pendingBenefactors;

    // ── MasterChef accumulator ────────────────────────────────────────────
    uint256 public totalContributions;
    uint256 public accRewardPerContribution; // 1e18 scaled
    mapping(address => uint256) public benefactorContribution;
    mapping(address => uint256) public rewardDebt;

    // ── Delegation ────────────────────────────────────────────────────────
    mapping(address => address) public _benefactorDelegate;

    // ── Protocol fee bucket ───────────────────────────────────────────────
    uint256 public accumulatedProtocolFees;

    // ── Target-alignment fee bucket (the accrued 19% awaiting push to the registry-pinned sink) ──
    uint256 public accumulatedTargetFees;

    // ── Flash-loan / same-block harvest guard ────────────────────────────
    uint256 private _lastHarvestBlock;

    // ── Clone guard ───────────────────────────────────────────────────────
    bool private _initialized;

    // ── WETH fallback rail ────────────────────────────────────────────────
    /// @notice Canonical WETH used as the ETH-transfer fallback when a benefactor/delegate is a smart
    ///         wallet that rejects plain ETH. Set once at init, zero-checked.
    address public weth;

    // ── Unclaimed benefactor entitlement ─────────────────────────────────
    /// @notice The benefactor share of harvested fees that has been crystallized into
    ///         `accRewardPerContribution` but unclaimed. Rises by `benefactorFees` on every
    ///         harvest that credits the accumulator, falls by each claim's payout, so it is the ETH
    ///         this vault still owes benefactors — which is what `accumulatedFees()` reports.
    /// @dev    A balance-derived figure cannot answer the question: the vault's raw balance also
    ///         holds the protocol and target cuts awaiting their push, and ETH carried forward for
    ///         the next conversion.
    ///         It is an aggregate booking, not a per-benefactor one, so it does not agree with the
    ///         sum of the per-benefactor claims to the wei, and cannot be made to: a claim is
    ///         `floor(contribution * acc / 1e18)` net of `rewardDebt`, which itself telescopes a
    ///         chain of independently floored per-settle credits, and only iterating benefactors —
    ///         the very thing the accumulator pattern exists to avoid — could reproduce that sum at
    ///         harvest time. The residue runs both ways: `accRewardPerContribution` truncates when
    ///         it divides by `totalContributions`, leaving unclaimable dust on the counter, while a
    ///         benefactor settled across several conversions is paid up to a wei per settle more
    ///         than was booked against them. So the claim path saturates the counter at zero rather
    ///         than subtracting, and the figure is accurate to within that dust, never to the wei.
    uint256 public _totalAccumulatedFees;

    // ── Init ──────────────────────────────────────────────────────────────

    function initialize(
        address _zamm,
        address _zRouter,
        address _weth,
        address _alignmentToken,
        IZAMM.PoolKey calldata key,
        address _protocolTreasury,
        address _priceValidator,
        IAlignmentRegistry _alignmentRegistry,
        uint256 _alignmentTargetId
    ) external {
        if (_initialized) revert VaultAlreadyInitialized();
        if (_protocolTreasury == address(0)) revert TreasuryNotSet();
        // WETH is the fallback rail for benefactor yield when a smart-wallet recipient rejects plain ETH.
        // A zero WETH would silently disable the fallback, so reject it at init.
        if (_weth == address(0)) revert InvalidAddress();
        _initialized = true;

        zamm = _zamm;
        zRouter = _zRouter;
        weth = _weth;
        alignmentToken = _alignmentToken;
        _poolKey = key;
        poolId = uint256(keccak256(abi.encode(key)));

        protocolTreasury = _protocolTreasury;
        maxPriceDeviationBps = 500;
        // address(0) leaves the oracle floor inert; a live deployment passes the shared
        // UniswapVaultPriceValidator so swaps are TWAP-floored.
        priceValidator = IVaultPriceValidator(_priceValidator);

        // Alignment target binding: the anti-sandwich floor resolves the owner-pinned
        // canonical ReferencePool from this registry keyed by (alignmentTargetId, alignmentToken).
        alignmentRegistry = _alignmentRegistry;
        alignmentTargetId = _alignmentTargetId;

        _initializeOwner(msg.sender);
    }

    // ── Receive ───────────────────────────────────────────────────────────

    /// @dev Silently accept ETH when inside a nonReentrant call (e.g. ZAMM removeLiquidity
    ///      returning ETH, zRouter returning swap proceeds). Only track contributions when
    ///      ETH arrives outside of an active vault operation.
    receive() external payable {
        if (!_isLocked()) _trackPending(msg.sender, msg.value);
    }

    function _isLocked() internal view returns (bool locked) {
        assembly { locked := eq(sload(_RG_SLOT), address()) }
    }

    function receiveContribution(Currency currency, uint256 amount, address benefactor)
        external
        payable
        override
        nonReentrant
    {
        if (Currency.unwrap(currency) != address(0)) revert ETHOnly();
        // The declared amount must equal the ETH sent, so no caller can under/over-declare its
        // contribution against the value transferred.
        if (msg.value != amount) revert AmountMismatch();
        _trackPending(benefactor, msg.value);
    }

    function _trackPending(address benefactor, uint256 amount) internal {
        if (benefactor == address(0) || amount == 0) return;
        if (amount < MIN_CONTRIBUTION) revert ContributionBelowMinimum();
        if (pendingContribution[benefactor] == 0) {
            if (_pendingBenefactors.length >= MAX_PENDING_BENEFACTORS) revert TooManyPendingBenefactors();
            _pendingBenefactors.push(benefactor);
        }
        pendingContribution[benefactor] += amount;
        pendingETH += amount;
        emit ContributionReceived(benefactor, amount);
    }

    // ── View: pool key ────────────────────────────────────────────────────
    function getPoolKey() external view returns (IZAMM.PoolKey memory) {
        return _poolKey;
    }

    /// @notice Whether this vault is operationally wired for liquidity provision.
    /// @dev True once the ZAMM pool key (token1 side set) AND a price validator are configured, so
    ///      the wizard can safely offer the ZAMM venue. A vault deployed with a zero pool key
    ///      reports false.
    function isLiquidityReady() external view returns (bool) {
        return _poolKey.token1 != address(0) && address(priceValidator) != address(0);
    }

    /// @notice Set the ZAMM pool key for liquidity operations (owner = deploying factory).
    /// @dev The vault can be deployed against a zero pool key and wired once the ETH/token ZAMM
    ///      pool is chosen. Allowed only while no liquidity is deployed (principalInvariant == 0), so
    ///      an active position's key can never be swapped out from under it. `poolId` is re-derived
    ///      to stay consistent with the key.
    /// @param key ZAMM pool key for the ETH/alignmentToken pool
    function setPoolKey(IZAMM.PoolKey calldata key) external onlyOwner {
        if (principalInvariant != 0) revert PoolKeyLocked();
        _poolKey = key;
        poolId = uint256(keccak256(abi.encode(key)));
        emit PoolKeyUpdated(poolId);
    }

    // ── convertAndAddLiquidity ────────────────────────────────────────────

    struct SwapLPResult {
        uint256 tokenBought;
        uint256 ethUsed;
        uint256 tokenUsed;
        uint256 lp;
    }

    /// @notice Buy alignment token and add ETH+token to ZAMM. Permissionless — the caller is paid
    ///         nothing for the call.
    /// @dev Against a V4 reference too short of history to price from, it records the pool, emits
    ///      {ReferenceQuote.ReferenceWarming} and returns 0 having converted nothing; retry it later.
    function convertAndAddLiquidity(uint256 minTokenOut, uint256 minEth, uint256 minToken)
        external
        nonReentrant
        returns (uint256 lpMinted)
    {
        uint256 totalEth = pendingETH;
        if (totalEth == 0) revert NoPendingETH();
        // Before anything reads the price, so a cold V4 reference returns here and keeps its new record.
        if (!_referenceReady()) return 0;

        // Crystallize any accrued LP fees into the accumulator at the CURRENT totalContributions BEFORE
        // this convert enlarges it below, so a benefactor arriving in this batch cannot claim a share of
        // fees earned before they joined (mirrors AlignmentEndowmentVault's crystallize-first ordering).
        // Does nothing until incumbents exist; `_harvestAccruedFees` self-returns when no fees have accrued.
        if (totalContributions > 0) {
            _harvestAccruedFees(0, true); // the reference was found ready above
        }

        address[] memory benefactors = _pendingBenefactors;
        pendingETH = 0;
        delete _pendingBenefactors;

        uint256 deployETH = totalEth;

        IZAMM.Pool memory pool = IZAMM(zamm).pools(poolId);
        uint256 ethToSwap;
        if (pool.reserve0 == 0) {
            ethToSwap = deployETH / 2; // round down: extra wei goes to LP side
        } else {
            uint256 r0 = pool.reserve0;
            ethToSwap = FixedPointMathLib.sqrt(r0 * r0 + deployETH * r0) - r0;
        }
        uint256 ethForLP = deployETH - ethToSwap;

        // Floor the caller's slippage bound to an oracle-derived minimum so a permissionless caller
        // cannot pass loose minTokenOut and sandwich the vault's own ETH->token swap.
        uint256 effMinTokenOut = _floorTokenOut(ethToSwap, minTokenOut);
        SwapLPResult memory r = _swapAndAddLiquidity(ethToSwap, ethForLP, effMinTokenOut, minEth, minToken);

        // ZAMM adds liquidity at the POOL's ratio, so it consumes at most `ethForLP` and refunds the
        // rest to this vault. That refund lands in `receive()` while the reentrancy guard is engaged,
        // so it is deliberately untracked there: without the accrual below it would sit in the vault's
        // raw balance with no accounting handle on it — no code path pays it out (only the explicit
        // `accumulatedProtocolFees` / `accumulatedTargetFees` counters are withdrawable), and
        // `accumulatedFees()` (balance - pendingETH) would misreport it as harvestable yield. Re-credit
        // it to `pendingETH` so the next conversion deploys it.
        uint256 ethResidual = ethForLP - r.ethUsed;
        uint256 ethDeployed = deployETH - ethResidual;

        lpMinted = r.lp;
        principalETH += r.ethUsed;
        principalToken += r.tokenUsed;
        // Liquidity is added at the pool ratio, so this deposit's LP claim has invariant value
        // sqrt(ethUsed * tokenUsed). Accumulating it gives a price-history-independent baseline.
        principalInvariant += FixedPointMathLib.sqrt(r.ethUsed * r.tokenUsed);

        // Carry-forward bookkeeping for the residual: `carriedTotal` is the sum of the per-benefactor
        // carries and `dustTaker` the last benefactor eligible for one. Both are only used when a
        // residual exists; the round-down remainder is settled on `dustTaker` after the loop so
        // sum(pendingContribution) stays exactly equal to `pendingETH`.
        uint256 carriedTotal;
        address dustTaker;

        for (uint256 i = 0; i < benefactors.length; i++) {
            address b = benefactors[i];
            uint256 contrib = pendingContribution[b];
            delete pendingContribution[b];
            if (contrib == 0) continue;

            // Credit only the ETH that actually became liquidity; the residual is carried forward as
            // this same benefactor's pending contribution, so it is never counted twice (once as
            // shares here and again as shares in the batch that finally deploys it).
            uint256 settled = contrib * ethDeployed / totalEth; // round down: dust stays unallocated
            rewardDebt[b] += settled * accRewardPerContribution / 1e18; // round down: benefactor cannot over-claim
            benefactorContribution[b] += settled;
            totalContributions += settled;

            if (ethResidual != 0) {
                uint256 carried = contrib * ethResidual / totalEth; // round down; remainder settled below
                if (carried != 0) {
                    pendingContribution[b] = carried;
                    _pendingBenefactors.push(b);
                    carriedTotal += carried;
                }
                dustTaker = b;
            }
        }

        if (ethResidual != 0) {
            // Hand the round-down remainder to the last eligible benefactor so the carried
            // contributions sum to the residual exactly — no wei of `pendingETH` is left unowned.
            uint256 dust = ethResidual - carriedTotal;
            if (dust != 0 && dustTaker != address(0)) {
                if (pendingContribution[dustTaker] == 0) _pendingBenefactors.push(dustTaker);
                pendingContribution[dustTaker] += dust;
            }
            pendingETH += ethResidual; // exactly 0 here: `receive()` does not track under the guard
            emit LiquidityResidualRecredited(ethResidual);
        }

        emit LiquidityAdded(ethToSwap, r.tokenBought, lpMinted);
    }

    function _swapAndAddLiquidity(
        uint256 ethToSwap,
        uint256 ethForLP,
        uint256 minTokenOut,
        uint256 minEth,
        uint256 minToken
    ) private returns (SwapLPResult memory r) {
        // The acquirer picks the route, falling back to the fixed _poolKey.feeOrHook swapVZ pool. It is
        // not trusted: the vault measures its own token delta against the oracle floor and its own ETH
        // balance against the exact spend, so a bad acquirer can fail a convert but never take or
        // strand the vault's ETH. A refund would otherwise vanish from the books, since `receive()`
        // does not track ETH that arrives under the reentrancy guard.
        uint256 tokenBefore = IERC20(alignmentToken).balanceOf(address(this));
        uint256 ethBefore = address(this).balance;
        acquirer.acquireVZ{ value: ethToSwap }(alignmentToken, minTokenOut, _poolKey.feeOrHook);
        r.tokenBought = IERC20(alignmentToken).balanceOf(address(this)) - tokenBefore;
        if (r.tokenBought < minTokenOut) revert InsufficientOutput();
        if (address(this).balance != ethBefore - ethToSwap) revert AcquirerEthMismatch();

        IERC20(alignmentToken).forceApprove(zamm, r.tokenBought);
        (r.ethUsed, r.tokenUsed, r.lp) = IZAMM(zamm).addLiquidity{ value: ethForLP }(
            _poolKey, ethForLP, r.tokenBought, minEth, minToken, address(this), block.timestamp + 15 minutes
        );
    }

    // ── harvest ───────────────────────────────────────────────────────────

    /// @notice Harvest fee growth from ZAMM pool. Permissionless — the caller is paid nothing for
    ///         the call.
    /// @param minEthOut Minimum ETH to receive from token→ETH fee swap
    function harvest(uint256 minEthOut) external nonReentrant returns (uint256 feesCollected) {
        if (block.number == _lastHarvestBlock) revert HarvestSameBlock();
        _lastHarvestBlock = block.number;
        if (totalContributions == 0) revert ZeroContributions();
        // A harvest marks a V4 reference the way a sweep does. One too short of history to price the token
        // side leaves that side here for a later harvest instead of reverting this one.
        return _harvestAccruedFees(minEthOut, _referenceReady());
    }

    /// @dev Whether the reference can price a sale now; a V4 one is recorded first ({ReferenceQuote.v4Ready}).
    function _referenceReady() internal returns (bool) {
        return ReferenceQuote.v4Ready(
            alignmentRegistry,
            alignmentTargetId,
            alignmentToken,
            alignmentRegistry.getReferencePool(alignmentTargetId, alignmentToken)
        );
    }

    /// @dev Crystallize accrued LP fees into `accRewardPerContribution` at the CURRENT
    ///      `totalContributions`. `convertAndAddLiquidity` calls it as its first effect, before it
    ///      grows `totalContributions` (`AlignmentEndowmentVault` orders a deposit the same way), so an arriving benefactor
    ///      cannot dilute incumbents' already-earned fees. The external `harvest` carries the
    ///      same-block and zero-contribution guards; this body carries none, so the call from convert
    ///      is never suppressed. The token→ETH leg is floored to the canonical reference inside
    ///      `_removeFeeLP`, so a zero `minEthOut` from convert cannot widen slippage. `sellToken` false
    ///      books the ETH side only and leaves the token side here until a harvest that can price it.
    function _harvestAccruedFees(uint256 minEthOut, bool sellToken) internal returns (uint256 feesCollected) {
        uint256 lpHeld = IZAMM(zamm).balanceOf(address(this), poolId);
        if (lpHeld == 0) return 0;

        IZAMM.Pool memory pool = IZAMM(zamm).pools(poolId);
        uint256 totalSupply = pool.supply;
        if (totalSupply == 0) return 0;

        // Measure fee growth by the constant-product invariant, NOT the ETH-side reserve share.
        // In a constant-product pool reserve0 (the ETH side) rises and falls with price, so a
        // reserve-share comparison mislabels impermanent loss / price appreciation as "fees" and
        // would burn principal LP to pay it out. Real LP fees are the only thing that grows
        // sqrt(k)/share, so the vault's per-share invariant value minus its deposit baseline is
        // exactly the accrued fee (price movement cancels out).
        uint256 rootK = FixedPointMathLib.sqrt(uint256(pool.reserve0) * uint256(pool.reserve1));
        uint256 currentInvariant = rootK * lpHeld / totalSupply; // round down: conservative valuation
        uint256 invFees = currentInvariant > principalInvariant ? currentInvariant - principalInvariant : 0;
        // round down: slightly fewer LP tokens burned
        uint256 feeLP = invFees == 0 ? 0 : lpHeld * invFees / currentInvariant;

        // Not an early return on `feeLP == 0`: `_removeFeeLP` also sells the token-side residual the
        // LP add leaves behind, and that residue has no other reader. With no fee LP to burn the call
        // sells whatever token is sitting here, and returns zero when there is none.
        feesCollected = _removeFeeLP(feeLP, minEthOut, sellToken);
        if (feesCollected == 0) return 0;

        uint256 afterReward = feesCollected;

        // 80/19/1 split: protocol + target by bps, benefactors take the remainder so the three legs
        // never exceed the harvested fees (rounding dust favors benefactors).
        uint256 protocolCut = afterReward * PROTOCOL_CUT_BPS / 10000; // 1% — round down
        uint256 targetCut = afterReward * TARGET_CUT_BPS / 10000; // 19% — round down
        uint256 benefactorFees = afterReward - protocolCut - targetCut; // 80% remainder-safe

        accumulatedProtocolFees += protocolCut;
        accumulatedTargetFees += targetCut;

        if (benefactorFees > 0 && totalContributions > 0) {
            accRewardPerContribution += benefactorFees * 1e18 / totalContributions; // round down: dust stays in vault
            // Booked beside the accumulator, and only inside this guard: fees that were not
            // crystallized into a per-contribution reward are not claimable by anyone, so counting
            // them would over-report what the vault owes.
            _totalAccumulatedFees += benefactorFees;
        }

        // Principal is not touched here. feeLP is exactly the LP whose invariant value exceeds the
        // baseline, so removing it pulls currentInvariant back down to principalInvariant; reducing
        // the baseline would make the next harvest see phantom fees and bleed principal.
        // principalETH/principalToken stay as the nominal cumulative-deposit record for reporting.

        emit Harvested(feesCollected, benefactorFees, protocolCut, targetCut);
        emit FeesAccumulated(benefactorFees);
    }

    function _removeFeeLP(uint256 feeLP, uint256 minEthOut, bool sellToken) private returns (uint256 feesCollected) {
        uint256 ethRemoved;
        if (feeLP != 0) {
            (ethRemoved,) =
                IZAMM(zamm).removeLiquidity(_poolKey, feeLP, 0, 0, address(this), block.timestamp + 15 minutes);
        }
        // Sell the vault's WHOLE alignment-token balance, not just what this removal returned.
        // `_swapAndAddLiquidity` buys `tokenBought` and ZAMM's `addLiquidity` takes only `tokenUsed`
        // at the pool's ratio; the difference stays here. The ETH side of that same rounding is
        // re-credited through `ethResidual`. The vault holds no alignment token in flight at either
        // call site — this runs before `_swapAndAddLiquidity` inside `convertAndAddLiquidity` and
        // outside it on `harvest` — so the balance here is exactly fee token plus residue, and both
        // belong to the same 80/19/1 split.
        uint256 tokRemoved = sellToken ? IERC20(alignmentToken).balanceOf(address(this)) : 0;
        uint256 swappedEth;
        if (tokRemoved > 0) {
            // Floor the caller's slippage bound to an oracle-derived minimum.
            uint256 effMinEthOut = _floorEthOut(tokRemoved, minEthOut);
            // Sold on ZAMM directly, into the pool this vault holds LP in, not through zRouter: zRouter's
            // `swapVZ` has ZAMM pull the token from the ROUTER, which needs a standing router->ZAMM
            // approval only zRouter's owner can grant (`ensureAllowance`). The canonical router holds
            // none for CULT or MS2, so routing this leg through it reverted every harvest, and every
            // convert after the pool's first trade. The vault already approves ZAMM for `addLiquidity`;
            // the allowance here is exact and consumed in this call.
            IERC20(alignmentToken).forceApprove(zamm, tokRemoved);
            swappedEth = IZAMM(zamm)
                .swapExactIn(
                    _poolKey,
                    tokRemoved,
                    effMinEthOut,
                    _poolKey.token0 == alignmentToken,
                    address(this),
                    block.timestamp + 15 minutes
                );
        }
        feesCollected = ethRemoved + swappedEth;
    }

    // ── claimFees + delegation ────────────────────────────────────────────

    function claimFees() external override nonReentrant returns (uint256 ethClaimed) {
        ethClaimed = _claim(msg.sender);
    }

    function claimFeesAsDelegate(address[] calldata benefactors)
        external
        override
        nonReentrant
        returns (uint256 totalClaimed)
    {
        for (uint256 i = 0; i < benefactors.length; i++) {
            address b = benefactors[i];
            address delegate = _benefactorDelegate[b] == address(0) ? b : _benefactorDelegate[b];
            if (delegate != msg.sender) revert NotDelegate();
            totalClaimed += _claimTo(b, msg.sender);
        }
    }

    function delegateBenefactor(address delegate) external override {
        _benefactorDelegate[msg.sender] = delegate;
        emit DelegateSet(msg.sender, delegate);
    }

    function calculateClaimableAmount(address benefactor) external view override returns (uint256) {
        uint256 contrib = benefactorContribution[benefactor];
        if (contrib == 0) return 0;
        return contrib * accRewardPerContribution / 1e18 - rewardDebt[benefactor]; // round down: favors vault
    }

    function _claim(address benefactor) internal returns (uint256 ethClaimed) {
        address recipient = _benefactorDelegate[benefactor] == address(0) ? benefactor : _benefactorDelegate[benefactor];
        return _claimTo(benefactor, recipient);
    }

    function _claimTo(address benefactor, address recipient) internal returns (uint256 ethClaimed) {
        uint256 contrib = benefactorContribution[benefactor];
        if (contrib == 0) return 0;
        uint256 pending = contrib * accRewardPerContribution / 1e18 - rewardDebt[benefactor]; // round down: favors vault
        if (pending == 0) return 0;
        rewardDebt[benefactor] = contrib * accRewardPerContribution / 1e18; // round down: benefactor cannot over-claim
        // What is owed falls by what is paid — saturating, never a bare subtraction. `pending` is one
        // floor over the aggregate contribution net of a `rewardDebt` that accrued as a chain of
        // separately floored per-settle credits, so a benefactor settled across several conversions
        // — routine, since every ratio-capped residual re-credit requeues them — can be paid a wei
        // per settle more than the harvest booked. A claim must not revert on that dust: the counter
        // is a report, and reporting a wei short beats bricking every claim the vault owes.
        uint256 booked = _totalAccumulatedFees;
        _totalAccumulatedFees = pending < booked ? booked - pending : 0;
        // WETH-fallback transfer: a smart-wallet recipient rejecting plain ETH still receives its yield
        // as WETH instead of bricking the claim. Covers both claimFees and delegate.
        SmartTransferLib.smartTransferETH(recipient, pending, weth);
        ethClaimed = pending;
        emit FeesClaimed(benefactor, pending);
    }

    // ── Governance (owner only) ───────────────────────────────────────────

    function setProtocolTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert TreasuryNotSet();
        address old = protocolTreasury;
        protocolTreasury = treasury_;
        emit ProtocolTreasuryUpdated(old, treasury_);
    }

    /// @notice Wire the independent price validator used to floor convert/harvest swap slippage.
    ///         Pass address(0) to disable the floor (caller-supplied minimums only).
    function setPriceValidator(address validator) external onlyOwner {
        priceValidator = IVaultPriceValidator(validator);
        emit PriceValidatorUpdated(validator);
    }

    /// @notice Set the acquirer that buys the alignment token on convert (owner = deploying factory,
    ///         reached through `setVaultAcquirer`).
    /// @dev Only the acquire (ETH->alignment token) leg calls it; the harvest token->ETH swap always
    ///      uses the fixed pool. minTokenOut is always the vault's own oracle floor, and the vault
    ///      checks its token delta and ETH spend itself, so a mis-set acquirer can fail a convert but
    ///      never widen slippage.
    /// @param newAcquirer The acquirer contract; never zero
    function setAcquirer(address newAcquirer) external onlyOwner {
        if (newAcquirer == address(0)) revert InvalidAddress();
        acquirer = IRouteAcquirer(newAcquirer);
        emit AcquirerUpdated(newAcquirer);
    }

    function setMaxPriceDeviationBps(uint256 bps) external onlyOwner {
        if (bps > 2000) revert ExceedsMaxBps();
        maxPriceDeviationBps = bps;
        emit MaxPriceDeviationUpdated(bps);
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

    /// @dev Floor a caller-supplied token-out minimum (ETH->token swap) to a canonical-reference-derived
    ///      value. Reads the owner-pinned {ReferencePool} for this (target, token) and prices it via the
    ///      validator's pinned-pool TWAP path. NO fail-open: an unset reference reverts {NoReferencePool}
    ///      and an unusable one reverts inside the oracle {ReferenceQuote.ethFor} reads, so a permissionless caller cannot
    ///      disable the floor. 1e18 is the reference token amount; the pinned quote is linear so the
    ///      per-unit price cancels the decimals.
    function _floorTokenOut(uint256 ethIn, uint256 callerMin) internal returns (uint256) {
        IAlignmentRegistry.ReferencePool memory ref = _referencePool();
        uint256 ethPerTokenUnit =
            ReferenceQuote.ethFor(alignmentRegistry, priceValidator, alignmentTargetId, alignmentToken, ref, 1e18);
        uint256 expectedOut = ethIn * 1e18 / ethPerTokenUnit;
        uint256 floor = expectedOut * (10000 - maxPriceDeviationBps) / 10000; // round down: lenient floor
        return callerMin > floor ? callerMin : floor;
    }

    /// @dev Floor a caller-supplied ETH-out minimum (token->ETH swap) to a canonical-reference-derived
    ///      value, using the SAME pinned {ReferencePool} as the buy-side floor. NO fail-open (see
    ///      {_floorTokenOut}).
    function _floorEthOut(uint256 tokenIn, uint256 callerMin) internal returns (uint256) {
        IAlignmentRegistry.ReferencePool memory ref = _referencePool();
        uint256 expectedEth =
            ReferenceQuote.ethFor(alignmentRegistry, priceValidator, alignmentTargetId, alignmentToken, ref, tokenIn);
        uint256 floor = expectedEth * (10000 - maxPriceDeviationBps) / 10000; // round down: lenient floor
        return callerMin > floor ? callerMin : floor;
    }

    function withdrawProtocolFees() external {
        if (protocolTreasury == address(0)) revert TreasuryNotSet();
        uint256 amount = accumulatedProtocolFees;
        accumulatedProtocolFees = 0;
        (bool ok,) = protocolTreasury.call{ value: amount }("");
        if (!ok) revert TransferFailed();
        emit ProtocolFeesWithdrawn(amount);
    }

    /// @notice Push the accrued 19% target-alignment cut to the registry-pinned per-target sink.
    /// @dev Permissionless. Pull-to-fixed-registry-sink: the destination is ALWAYS
    ///      `alignmentRegistry.getCommunityPayout(alignmentTargetId)`, never caller-supplied (no
    ///      redirect surface). Reverts `TargetSinkNotSet` when the sink is unset — the 19% keeps
    ///      accruing so an un-wired sink never blocks the benefactors' 80% claim path.
    function withdrawTargetFees() external {
        address sink = alignmentRegistry.getCommunityPayout(alignmentTargetId);
        if (sink == address(0)) revert TargetSinkNotSet();
        uint256 amount = accumulatedTargetFees;
        accumulatedTargetFees = 0;
        SmartTransferLib.smartTransferETH(sink, amount, weth);
        emit TargetFeesWithdrawn(amount);
    }

    // ── View helpers ──────────────────────────────────────────────────────

    function lpBalance() external view returns (uint256) {
        return IZAMM(zamm).balanceOf(address(this), poolId);
    }

    // ── IAlignmentVault stubs ─────────────────────────────────────────────

    function getBenefactorContribution(address b) external view override returns (uint256) {
        return benefactorContribution[b];
    }

    function getBenefactorShares(address b) external view override returns (uint256) {
        return benefactorContribution[b];
    }

    function getBenefactorDelegate(address b) external view override returns (address) {
        return _benefactorDelegate[b] == address(0) ? b : _benefactorDelegate[b];
    }

    function vaultType() external pure override returns (string memory) {
        return "ZAMMLP";
    }

    function description() external pure override returns (string memory) {
        return "Full-range constant-product liquidity on ZAMM with proportional yield distribution";
    }

    /// @inheritdoc IAlignmentVault
    /// @dev Reports the unclaimed benefactor entitlement from its own counter, not the vault balance,
    ///      which also holds the accrued protocol and target cuts and any bare ETH sent to `receive()`.
    ///      It falls as fees are claimed.
    function accumulatedFees() external view override returns (uint256) {
        return _totalAccumulatedFees;
    }

    function totalShares() external view override returns (uint256) {
        return totalContributions;
    }

    function supportsCapability(bytes32 cap) external pure override returns (bool) {
        return cap == keccak256("YIELD_GENERATION") || cap == keccak256("BENEFACTOR_DELEGATION");
    }

    function currentPolicy() external pure override returns (bytes memory) {
        return "";
    }

    function validateCompliance(address) external pure override returns (bool) {
        return true;
    }
}
