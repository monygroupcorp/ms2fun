// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IERC20 } from "../../shared/interfaces/IERC20.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { ILiquidityDeployerModule, IGraduationSkipNFTTarget } from "../../interfaces/ILiquidityDeployerModule.sol";
import { IFactoryInstance } from "../../interfaces/IFactoryInstance.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { Ownable } from "solady/auth/Ownable.sol";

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

    function addLiquidity(
        PoolKey calldata poolKey,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amount0, uint256 amount1, uint256 liquidity);
}

/// @title ZAMMLiquidityDeployerModule
/// @notice Singleton an ERC404 instance calls at graduation to deploy its ZAMM liquidity and pay the
/// graduation split.
///
/// @dev Note:
/// - Invariant: the graduation LP shares are minted to the instance and permanently locked. Neither
///   this module nor the instance has any path that transfers, burns or removes them. This MUST NOT
///   change. Pinned by `test/factories/LpLockInvariant.t.sol`.
/// - The graduated pool is untaxed: `feeOrHook` is a plain LP fee with no alignment hook.
/// - Invariant: de-curation may destroy value but MUST NOT transfer it to the protocol. No
///   `isVaultRegistered`-false branch routes to `protocolTreasury`.
contract ZAMMLiquidityDeployerModule is ILiquidityDeployerModule, Ownable {
    error ETHMismatch();
    error NoETHForPool();
    error NoTokensForPool();
    /// @dev Caller is not the genuine, registered ERC404 instance named in p.instance.
    error UnauthorizedCaller();
    /// @dev An attacker pre-seeded the graduation pool at a reserve ratio outside tolerance.
    error PoolPriceMismatch();
    /// @dev flushPendingVaultCut called for an instance with no stashed cut.
    error NoPendingVaultCut();
    /// @dev sweepUnconsumedCoin called for an instance holding no stray coin here.
    error NoUnconsumedCoin();

    /// @dev Max deviation, in bps, between an already-seeded pool's reserve ratio and the graduation
    /// ratio. A larger gap reverts graduation (retryable) rather than add liquidity at a front-runner's price.
    uint256 public constant MAX_INIT_PRICE_DEVIATION_BPS = 100;

    address public immutable zamm;
    uint256 public immutable feeOrHook;
    IMasterRegistry public immutable masterRegistry;

    string private _metadataURI;

    /// @dev A graduation vault cut the vault rejected, held here for {flushPendingVaultCut}. Stores the
    /// bound vault so a retry can only re-send to it.
    ///
    /// Note: Invariant: the sum of every `pendingVaultCut[*].amount` is <= `address(this).balance`.
    struct PendingCut {
        address vault;
        uint256 amount;
    }

    mapping(address => PendingCut) public pendingVaultCut;

    // slither-disable-next-line missing-zero-check
    constructor(address _zamm, uint256 _feeOrHook, address _masterRegistry) {
        zamm = _zamm;
        feeOrHook = _feeOrHook;
        masterRegistry = IMasterRegistry(_masterRegistry);
        _initializeOwner(msg.sender);
    }

    struct PoolResult {
        uint256 ethForPool;
        uint256 protocolFee; // 1% of raise + 1% of carve → protocol treasury
        uint256 vaultCut; // 19% of raise + 19% of carve → alignment vault
        uint256 creatorCut; // 80% of carve → creator
        uint256 carvePaid; // effective gross diversion: carve + excess, post-clamp
        bool ethIsToken0;
        address token0;
        address token1;
        uint256 liquidity;
        uint256 residueTithed; // LP ETH the venue declined, folded onto the rail here
        uint256 ethUsed; // ETH the pool actually took out of ethForPool
        uint256 coinUsed; // coin the pool actually pulled out of p.tokenReserve
    }

    event LiquidityDeployed(address indexed zamm, address token0, address token1, uint256 liquidity);
    event GraduationFeePaid(address indexed treasury, uint256 amount);
    event GraduationVaultContribution(address indexed vault, uint256 amount);
    /// @notice The creator's own carve. `requested` is `p.carveEth`, the amount the creator asked for,
    ///         and never includes any other diverted leg.
    event CreatorCarvePaid(address indexed instance, address indexed creator, uint256 requested, uint256 paid);
    /// @notice LP-share ETH the caller's parity clamp could not place at the pool price, tithed 80/19/1 on
    ///         the same rail as the carve. Mirrors the instance's `GraduationEthDiverted.excessEth`.
    event GraduationExcessTithed(address indexed instance, uint256 amount);
    /// @notice A graduation vault cut could not be delivered and was stashed for retry.
    event VaultContributionFailed(address indexed vault, address indexed instance, uint256 amount);
    /// @notice A stashed graduation vault cut was re-delivered.
    event VaultContributionRetried(address indexed vault, address indexed instance, uint256 amount);
    /// @notice The vault's alignment target was de-curated (`isVaultRegistered` false); the graduation
    ///         community cut was returned to the creator instead of feeding the de-curated vault.
    event VaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @notice A stashed vault cut was returned to the instance's creator on the retry, because the
    ///         vault's alignment target was de-curated while the cut sat pending.
    /// @dev Distinct from {VaultCutReturnedToCreator} so a tithe report does not double-count a cut that
    ///      was stashed once and returned later.
    event PendingVaultCutReturnedToCreator(address indexed vault, address indexed creator, uint256 amount);
    /// @notice The LP capital ZAMM did not take, and where it went. `ethTithed` joined the 80/19/1 rail
    ///         as a second `excessEth` leg; `ethReturned` and `coinReturned` went back to the graduating
    ///         instance.
    /// @dev Non-zero only when the pool was already seeded inside `MAX_INIT_PRICE_DEVIATION_BPS` but not at
    ///      the graduation ratio. `ethTithed` and `ethReturned` are never both non-zero (with no creator
    ///      the ETH goes to the instance). Only `ethTithed` is revenue; with {CreatorCarvePaid} and
    ///      {GraduationExcessTithed} it sums to the graduation's diverted total.
    event GraduationResidueReturned(
        address indexed instance, uint256 ethTithed, uint256 ethReturned, uint256 coinReturned
    );
    /// @notice Coin swept out of this module to the instance that graduated it.
    event UnconsumedCoinSwept(address indexed instance, uint256 amount);

    /**
     * @notice Deploy ZAMM liquidity on behalf of an ERC404BondingInstance.
     * @dev Caller must transfer tokenReserve tokens to this contract before calling.
     *      ETH must equal p.ethReserve exactly.
     */
    // slither-disable-next-line reentrancy-events
    function deployLiquidity(DeployParams calldata p) external payable override {
        // Only a registered ERC404 instance acting as itself may deploy liquidity (instance == token,
        // and the instance is msg.sender at graduation), so a crafted DeployParams is refused.
        if (msg.sender != p.instance || !masterRegistry.isRegisteredInstance(msg.sender)) {
            revert UnauthorizedCaller();
        }
        if (msg.value != p.ethReserve) revert ETHMismatch();

        // Flag `zamm` skipNFT before any coin moves, or the AMM would receive the coin side as NFT ids
        // and re-mint them on every sell. Not fail-soft: an instance that cannot be told must not graduate.
        IGraduationSkipNFTTarget(p.instance).markGraduationSkipNFT(zamm);

        PoolResult memory r = _deployPool(p);
        _returnResidue(p, r);
        _payFees(p, r);
    }

    /// @dev Routes the LP capital ZAMM did not take, in the same transaction: ETH joins the 80/19/1 rail
    ///      via {_titheResidue} (or goes to the instance when there is no creator), coin goes back to the
    ///      instance and the leftover allowance is zeroed. Emits {GraduationResidueReturned}.
    ///
    ///      Note: Anything left in this singleton would be unattributable. Not a removal path: only what
    ///      never entered the pool moves.
    function _returnResidue(ILiquidityDeployerModule.DeployParams calldata p, PoolResult memory r) private {
        uint256 ethResidue = r.ethForPool - r.ethUsed;
        uint256 coinResidue = p.tokenReserve - r.coinUsed;

        if (ethResidue != 0) {
            if (p.creator == address(0)) {
                SafeTransferLib.forceSafeTransferETH(p.instance, ethResidue);
            } else {
                _titheResidue(p, r, ethResidue);
            }
        }
        if (coinResidue != 0) {
            IERC20(p.token).approve(zamm, 0);
            SafeTransferLib.safeTransfer(p.token, p.instance, coinResidue);
        }
        if (ethResidue != 0 || coinResidue != 0) {
            bool renounced = p.creator == address(0);
            emit GraduationResidueReturned(
                p.instance, renounced ? 0 : ethResidue, renounced ? ethResidue : 0, coinResidue
            );
        }
        // `r` describes the pool as delivered, not as sized. `_titheResidue` already lands
        // `ethForPool` on this value; the no-creator branch does not.
        r.ethForPool = r.ethUsed;
    }

    /// @dev Re-runs the graduation split with `residueEth` added to the diverted legs, so every figure
    ///      {_payFees} pays is computed against the ETH the pool took.
    function _titheResidue(ILiquidityDeployerModule.DeployParams calldata p, PoolResult memory r, uint256 residueEth)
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

    /// @dev Sends this module's balance of `instance`'s coin (the instance is its own token) back to
    ///      `instance`. Permissionless; the caller chooses no destination. Reverts {NoUnconsumedCoin}.
    ///
    ///      Note: Coin only: the module's ETH backs live graduations and the `pendingVaultCut` stash.
    function sweepUnconsumedCoin(address instance) external {
        uint256 amount = SafeTransferLib.balanceOf(instance, address(this));
        if (amount == 0) revert NoUnconsumedCoin();
        SafeTransferLib.safeTransfer(instance, instance, amount);
        emit UnconsumedCoinSwept(instance, amount);
    }

    // slither-disable-next-line arbitrary-send-eth,unused-return
    function _deployPool(ILiquidityDeployerModule.DeployParams calldata p) private returns (PoolResult memory r) {
        // Split the raise, plus the diverted legs (the creator's carve and the caller's unplaceable
        // parity residue), which ride the same rail. splitGraduation re-clamps to the LP share.
        uint256 carve = p.creator == address(0) ? 0 : p.carveEth + p.excessEth;
        RevenueSplitLib.GraduationSplit memory g = RevenueSplitLib.splitGraduation(p.ethReserve, carve, 0);
        r.protocolFee = g.protocolCut;
        r.vaultCut = g.vaultCut;
        r.creatorCut = g.creatorCut;
        r.carvePaid = g.carveApplied;
        r.ethForPool = g.ethForPool;
        if (r.ethForPool == 0) revert NoETHForPool();
        if (p.tokenReserve == 0) revert NoTokensForPool();

        r.ethIsToken0 = address(0) < p.token;
        r.token0 = r.ethIsToken0 ? address(0) : p.token;
        r.token1 = r.ethIsToken0 ? p.token : address(0);

        IERC20(p.token).approve(zamm, p.tokenReserve);

        IZAMM.PoolKey memory zammKey =
            IZAMM.PoolKey({ id0: 0, id1: 0, token0: r.token0, token1: r.token1, feeOrHook: feeOrHook });

        uint256 a0 = r.ethIsToken0 ? r.ethForPool : p.tokenReserve;
        uint256 a1 = r.ethIsToken0 ? p.tokenReserve : r.ethForPool;

        // Front-run-safe: a fresh pool (zero reserves) is created at our ratio by addLiquidity. If an
        // attacker pre-seeded the pool, addLiquidity would deposit at their ratio, so it is accepted
        // only within tolerance of our intended a1/a0, else this reverts (retryable).
        _requireReserveRatioWithinTolerance(uint256(keccak256(abi.encode(zammKey))), a0, a1);

        uint256 a0Min = a0 * 99 / 100; // 1% slippage tolerance
        uint256 a1Min = a1 * 99 / 100;
        // The return values are kept: `addLiquidity` caps both legs at the pool's live reserve ratio and
        // refunds the ETH remainder to msg.sender (this module), so `(amount0, amount1)` is what the
        // venue actually took.
        uint256 used0;
        uint256 used1;
        (used0, used1, r.liquidity) =
            IZAMM(zamm).addLiquidity{ value: r.ethForPool }(zammKey, a0, a1, a0Min, a1Min, p.instance, block.timestamp);
        (r.ethUsed, r.coinUsed) = r.ethIsToken0 ? (used0, used1) : (used1, used0);
    }

    // slither-disable-next-line arbitrary-send-eth,reentrancy-events
    function _payFees(ILiquidityDeployerModule.DeployParams calldata p, PoolResult memory r) private {
        // 1% of raise (+ 1% of carve) → protocol treasury
        if (r.protocolFee > 0 && p.protocolTreasury != address(0)) {
            SafeTransferLib.safeTransferETH(p.protocolTreasury, r.protocolFee);
            emit GraduationFeePaid(p.protocolTreasury, r.protocolFee);
        }
        // 19% of raise (+ 19% of carve) → alignment vault. A reverting vault must not brick graduation,
        // so on failure the cut is stashed in pendingVaultCut[p.instance] for flushPendingVaultCut.
        if (r.vaultCut > 0 && p.vault != address(0)) {
            // De-curated target: the community cut folds into the creator leg, never the protocol.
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
        // 80% of carve → creator, plus any community cut folded in by the de-curation gate above.
        // Force-transfer: a creator contract that rejects ETH cannot brick graduation.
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
        // Guarded because with no creator the split zeroes the carve while `p.carveEth` keeps the
        // request (`test_deployLiquidity_carve_zeroCreatorZeroesCarve`).
        uint256 diverted = p.carveEth + r.residueTithed;
        if (r.carvePaid > diverted) {
            emit GraduationExcessTithed(p.instance, r.carvePaid - diverted);
        }
        emit LiquidityDeployed(zamm, r.token0, r.token1, r.liquidity);
    }

    /// @dev Reverts unless the existing pool's reserve ratio matches the intended a1/a0 within
    ///      MAX_INIT_PRICE_DEVIATION_BPS. A fresh pool (both reserves zero) passes — addLiquidity then
    ///      creates it at our ratio. Compared cross-multiplied (reserve1·a0 vs reserve0·a1) to avoid
    ///      division; reserves are uint112 and amounts fit ETH/token magnitudes, so no overflow.
    function _requireReserveRatioWithinTolerance(uint256 poolId, uint256 a0, uint256 a1) private view {
        IZAMM.Pool memory pool = IZAMM(zamm).pools(poolId);
        if (pool.reserve0 == 0 && pool.reserve1 == 0) return; // fresh pool → created at our ratio
        uint256 lhs = uint256(pool.reserve1) * a0;
        uint256 rhs = uint256(pool.reserve0) * a1;
        uint256 diff = lhs > rhs ? lhs - rhs : rhs - lhs;
        if (diff * 10_000 > rhs * MAX_INIT_PRICE_DEVIATION_BPS) revert PoolPriceMismatch();
    }

    /// @dev Re-sends `instance`'s stashed vault cut to the vault bound at stash time, or to the instance's
    ///      creator if that target is de-curated. Permissionless. Reverts {NoPendingVaultCut}, and reverts
    ///      whole (restoring the stash) if the vault still rejects it.
    function flushPendingVaultCut(address instance) external {
        PendingCut memory pc = pendingVaultCut[instance];
        if (pc.amount == 0) revert NoPendingVaultCut();
        delete pendingVaultCut[instance];
        if (!masterRegistry.isVaultRegistered(pc.vault)) {
            // The creator is the instance's `owner()`, the address the graduation leg pays. Force-send so
            // a creator that rejects ETH cannot strand the retry.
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

    receive() external payable { }

    // ── IComponentModule ───────────────────────────────────────────────────────

    function metadataURI() external view override returns (string memory) {
        return _metadataURI;
    }

    function setMetadataURI(string calldata uri) external override onlyOwner {
        _metadataURI = uri;
        emit MetadataURIUpdated(uri);
    }
}
