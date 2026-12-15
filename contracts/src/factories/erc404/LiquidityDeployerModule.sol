// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { LiquidityAmounts } from "../../libraries/v4/LiquidityAmounts.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolId } from "v4-core/types/PoolId.sol";
import { CurrencySettler } from "../../libraries/v4/CurrencySettler.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { ILiquidityDeployerModule, IGraduationSkipNFTTarget } from "../../interfaces/ILiquidityDeployerModule.sol";
import { IFactoryInstance } from "../../interfaces/IFactoryInstance.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { Ownable } from "solady/auth/Ownable.sol";
import { IAlignmentHookFactory } from "./hooks/IAlignmentHookFactory.sol";
import { LPFeeLibrary } from "v4-core/libraries/LPFeeLibrary.sol";
import { IProtocolOwnedLiquidity } from "../../interfaces/IProtocolOwnedLiquidity.sol";

/// @title LiquidityDeployerModule
/// @notice Singleton that opens each ERC404 instance's Uniswap V4 pool, paired against native ETH, at
/// graduation.
///
/// @dev Note:
/// - Owns `unlockCallback`, so V4 bytecode is not embedded in the instance. Pool fee and tick
///   spacing are immutables.
/// - Invariant: the graduation position is owned by this module, which has NO entry point that
///   removes, decreases or burns it, pinned by `test/factories/LpLockInvariant.t.sol`.
/// - LP fees are outside that lock: {collectLpFees} pokes the position with a zero liquidity delta;
///   the ETH side goes to the instance's alignment vault, the coin side to its creator.
/// - Invariant: de-curation may destroy value; it MUST NOT transfer value to the protocol. No
///   `isVaultRegistered`-false branch routes to `protocolTreasury`.
/// - The perpetual swap tithe lives on the alignment hook wired to the pool; Uni is the only venue
///   that levies it.
contract LiquidityDeployerModule is IUnlockCallback, ILiquidityDeployerModule, Ownable {
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using CurrencySettler for Currency;
    using FixedPointMathLib for uint256;

    /// @dev `msg.value` differs from `p.ethReserve`.
    error ETHMismatch();
    /// @dev The split leaves no ETH for the pool.
    error NoETHForPool();
    /// @dev `p.tokenReserve` is zero.
    error NoTokensForPool();
    /// @dev `unlockCallback` caller is not the pool manager.
    error NotPoolManager();
    /// @dev Caller is not the registered ERC404 instance named in `p.instance`.
    error UnauthorizedCaller();
    /// @dev The graduation pool was already initialized at a price outside tolerance.
    error PoolPriceMismatch();
    /// @dev {flushPendingVaultCut} called for an instance with no stashed cut.
    error NoPendingVaultCut();
    /// @dev The pool took less than {MIN_LP_CONSUMED_BPS} of one side of the LP leg.
    error InsufficientLiquidityConsumed();
    /// @dev {sweepUnconsumedCoin} called for an instance holding no coin here.
    error NoUnconsumedCoin();
    /// @dev The pool charged more for one side than the LP leg it was offered.
    error LiquidityConsumedExceedsLeg();
    /// @dev {collectLpFees} called for an instance this module never graduated.
    error NoGraduationPosition();

    /// @dev Max deviation (bps) tolerated between an already-initialized pool's price and the
    /// intended graduation price. A larger gap means a front-runner seeded the pool at a skewed price,
    /// so graduation reverts (retryable) rather than add liquidity into it.
    ///
    /// Note: Measured on price, not on `sqrtPriceX96`; see {_requireSqrtPriceWithinTolerance}.
    uint256 public constant MAX_INIT_PRICE_DEVIATION_BPS = 100;

    /// @dev Floor (bps) on how much of each side the pool must take. V4 has no min-amount parameter,
    /// so it is asserted on the settled delta inside `unlockCallback`.
    ///
    /// Note: A pool at the edge of the {MAX_INIT_PRICE_DEVIATION_BPS} band leaves `d/(1+d)` = 99.01 bps
    /// of one side unconsumed, inside this floor. Widening the band without lowering this floor makes
    /// graduation revert rather than strand capital.
    uint256 public constant MIN_LP_CONSUMED_BPS = 9900;

    address public immutable weth;
    IPoolManager public immutable v4PoolManager;
    uint24 public immutable poolFee;
    int24 public immutable tickSpacing;
    IMasterRegistry public immutable masterRegistry;

    string private _metadataURI;

    // ==== Alignment-hook type selection ====
    /// @dev The alignment-hook type factory used for every graduation pool on this venue. `address(0)`
    /// means an untaxed pool with the static `poolFee` and no hook; otherwise each graduation mints its
    /// hook via `deployHook` and the pool uses a dynamic fee so the hook's LP-fee override is honored.
    address public alignmentHookFactory;

    /// @dev Hook fee (bps) forwarded to `deployHook`: the ETH-side tithe fixed into each new hook.
    /// Inert while {alignmentHookFactory} is `address(0)`.
    uint256 public hookFeeBips;

    /// @dev Initial dynamic LP-fee rate forwarded to `deployHook`. Inert while {alignmentHookFactory}
    /// is `address(0)`.
    uint24 public lpFeeRate;

    /// @dev Ceiling on {lpFeeRate}, in v4 fee units (hundredths of a basis point): 10_000 = 1%.
    ///
    /// Note: Equals `UniAlignmentV4Hook.MAX_CONFIGURABLE_LP_FEE`, restated rather than imported so this
    /// module has no compile-time dependency on one concrete hook type. The two are pinned by test.
    uint24 public constant MAX_LP_FEE_RATE = 10_000;

    /// @dev `hookFeeBips` exceeds 10000 (100%).
    error HookFeeTooHigh();
    /// @dev `lpFeeRate` exceeds {MAX_LP_FEE_RATE}.
    error LpFeeRateTooHigh();
    /// @dev `polFeeBps` exceeds 10000 (100% of the protocol fee leg).
    error PolFeeBpsTooHigh();

    /// @dev Emitted when {alignmentHookFactory} changes.
    event AlignmentHookFactoryUpdated(address indexed factory);
    /// @dev Emitted when {hookFeeBips} changes.
    event HookFeeBipsUpdated(uint256 hookFeeBips);
    /// @dev Emitted when {lpFeeRate} changes.
    event LpFeeRateUpdated(uint24 lpFeeRate);
    /// @dev Emitted when {protocolOwnedLiquidity} changes.
    event ProtocolOwnedLiquidityUpdated(address indexed pol);
    /// @dev Emitted when {polFeeBps} changes.
    event PolFeeBpsUpdated(uint16 polFeeBps);
    /// @dev Part of a graduation's protocol fee leg was deposited as protocol-owned liquidity.
    event ProtocolOwnedLiquidityFunded(address indexed instance, uint256 ethAmount);
    /// @dev No usable tick range lay above the live price for a POL position; the leg went to
    /// `protocolTreasury` instead.
    event ProtocolOwnedLiquidityFundingSkipped(address indexed instance, uint256 ethAmount);

    // ==== Protocol-owned liquidity (owner-settable; OFF by default) ====
    /// @dev `ProtocolOwnedLiquidityV1` funded from part of the protocol fee leg at graduation.
    /// `address(0)` sends the whole leg to `protocolTreasury`.
    address public protocolOwnedLiquidity;

    /// @dev Fraction (bps) of the protocol fee leg redirected to {protocolOwnedLiquidity}, when set.
    uint16 public polFeeBps;

    // slither-disable-next-line missing-zero-check
    constructor(address _v4PoolManager, address _weth, uint24 _poolFee, int24 _tickSpacing, address _masterRegistry) {
        v4PoolManager = IPoolManager(_v4PoolManager);
        weth = _weth;
        poolFee = _poolFee;
        tickSpacing = _tickSpacing;
        masterRegistry = IMasterRegistry(_masterRegistry);
        _initializeOwner(msg.sender);
    }

    struct AmountsResult {
        uint256 protocolFee; // 1% of raise + 1% of carve → protocol treasury
        uint256 vaultCut; // 19% of raise + 19% of carve → alignment vault
        uint256 creatorCut; // 80% of carve → creator
        uint256 carvePaid; // effective gross diversion: carve + excess, post-clamp
        uint256 ethForPool; // remainder of the raise → LP
        uint256 tokensForPool;
        uint256 residueTithed; // LP ETH the venue declined, folded onto the rail here
    }

    struct CallbackContext {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0;
        uint256 amount1;
        address instance;
        IPoolManager poolManager;
        bool resetPrice;
        bool resetZeroForOne;
        uint160 resetSqrtPriceLimitX96;
    }

    struct PoolSetupResult {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        bool token0IsThis;
        uint128 liquidity;
        uint256 ethUsed; // ETH the pool actually settled out of r.ethForPool
        uint256 coinUsed; // coin the pool actually settled out of r.tokensForPool
    }

    CallbackContext private _ctx;

    /// @dev A vault cut the vault refused on `receiveContribution`, held here for
    /// {flushPendingVaultCut}. The bound vault is stored so a retry re-sends only to that vault.
    ///
    /// Note: Invariant: the sum of every `pendingVaultCut[*].amount` is <= `address(this).balance`.
    struct PendingCut {
        address vault;
        uint256 amount;
    }

    /// @dev Vault cuts awaiting {flushPendingVaultCut}, keyed by instance.
    mapping(address => PendingCut) public pendingVaultCut;

    /// @dev The alignment hook minted for a graduated instance, or `address(0)` for an untaxed pool.
    ///
    /// Note: A hooked pool's `PoolKey` names the hook, so anything that trades the pool needs this
    /// address. Non-zero also means the key's fee is `DYNAMIC_FEE_FLAG`.
    mapping(address instance => address hook) public graduationHook;

    /// @dev The coin and the vault an instance graduated with. {collectLpFees} rebuilds the pool key from
    /// `token`, {graduationHook} and the immutables, and falls back to `vault` only where the registry
    /// names no active vault.
    struct GraduationLp {
        address token;
        address vault;
    }

    /// @dev The coin and alignment vault of each instance this module graduated.
    mapping(address instance => GraduationLp) public graduationLp;

    /// @dev Emitted at the end of {deployLiquidity} with the amounts the pool took.
    event LiquidityDeployed(address indexed pool, uint256 amountToken, uint256 amountETH);
    /// @dev A graduation minted an alignment hook. Emitted on the hooked path only.
    event GraduationHookBound(address indexed instance, address indexed hook);
    /// @dev The protocol fee leg was paid to `treasury`.
    event GraduationFeePaid(address indexed treasury, uint256 amount);
    /// @dev The graduation vault cut was delivered to `vault`.
    event GraduationVaultContribution(address indexed vault, uint256 amount);
    /// @dev The creator's carve. `requested` is `p.carveEth` alone, never another diverted leg.
    event CreatorCarvePaid(address indexed instance, address indexed creator, uint256 requested, uint256 paid);
    /// @dev LP-share ETH the caller's parity clamp could not place at the pool price, tithed 80/19/1 on
    /// the same rail as the carve.
    event GraduationExcessTithed(address indexed instance, uint256 amount);
    /// @dev A vault refused a cut, which was stashed in {pendingVaultCut}.
    event VaultContributionFailed(address indexed vault, address indexed instance, uint256 amount);
    /// @dev A stashed vault cut was delivered by {flushPendingVaultCut}.
    event VaultContributionRetried(address indexed vault, address indexed instance, uint256 amount);
    /// @dev The vault's target is de-curated, so the graduation vault cut went to the creator.
    event VaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @dev A stashed vault cut went to the creator on retry because its target was de-curated.
    ///
    /// Note: A separate topic from {VaultCutReturnedToCreator}, so a revenue report does not count a
    /// stashed-then-returned cut twice.
    event PendingVaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @dev The LP capital the pool did not take. `ethTithed` rode the 80/19/1 rail as its own leg;
    /// `ethReturned` and `coinReturned` went back to the instance.
    ///
    /// Note: `ethTithed` and `ethReturned` are never both non-zero (with no creator the ETH goes to the
    /// instance). `ethTithed`, {CreatorCarvePaid} and {GraduationExcessTithed} sum to the graduation's
    /// diverted total; `ethReturned` is not revenue.
    event GraduationResidueReturned(
        address indexed instance, uint256 ethTithed, uint256 ethReturned, uint256 coinReturned
    );
    /// @dev Coin swept out of this module to the instance that graduated it.
    event UnconsumedCoinSwept(address indexed instance, uint256 amount);
    /// @dev LP fees collected from an instance's graduation position. Each side is reported again by
    /// the event for where it went.
    event LpFeesCollected(address indexed instance, uint256 ethAmount, uint256 coinAmount);
    /// @dev A position's ETH-side LP fee was contributed to the instance's alignment vault.
    event LpFeeVaultContribution(address indexed vault, address indexed instance, uint256 amount);
    /// @dev The vault's target is de-curated, so a position's ETH-side LP fee went to the creator.
    event LpFeeReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @dev A position's coin-side LP fee was paid to the instance's creator.
    event LpFeeCoinPaidToCreator(address indexed instance, address indexed creator, uint256 amount);
    /// @dev A position's coin-side LP fee went to the instance, which has renounced ownership.
    event LpFeeCoinReturnedToInstance(address indexed instance, uint256 amount);

    /// @dev Opens (or adds to) the instance's V4 pool at `ethForPool / tokensForPool` and pays the
    /// graduation split. The caller sends `p.ethReserve` as `msg.value` and has transferred
    /// `p.tokenReserve` coin here. Reverts {UnauthorizedCaller} unless the caller is the registered
    /// instance `p.instance`.
    ///
    /// Note: `p.carveEth` and `p.excessEth` are both tithed 80/19/1 (the split sees only their sum) and
    /// reported apart, in {CreatorCarvePaid} and {GraduationExcessTithed}.
    // slither-disable-next-line reentrancy-events
    function deployLiquidity(DeployParams calldata p) external payable override {
        if (msg.sender != p.instance || !masterRegistry.isRegisteredInstance(msg.sender)) {
            revert UnauthorizedCaller();
        }
        if (msg.value != p.ethReserve) revert ETHMismatch();

        // Flag the pool manager skipNFT before any coin moves: it holds the coin side for the life of
        // the market and would otherwise be minted an NFT id per `unit`. The call is hard, not
        // fail-soft, since an instance that cannot be told is one whose pool would take those ids.
        IGraduationSkipNFTTarget(p.instance).markGraduationSkipNFT(address(v4PoolManager));

        AmountsResult memory r = _computeAmounts(p);
        PoolSetupResult memory setup = _setupPoolAndUnlock(p, r);
        _returnResidue(p, r, setup);
        _postUnlock(p, r, setup.poolKey);
    }

    /// @dev Routes the LP capital the pool did not take, in the transaction that finds it: ETH rides
    /// the 80/19/1 rail via {_titheResidue} (or goes to the instance when there is no creator), and
    /// coin goes back to the instance. Emits a {GraduationResidueReturned} event.
    ///
    /// Note: The module is shared by every graduation, so anything left here would be unattributable.
    /// Not a removal path: only what never entered the pool moves.
    function _returnResidue(
        ILiquidityDeployerModule.DeployParams calldata p,
        AmountsResult memory r,
        PoolSetupResult memory setup
    ) private {
        uint256 ethResidue = r.ethForPool - setup.ethUsed;
        uint256 coinResidue = r.tokensForPool - setup.coinUsed;

        if (ethResidue != 0) {
            if (p.creator == address(0)) {
                SafeTransferLib.forceSafeTransferETH(p.instance, ethResidue);
            } else {
                _titheResidue(p, r, ethResidue);
            }
        }
        if (coinResidue != 0) {
            SafeTransferLib.safeTransfer(p.token, p.instance, coinResidue);
        }
        if (ethResidue != 0 || coinResidue != 0) {
            bool renounced = p.creator == address(0);
            emit GraduationResidueReturned(
                p.instance, renounced ? 0 : ethResidue, renounced ? ethResidue : 0, coinResidue
            );
        }
        // `r` describes the pool as delivered, not as sized, for `LiquidityDeployed`.
        r.ethForPool = setup.ethUsed;
        r.tokensForPool = setup.coinUsed;
    }

    /// @dev Re-runs the graduation split with `residueEth` added to the diverted legs, so every figure
    /// {_postUnlock} pays is computed against the ETH the pool took.
    function _titheResidue(ILiquidityDeployerModule.DeployParams calldata p, AmountsResult memory r, uint256 residueEth)
        private
        pure
    {
        RevenueSplitLib.GraduationSplit memory g =
            RevenueSplitLib.splitGraduation(p.ethReserve, p.carveEth + p.excessEth + residueEth, 0);
        r.protocolFee = g.protocolCut;
        r.vaultCut = g.vaultCut;
        r.creatorCut = g.creatorCut;
        r.carvePaid = g.carveApplied;
        r.ethForPool = g.ethForPool;
        r.residueTithed = residueEth;
    }

    /// @dev Sets up pool, stores callback context, performs unlock, clears context, returns liquidity.
    // slither-disable-next-line reentrancy-benign,unused-return
    function _setupPoolAndUnlock(ILiquidityDeployerModule.DeployParams calldata p, AmountsResult memory r)
        private
        returns (PoolSetupResult memory setup)
    {
        // Pair against native ETH (currency address(0)), the pools zRouter.swapV4 and UniAlignmentVault
        // trade, not WETH. address(0) sorts below any token, so ETH is always currency0.
        Currency currencyToken = Currency.wrap(p.token);
        Currency currencyETH = Currency.wrap(address(0));
        setup.token0IsThis = currencyToken < currencyETH; // false: address(0) < token

        Currency currency0 = setup.token0IsThis ? currencyToken : currencyETH;
        Currency currency1 = setup.token0IsThis ? currencyETH : currencyToken;

        uint160 sqrtPriceX96 = _computeSqrtPrice(r.ethForPool, r.tokensForPool, setup.token0IsThis);

        setup.tickLower = TickMath.minUsableTick(tickSpacing);
        setup.tickUpper = TickMath.maxUsableTick(tickSpacing);

        // A hooked pool uses a dynamic fee: the hook's `beforeSwap` returns
        // `lpFeeRate | OVERRIDE_FEE_FLAG`, which v4 honors only on a dynamic-fee pool. The hook has only
        // swap-side permission bits, so the `modifyLiquidity` add below is unaffected.
        IHooks hooks = IHooks(address(0));
        uint24 fee = poolFee;
        if (alignmentHookFactory != address(0)) {
            // The hook binds the `PoolKey` it serves: `p.token` and `tickSpacing` are part of its
            // init-code hash.
            address hookAddr = IAlignmentHookFactory(alignmentHookFactory)
                .deployHook(IAlignmentVault(payable(p.vault)), p.instance, hookFeeBips, lpFeeRate, p.token, tickSpacing);
            hooks = IHooks(hookAddr);
            fee = LPFeeLibrary.DYNAMIC_FEE_FLAG;
            graduationHook[p.instance] = hookAddr;
            emit GraduationHookBound(p.instance, hookAddr);
        }
        graduationLp[p.instance] = GraduationLp({ token: p.token, vault: p.vault });

        setup.poolKey =
            PoolKey({ currency0: currency0, currency1: currency1, fee: fee, tickSpacing: tickSpacing, hooks: hooks });

        (bool resetPrice, bool resetZeroForOne) = _initOrValidatePool(setup.poolKey, sqrtPriceX96);

        uint256 amount0 = setup.token0IsThis ? r.tokensForPool : r.ethForPool;
        uint256 amount1 = setup.token0IsThis ? r.ethForPool : r.tokensForPool;

        _ctx = CallbackContext({
            poolKey: setup.poolKey,
            tickLower: setup.tickLower,
            tickUpper: setup.tickUpper,
            amount0: amount0,
            amount1: amount1,
            instance: p.instance,
            poolManager: v4PoolManager,
            resetPrice: resetPrice,
            resetZeroForOne: resetZeroForOne,
            resetSqrtPriceLimitX96: sqrtPriceX96
        });

        bytes memory result = v4PoolManager.unlock(abi.encode(uint8(0)));
        delete _ctx;

        (uint128 liq, uint256 used0, uint256 used1) = abi.decode(result, (uint128, uint256, uint256));
        setup.liquidity = liq;
        (setup.ethUsed, setup.coinUsed) = setup.token0IsThis ? (used1, used0) : (used0, used1);
    }

    /// @dev Pays the protocol, vault and creator legs of `r` and emits {LiquidityDeployed}. A POL
    /// deposit goes into `poolKey`, the pool this graduation just opened.
    // slither-disable-next-line arbitrary-send-eth,reentrancy-events
    function _postUnlock(
        ILiquidityDeployerModule.DeployParams calldata p,
        AmountsResult memory r,
        PoolKey memory poolKey
    ) internal {
        // Protocol leg → treasury, less a `polFeeBps` slice for protocol-owned liquidity when
        // `protocolOwnedLiquidity` is set.
        uint256 polCut = protocolOwnedLiquidity != address(0) ? (r.protocolFee * polFeeBps) / 10_000 : 0;
        uint256 treasuryCut = r.protocolFee - polCut;
        if (treasuryCut > 0 && p.protocolTreasury != address(0)) {
            SafeTransferLib.safeTransferETH(p.protocolTreasury, treasuryCut);
            emit GraduationFeePaid(p.protocolTreasury, treasuryCut);
        }
        if (polCut > 0) {
            _fundProtocolOwnedLiquidity(poolKey, p.instance, polCut, p.protocolTreasury);
        }
        // Vault leg → alignment vault. A reverting vault must not brick graduation, so a failed send
        // is stashed in `pendingVaultCut` for `flushPendingVaultCut`.
        if (r.vaultCut > 0 && p.vault != address(0)) {
            // De-curated target: the cut folds into the creator leg, never to the protocol.
            if (!masterRegistry.isVaultRegistered(p.vault)) {
                r.creatorCut += r.vaultCut;
                emit VaultCutReturnedToCreator(p.vault, p.creator, r.vaultCut);
            } else {
                try IAlignmentVault(payable(p.vault)).receiveContribution{ value: r.vaultCut }(
                    Currency.wrap(address(0)), r.vaultCut, p.instance
                ) {
                    emit GraduationVaultContribution(p.vault, r.vaultCut);
                } catch {
                    PendingCut storage pc = pendingVaultCut[p.instance];
                    pc.vault = p.vault;
                    pc.amount += r.vaultCut;
                    emit VaultContributionFailed(p.vault, p.instance, r.vaultCut);
                }
            }
        }
        // Creator leg, force-transferred so a creator that rejects ETH cannot brick graduation.
        if (r.creatorCut > 0) {
            SafeTransferLib.forceSafeTransferETH(p.creator, r.creatorCut);
        }
        // The diverted legs, reported apart and attributed carve-first, so the emitted figures sum to
        // `r.carvePaid` exactly.
        if (p.carveEth > 0) {
            emit CreatorCarvePaid(
                p.instance, p.creator, p.carveEth, r.carvePaid < p.carveEth ? r.carvePaid : p.carveEth
            );
        }
        // The caller's clamp residue: `r.carvePaid` less the carve and the venue-declined residue.
        // Guarded, not subtracted: with no creator the split zeroes the carve while `p.carveEth` still
        // carries the request (`test_deployLiquidity_carve_zeroCreatorZeroesCarve`).
        uint256 diverted = p.carveEth + r.residueTithed;
        if (r.carvePaid > diverted) {
            emit GraduationExcessTithed(p.instance, r.carvePaid - diverted);
        }

        emit LiquidityDeployed(address(v4PoolManager), r.tokensForPool, r.ethForPool);
    }

    /// @dev Deposits `ethAmount` of the protocol fee leg as a single-sided ETH position in `poolKey`,
    /// ranged strictly above the live price so the coin leg is zero. Emits
    /// {ProtocolOwnedLiquidityFunded}.
    ///
    /// Note: When no usable tick range lies above the live price, or `receivePOL` reverts for any
    /// reason, pays `treasury` instead and emits {ProtocolOwnedLiquidityFundingSkipped}, rather than
    /// brick graduation on a POL-side failure.
    function _fundProtocolOwnedLiquidity(PoolKey memory poolKey, address instance, uint256 ethAmount, address treasury)
        private
    {
        PoolId poolId = poolKey.toId();
        (, int24 currentTick,,) = v4PoolManager.getSlot0(poolId);

        // Next tick-spacing boundary strictly above the live tick. Solidity's `/` truncates toward
        // zero rather than flooring, so a negative tick that isn't already a multiple needs an
        // explicit floor correction before the `+1`.
        int24 compressed = currentTick / tickSpacing;
        if (currentTick < 0 && currentTick % tickSpacing != 0) compressed -= 1;
        int24 polTickLower = (compressed + 1) * tickSpacing;
        int24 polTickUpper = TickMath.maxUsableTick(tickSpacing);

        if (polTickLower >= polTickUpper) {
            _sendPolFallback(instance, ethAmount, treasury);
            return;
        }

        bool ethIsCurrency0 = poolKey.currency0.isAddressZero();
        uint256 amount0 = ethIsCurrency0 ? ethAmount : 0;
        uint256 amount1 = ethIsCurrency0 ? 0 : ethAmount;

        try IProtocolOwnedLiquidity(protocolOwnedLiquidity).receivePOL{ value: ethAmount }(
            instance, poolKey, polTickLower, polTickUpper, amount0, amount1
        ) {
            emit ProtocolOwnedLiquidityFunded(instance, ethAmount);
        } catch {
            _sendPolFallback(instance, ethAmount, treasury);
        }
    }

    /// @dev Pays a POL cut that was not deposited to `treasury` instead, and emits
    /// {ProtocolOwnedLiquidityFundingSkipped}.
    function _sendPolFallback(address instance, uint256 ethAmount, address treasury) private {
        if (treasury != address(0)) {
            SafeTransferLib.safeTransferETH(treasury, ethAmount);
            emit GraduationFeePaid(treasury, ethAmount);
        }
        emit ProtocolOwnedLiquidityFundingSkipped(instance, ethAmount);
    }

    /// @dev V4 unlock callback: adds the graduation liquidity in `_ctx`, or (tag 1) collects a
    /// position's fees. Reverts {NotPoolManager} unless called by the pool manager.
    // slither-disable-next-line timestamp,unused-return
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(v4PoolManager)) revert NotPoolManager();
        if (abi.decode(data, (uint8)) == 1) return _collectCallback(data);

        CallbackContext memory ctx = _ctx;

        if (ctx.resetPrice) _resetEmptyPoolPrice(ctx);

        PoolId poolId = ctx.poolKey.toId();
        (uint160 sqrtPriceX96,,,) = ctx.poolManager.getSlot0(poolId);
        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(ctx.tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(ctx.tickUpper);

        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, ctx.amount0, ctx.amount1
        );

        IPoolManager.ModifyLiquidityParams memory modifyParams = IPoolManager.ModifyLiquidityParams({
            tickLower: ctx.tickLower,
            tickUpper: ctx.tickUpper,
            liquidityDelta: int256(uint256(liq)),
            salt: _positionSalt(ctx.instance)
        });

        (BalanceDelta delta,) = ctx.poolManager.modifyLiquidity(ctx.poolKey, modifyParams, "");

        int256 delta0 = delta.amount0();
        int256 delta1 = delta.amount1();

        // What the pool charges per side: a negative delta is a debt (the consumption). On a pool
        // initialized away from the graduation price one leg binds and the other is over-supplied.
        uint256 used0 = delta0 < 0 ? uint256(-delta0) : 0;
        uint256 used1 = delta1 < 0 ? uint256(-delta1) : 0;

        // Slippage floor, asserted on the delta since v4 has no min-amount parameter.
        if (used0 * 10_000 < ctx.amount0 * MIN_LP_CONSUMED_BPS || used1 * 10_000 < ctx.amount1 * MIN_LP_CONSUMED_BPS) {
            revert InsufficientLiquidityConsumed();
        }
        // Ceiling: this module settles by direct transfer out of a balance that also holds the fee legs
        // and the `pendingVaultCut` stash, so an overcharge would be paid out of other money. Both
        // checks precede the settle.
        if (used0 > ctx.amount0 || used1 > ctx.amount1) revert LiquidityConsumedExceedsLeg();

        // Settle and take against this module, which holds both currencies.
        if (delta0 < 0) ctx.poolKey.currency0.settle(ctx.poolManager, address(this), used0, false);
        if (delta1 < 0) ctx.poolKey.currency1.settle(ctx.poolManager, address(this), used1, false);
        if (delta0 > 0) ctx.poolKey.currency0.take(ctx.poolManager, address(this), uint256(delta0), false);
        if (delta1 > 0) ctx.poolKey.currency1.take(ctx.poolManager, address(this), uint256(delta1), false);

        return abi.encode(liq, used0, used1);
    }

    /// @dev Pokes the graduation position with a zero liquidity delta and takes the fees it credits.
    ///      The alignment hook holds no liquidity permissions, so the poke's delta is the fees alone.
    function _collectCallback(bytes calldata data) private returns (bytes memory) {
        (, PoolKey memory key, bytes32 salt) = abi.decode(data, (uint8, PoolKey, bytes32));
        (BalanceDelta delta,) = v4PoolManager.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(tickSpacing),
                tickUpper: TickMath.maxUsableTick(tickSpacing),
                liquidityDelta: 0,
                salt: salt
            }),
            ""
        );
        uint256 fee0 = uint256(uint128(delta.amount0()));
        uint256 fee1 = uint256(uint128(delta.amount1()));
        if (fee0 > 0) key.currency0.take(v4PoolManager, address(this), fee0, false);
        if (fee1 > 0) key.currency1.take(v4PoolManager, address(this), fee1, false);
        return abi.encode(fee0, fee1);
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    /// @dev Moves a graduation pool that holds no liquidity back onto `ctx.resetSqrtPriceLimitX96`.
    /// With no liquidity resting in the pool, a swap reaches its price limit for free, so the 1 wei
    /// specified is never actually taken. Settles whatever the pool manager's delta reports, as the
    /// liquidity-add step below does.
    function _resetEmptyPoolPrice(CallbackContext memory ctx) private {
        BalanceDelta delta = ctx.poolManager
            .swap(
                ctx.poolKey,
                IPoolManager.SwapParams({
                    zeroForOne: ctx.resetZeroForOne, amountSpecified: -1, sqrtPriceLimitX96: ctx.resetSqrtPriceLimitX96
                }),
                ""
            );
        int256 delta0 = delta.amount0();
        int256 delta1 = delta.amount1();
        if (delta0 < 0) ctx.poolKey.currency0.settle(ctx.poolManager, address(this), uint256(-delta0), false);
        if (delta1 < 0) ctx.poolKey.currency1.settle(ctx.poolManager, address(this), uint256(-delta1), false);
        if (delta0 > 0) ctx.poolKey.currency0.take(ctx.poolManager, address(this), uint256(delta0), false);
        if (delta1 > 0) ctx.poolKey.currency1.take(ctx.poolManager, address(this), uint256(delta1), false);
    }

    /// @dev The graduation position's salt: the instance, which has one position.
    function _positionSalt(address instance) private pure returns (bytes32) {
        return bytes32(uint256(uint160(instance)));
    }

    /// @dev Returns the graduation split of `p.ethReserve` with both diverted legs tithed.
    /// Reverts {NoETHForPool} or {NoTokensForPool} when either pool side is zero.
    function _computeAmounts(ILiquidityDeployerModule.DeployParams calldata p)
        internal
        pure
        returns (AmountsResult memory r)
    {
        // The split sees only the sum of the diverted legs. `minPoolEth` is 0: the pool floor is
        // instance policy, and `splitGraduation` only re-clamps the carve to the LP share.
        uint256 carve = p.creator == address(0) ? 0 : p.carveEth + p.excessEth;
        RevenueSplitLib.GraduationSplit memory g = RevenueSplitLib.splitGraduation(p.ethReserve, carve, 0);
        r.protocolFee = g.protocolCut;
        r.vaultCut = g.vaultCut;
        r.creatorCut = g.creatorCut;
        r.carvePaid = g.carveApplied;
        r.ethForPool = g.ethForPool;
        r.tokensForPool = p.tokenReserve;

        if (r.ethForPool == 0) revert NoETHForPool();
        if (r.tokensForPool == 0) revert NoTokensForPool();
    }

    /// @dev Returns the pool's `sqrtPriceX96` for the given sides, clamped inside the V4 price range.
    function _computeSqrtPrice(uint256 ethForPool, uint256 tokensForPool, bool token0IsThis)
        internal
        pure
        returns (uint160 sqrtPriceX96)
    {
        uint256 numerator = token0IsThis ? ethForPool : tokensForPool;
        uint256 denominator = token0IsThis ? tokensForPool : ethForPool;
        uint256 priceX192 = FixedPointMathLib.fullMulDiv(numerator, 1 << 192, denominator);
        uint256 sqrtRaw = FixedPointMathLib.sqrt(priceX192);
        if (sqrtRaw > type(uint160).max) sqrtRaw = type(uint160).max;
        sqrtPriceX96 = uint160(sqrtRaw);
        if (sqrtPriceX96 < TickMath.MIN_SQRT_PRICE + 1) sqrtPriceX96 = TickMath.MIN_SQRT_PRICE + 1;
        if (sqrtPriceX96 > TickMath.MAX_SQRT_PRICE - 1) sqrtPriceX96 = TickMath.MAX_SQRT_PRICE - 1;
    }

    /// @dev Initializes a fresh pool at `intendedSqrtPriceX96`; accepts an already-initialized one
    /// within {MAX_INIT_PRICE_DEVIATION_BPS}; or, for one outside that band holding no liquidity,
    /// returns the swap direction that moves it back, performed inside the same unlock as the
    /// liquidity add. Reverts {PoolPriceMismatch} only when liquidity is already resting at the
    /// skewed price — restoring that would take value from its owner, so it stays a dead end.
    ///
    /// Note: V4 `initialize` reverts on an initialized pool, so an unconditional call would let a
    /// front-runner block graduation permanently.
    function _initOrValidatePool(PoolKey memory poolKey, uint160 intendedSqrtPriceX96)
        internal
        returns (bool needsPriceReset, bool zeroForOne)
    {
        PoolId poolId = poolKey.toId();
        (uint160 existingSqrtPriceX96,,,) = v4PoolManager.getSlot0(poolId);
        if (existingSqrtPriceX96 == 0) {
            v4PoolManager.initialize(poolKey, intendedSqrtPriceX96);
            return (false, false);
        }
        if (_isSqrtPriceWithinTolerance(existingSqrtPriceX96, intendedSqrtPriceX96)) {
            return (false, false);
        }
        if (v4PoolManager.getLiquidity(poolId) != 0) revert PoolPriceMismatch();
        return (true, existingSqrtPriceX96 > intendedSqrtPriceX96);
    }

    /// @dev True iff the existing pool's price is within {MAX_INIT_PRICE_DEVIATION_BPS} of the
    /// intended price.
    ///
    /// Note: Measured on price, since a band on the root would be about twice its label. The deviation
    /// `|e² − i²| / i² = diff·sum / i²` overflows at the top of the `uint160` range, so the comparison is
    /// `(diff·sum / i)·10000 <= i·bps`, with one floor from `fullMulDiv`.
    function _isSqrtPriceWithinTolerance(uint160 existingSqrtPriceX96, uint160 intendedSqrtPriceX96)
        internal
        pure
        returns (bool)
    {
        uint256 diff = existingSqrtPriceX96 > intendedSqrtPriceX96
            ? existingSqrtPriceX96 - intendedSqrtPriceX96
            : intendedSqrtPriceX96 - existingSqrtPriceX96;
        uint256 sum = uint256(existingSqrtPriceX96) + intendedSqrtPriceX96;
        uint256 deviation = FixedPointMathLib.fullMulDiv(diff, sum, intendedSqrtPriceX96);
        return deviation * 10_000 <= uint256(intendedSqrtPriceX96) * MAX_INIT_PRICE_DEVIATION_BPS;
    }

    /// @dev Permissionlessly re-sends `instance`'s stashed vault cut to its bound vault, or to the
    /// instance's creator if that vault's target is de-curated. Reverts {NoPendingVaultCut} if nothing
    /// is stashed; a vault that still reverts reverts the whole call, restoring the stash.
    /// Emits {VaultContributionRetried} or {PendingVaultCutReturnedToCreator}.
    function flushPendingVaultCut(address instance) external {
        PendingCut memory pc = pendingVaultCut[instance];
        if (pc.amount == 0) revert NoPendingVaultCut();
        delete pendingVaultCut[instance];
        if (!masterRegistry.isVaultRegistered(pc.vault)) {
            // The creator is the instance's `owner()`, the address the graduation paid as
            // `DeployParams.creator`, so `PendingCut` needs no creator field.
            address creator = IFactoryInstance(instance).owner();
            SafeTransferLib.forceSafeTransferETH(creator, pc.amount);
            emit PendingVaultCutReturnedToCreator(pc.vault, creator, pc.amount);
        } else {
            IAlignmentVault(payable(pc.vault)).receiveContribution{ value: pc.amount }(
                Currency.wrap(address(0)), pc.amount, instance
            );
            emit VaultContributionRetried(pc.vault, instance, pc.amount);
        }
    }

    /// @dev Permissionlessly sends this module's balance of coin `instance` (an ERC404 instance is its
    /// own token) back to `instance`. Reverts {NoUnconsumedCoin} when the balance is zero.
    ///
    /// Note: Coin only, with no destination parameter, so a caller chooses nothing. ETH is never swept:
    /// it backs the {PendingCut} invariant. Not a removal path: the position lives in the pool manager.
    function sweepUnconsumedCoin(address instance) external {
        uint256 amount = SafeTransferLib.balanceOf(instance, address(this));
        if (amount == 0) revert NoUnconsumedCoin();
        SafeTransferLib.safeTransfer(instance, instance, amount);
        emit UnconsumedCoinSwept(instance, amount);
    }

    /// @dev Permissionlessly collects `instance`'s graduation-position LP fees and returns
    /// `(ethAmount, coinAmount)`. ETH goes to the registry's active vault, following the vault cut's
    /// rules (de-curated or absent → creator; reverting → {pendingVaultCut}); coin goes to the creator,
    /// or to the instance once renounced. Reverts {NoGraduationPosition}. Emits {LpFeesCollected}.
    ///
    /// Note: Not a removal path: the poke's liquidity delta is zero (`LpLockInvariant.t.sol`). DN404
    /// mints without a receiver hook, so a creator cannot block the coin transfer by reverting.
    // slither-disable-next-line reentrancy-events,reentrancy-benign
    function collectLpFees(address instance) external returns (uint256 ethAmount, uint256 coinAmount) {
        GraduationLp memory g = graduationLp[instance];
        if (g.token == address(0)) revert NoGraduationPosition();
        address hook = graduationHook[instance];
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(g.token),
            fee: hook == address(0) ? poolFee : LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: tickSpacing,
            hooks: IHooks(hook)
        });
        (ethAmount, coinAmount) =
            abi.decode(v4PoolManager.unlock(abi.encode(uint8(1), key, _positionSalt(instance))), (uint256, uint256));

        address creator = IFactoryInstance(instance).owner();
        if (coinAmount > 0) {
            if (creator == address(0)) {
                SafeTransferLib.safeTransfer(g.token, instance, coinAmount);
                emit LpFeeCoinReturnedToInstance(instance, coinAmount);
            } else {
                SafeTransferLib.safeTransfer(g.token, creator, coinAmount);
                emit LpFeeCoinPaidToCreator(instance, creator, coinAmount);
            }
        }
        if (ethAmount > 0) {
            // The vault can be migrated after graduation, so the fee follows the registry's active one.
            try masterRegistry.getActiveVault(instance) returns (address active) {
                if (active != address(0)) g.vault = active;
            } catch { }
            if (g.vault == address(0) || !masterRegistry.isVaultRegistered(g.vault)) {
                SafeTransferLib.forceSafeTransferETH(creator, ethAmount);
                emit LpFeeReturnedToCreator(g.vault, creator, ethAmount);
            } else {
                try IAlignmentVault(payable(g.vault)).receiveContribution{ value: ethAmount }(
                    Currency.wrap(address(0)), ethAmount, instance
                ) {
                    emit LpFeeVaultContribution(g.vault, instance, ethAmount);
                } catch {
                    PendingCut storage pc = pendingVaultCut[instance];
                    pc.vault = g.vault;
                    pc.amount += ethAmount;
                    emit VaultContributionFailed(g.vault, instance, ethAmount);
                }
            }
        }
        emit LpFeesCollected(instance, ethAmount, coinAmount);
    }

    /// @dev Accepts ETH.
    receive() external payable { }

    // ==== IComponentModule ====

    /// @dev Returns the module's metadata URI.
    function metadataURI() external view override returns (string memory) {
        return _metadataURI;
    }

    /// @dev Sets the metadata URI to `uri`. Owner only. Emits {MetadataURIUpdated}.
    function setMetadataURI(string calldata uri) external override onlyOwner {
        _metadataURI = uri;
        emit MetadataURIUpdated(uri);
    }

    // ==== Alignment-hook type selection setters (owner-only) ====

    /// @dev Sets {alignmentHookFactory} to `factory`, a factory registered under
    /// `FeatureUtils.ALIGNMENT_HOOK`, or `address(0)` for untaxed pools. Owner only. Applies to later
    /// graduations. Emits {AlignmentHookFactoryUpdated}.
    function setAlignmentHookFactory(address factory) external onlyOwner {
        alignmentHookFactory = factory;
        emit AlignmentHookFactoryUpdated(factory);
    }

    /// @dev Sets {hookFeeBips} for hooks deployed after this call. Owner only. Reverts
    /// {HookFeeTooHigh} above 10000. Emits {HookFeeBipsUpdated}.
    function setHookFeeBips(uint256 bips) external onlyOwner {
        if (bips > 10_000) revert HookFeeTooHigh();
        hookFeeBips = bips;
        emit HookFeeBipsUpdated(bips);
    }

    /// @dev Sets {lpFeeRate} for hooks deployed after this call. Owner only. Reverts
    /// {LpFeeRateTooHigh} above {MAX_LP_FEE_RATE}. Emits {LpFeeRateUpdated}.
    ///
    /// Note: Bounded by the hook's own ceiling, not `LPFeeLibrary.MAX_LP_FEE`: the hook's constructor
    /// refuses a higher rate, so a rate above it would revert `deployHook` and every graduation.
    function setLpFeeRate(uint24 rate) external onlyOwner {
        if (rate > MAX_LP_FEE_RATE) revert LpFeeRateTooHigh();
        lpFeeRate = rate;
        emit LpFeeRateUpdated(rate);
    }

    /// @dev Sets {protocolOwnedLiquidity} to `pol`; `address(0)` turns the diversion off. Owner only.
    /// Emits {ProtocolOwnedLiquidityUpdated}.
    ///
    /// Note: Has no effect until `pol`'s own `approvedDeployer` names this module.
    function setProtocolOwnedLiquidity(address pol) external onlyOwner {
        protocolOwnedLiquidity = pol;
        emit ProtocolOwnedLiquidityUpdated(pol);
    }

    /// @dev Sets {polFeeBps}. Owner only. Reverts {PolFeeBpsTooHigh} above 10000. Emits
    /// {PolFeeBpsUpdated}.
    function setPolFeeBps(uint16 bps) external onlyOwner {
        if (bps > 10_000) revert PolFeeBpsTooHigh();
        polFeeBps = bps;
        emit PolFeeBpsUpdated(bps);
    }
}
