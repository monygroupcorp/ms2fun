// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { SafeOwnableUUPS } from "../shared/SafeOwnableUUPS.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/types/BalanceDelta.sol";
import { CurrencySettler } from "../libraries/v4/CurrencySettler.sol";
import { LiquidityAmounts } from "../libraries/v4/LiquidityAmounts.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { IMasterRegistry } from "../master/interfaces/IMasterRegistry.sol";

/**
 * @title ProtocolOwnedLiquidityV1
 * @notice UUPS holder of protocol-owned Uniswap V4 liquidity (POL) and the fees it collects.
 * @dev Note:
 *      - Kept apart from ProtocolTreasuryV1, so the always-live treasury carries no V4 `unlock` reentrancy
 *        surface.
 *      - Only a registered instance, or `approvedDeployer` on its behalf, funds a position ({receivePOL}).
 *      - {claimPOLFees} is permissionless; {withdrawPOL}, {withdrawETH} and {withdrawERC20} are owner-only.
 *      - The V4 `unlock` callback is the only external interaction surface; every entry to it is
 *        `nonReentrant`.
 */
// slither-disable-next-line missing-inheritance
contract ProtocolOwnedLiquidityV1 is SafeOwnableUUPS, ReentrancyGuard, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using CurrencySettler for Currency;
    using StateLibrary for IPoolManager;

    // ============ Custom Errors ============
    // Note: AlreadyInitialized() and Unauthorized() are inherited from Ownable

    error InvalidAddress();
    error RegistryNotConfigured();
    error NotRegisteredInstance();
    error V4NotConfigured();
    error WETHNotConfigured();
    error POLAlreadyDeployed();
    error NoPOLPosition();
    error InvalidRecipient();
    error InsufficientBalance();
    /// @notice `withdrawPOL` was asked for zero liquidity, or for more than the position holds.
    error InvalidLiquidityAmount();
    /// @notice `msg.value` did not equal the native-currency leg the caller must escrow for this deploy.
    error NativeValueMismatch();
    /// @notice The deploy priced out to zero liquidity, so it would have recorded a position that holds nothing.
    error ZeroLiquidityDeploy();

    // ============ Events ============

    event V4PoolManagerUpdated(address indexed newPoolManager);
    event WETHUpdated(address indexed newWETH);
    event MasterRegistryUpdated(address indexed newRegistry);
    event ApprovedDeployerUpdated(address indexed deployer);
    event POLPositionDeployed(address indexed instance, uint128 liquidity, bytes32 salt);
    event POLFeesCollected(address indexed instance, uint256 amount0, uint256 amount1);
    event POLPositionWithdrawn(address indexed instance, uint128 liquidity, uint256 amount0, uint256 amount1);
    event ETHWithdrawn(address indexed to, uint256 amount);
    event ERC20Withdrawn(address indexed token, address indexed to, uint256 amount);

    // ============ Initialization ============

    bool private _initialized;

    // ============ Configuration ============

    address public v4PoolManager;
    address public weth;
    IMasterRegistry public masterRegistry;

    /// @notice A liquidity-deployer module allowed to fund a registered instance's POL position on its
    ///         behalf; `address(0)` disables the bypass.
    /// @dev A deployer module is a singleton shared by every instance graduating through it, so the
    ///      position is keyed, gated and enumerated by the `instance` argument, never by the module.
    address public approvedDeployer;

    // ============ POL Position Tracking ============

    struct POLPosition {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
        uint128 liquidity;
    }

    mapping(address => POLPosition) internal _polPositions; // instance => position
    address[] public polInstances;

    /// @notice Cumulative POL fees collected (in wei-equivalents summed across both currencies).
    uint256 public totalPOLFeesCollected;

    /// @dev Whether an instance is in the append-only `polInstances`. An instance can deploy again after a
    ///      full {withdrawPOL} exit, so the push is keyed on this flag, not on the live position. Declared
    ///      last in the layout for upgrade safety.
    mapping(address => bool) internal _polInstanceListed;

    // ============ V4 Callback Routing (mirrors UniAlignmentVault pattern) ============

    enum CallbackOperation {
        DEPLOY_POL,
        COLLECT_FEES,
        WITHDRAW_POL
    }

    struct CallbackData {
        CallbackOperation operation;
        bytes data;
    }

    struct DeployPOLCallbackData {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
        uint256 amount0;
        uint256 amount1;
    }

    struct CollectFeesCallbackData {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
    }

    struct WithdrawPOLCallbackData {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
        uint128 liquidity;
    }

    function initialize(address _owner) external {
        if (_initialized) revert AlreadyInitialized();
        if (_owner == address(0)) revert InvalidAddress();
        _initialized = true;
        _setOwner(_owner);
    }

    /// @notice Accept native ETH taken from the PoolManager during settlement.
    receive() external payable { }

    // ============ Configuration ============

    function setV4PoolManager(address _pm) external onlyOwner {
        if (_pm == address(0)) revert InvalidAddress();
        v4PoolManager = _pm;
        emit V4PoolManagerUpdated(_pm);
    }

    function setWETH(address _weth) external onlyOwner {
        if (_weth == address(0)) revert InvalidAddress();
        weth = _weth;
        emit WETHUpdated(_weth);
    }

    function setMasterRegistry(address _registry) external onlyOwner {
        if (_registry == address(0)) revert InvalidAddress();
        masterRegistry = IMasterRegistry(_registry);
        emit MasterRegistryUpdated(_registry);
    }

    /// @notice Set the deployer module allowed to fund a POL position on a registered instance's
    ///         behalf. `address(0)` disables the bypass, requiring every call to come from the
    ///         registered instance itself.
    function setApprovedDeployer(address _deployer) external onlyOwner {
        approvedDeployer = _deployer;
        emit ApprovedDeployerUpdated(_deployer);
    }

    // ============ Protocol-Owned Liquidity ============

    /// @notice Deploy protocol-owned LP for the registered `instance` at graduation, called by the instance
    ///         or by `approvedDeployer` on its behalf.
    /// @dev The caller escrows all capital in this call: the native leg as exactly `msg.value`, each ERC20
    ///      leg by `transferFrom`. The position is funded only from that escrow, never from this contract's
    ///      shared balance, and unconsumed escrow is refunded. Reverts `POLAlreadyDeployed` while the
    ///      instance holds a live position. Emits {POLPositionDeployed}.
    // slither-disable-next-line reentrancy-benign,reentrancy-events,reentrancy-no-eth,unused-return
    function receivePOL(
        address instance,
        PoolKey calldata poolKey,
        int24 tickLower,
        int24 tickUpper,
        uint256 amount0,
        uint256 amount1
    ) external payable nonReentrant {
        if (msg.sender != instance && (approvedDeployer == address(0) || msg.sender != approvedDeployer)) {
            revert NotRegisteredInstance();
        }
        if (address(masterRegistry) == address(0)) revert RegistryNotConfigured();
        if (!masterRegistry.isRegisteredInstance(instance)) revert NotRegisteredInstance();
        if (v4PoolManager == address(0)) revert V4NotConfigured();
        if (weth == address(0)) revert WETHNotConfigured();
        if (_polPositions[instance].liquidity != 0) revert POLAlreadyDeployed();

        // Deterministic salt per instance
        bytes32 salt = keccak256(abi.encodePacked("POL", instance));

        Currency currency0 = poolKey.currency0;
        Currency currency1 = poolKey.currency1;

        // Escrow the caller's capital: the native leg arrives as `msg.value`, which must equal it exactly
        // (so a token-only pool rejects any `msg.value`), and each ERC20 leg is pulled now. No PoolManager
        // allowance is granted: `_settleDelta` pays ERC20 legs by `transfer`
        // (`test_receivePOL_NoPoolManagerAllowance`).
        uint256 nativeAmount;
        if (currency0.isAddressZero()) {
            nativeAmount = amount0;
        } else {
            SafeTransferLib.safeTransferFrom(Currency.unwrap(currency0), msg.sender, address(this), amount0);
        }
        if (currency1.isAddressZero()) {
            nativeAmount = amount1;
        } else {
            SafeTransferLib.safeTransferFrom(Currency.unwrap(currency1), msg.sender, address(this), amount1);
        }
        if (msg.value != nativeAmount) revert NativeValueMismatch();

        // Deploy via unlock callback
        CallbackData memory cbData = CallbackData({
            operation: CallbackOperation.DEPLOY_POL,
            data: abi.encode(
                DeployPOLCallbackData({
                    poolKey: poolKey,
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    salt: salt,
                    amount0: amount0,
                    amount1: amount1
                })
            )
        });

        bytes memory result = IPoolManager(v4PoolManager).unlock(abi.encode(cbData));
        (uint128 liquidity, uint256 used0, uint256 used1) = abi.decode(result, (uint128, uint256, uint256));

        // A deploy that priced out to zero liquidity moved nothing: it consumed no escrow and created no
        // position. Reject it rather than recording a position that holds nothing.
        if (liquidity == 0) revert ZeroLiquidityDeploy();

        // Store position
        _polPositions[instance] = POLPosition({
            poolKey: poolKey, tickLower: tickLower, tickUpper: tickUpper, salt: salt, liquidity: liquidity
        });
        // Enumerate each instance once; one re-deploying after a full exit is already listed.
        if (!_polInstanceListed[instance]) {
            _polInstanceListed[instance] = true;
            polInstances.push(instance);
        }

        emit POLPositionDeployed(instance, liquidity, salt);

        // Refund escrow the position did not consume back to the caller, so nothing the caller sent is
        // left in the shared balance (and, conversely, the shared balance never subsidised the position).
        _refundUnusedEscrow(currency0, amount0, used0);
        _refundUnusedEscrow(currency1, amount1, used1);
    }

    /// @dev Returns `provided - used` of `currency` to the caller; a no-op when the escrow was consumed.
    function _refundUnusedEscrow(Currency currency, uint256 provided, uint256 used) internal {
        if (provided <= used) return;
        uint256 refund;
        unchecked {
            refund = provided - used;
        }
        if (currency.isAddressZero()) {
            SafeTransferLib.safeTransferETH(msg.sender, refund);
        } else {
            SafeTransferLib.safeTransfer(Currency.unwrap(currency), msg.sender, refund);
        }
    }

    /// @notice Permissionless fee collection for a protocol-owned POL position.
    // slither-disable-next-line reentrancy-benign,reentrancy-events
    function claimPOLFees(address instance) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        POLPosition storage pos = _polPositions[instance];
        if (pos.liquidity == 0) revert NoPOLPosition();

        CollectFeesCallbackData memory feeParams = CollectFeesCallbackData({
            poolKey: pos.poolKey, tickLower: pos.tickLower, tickUpper: pos.tickUpper, salt: pos.salt
        });

        CallbackData memory cbData =
            CallbackData({ operation: CallbackOperation.COLLECT_FEES, data: abi.encode(feeParams) });

        bytes memory result = IPoolManager(v4PoolManager).unlock(abi.encode(cbData));
        BalanceDelta delta = abi.decode(result, (BalanceDelta));

        amount0 = delta.amount0() > 0 ? uint256(int256(delta.amount0())) : 0;
        amount1 = delta.amount1() > 0 ? uint256(int256(delta.amount1())) : 0;

        totalPOLFeesCollected += amount0 + amount1;

        emit POLFeesCollected(instance, amount0, amount1);
    }

    /// @notice Owner-only exit: burns `liquidity` from `instance`'s position and takes the principal, plus
    ///         fees accrued on the burnt share, to this contract.
    /// @dev Reverts `InvalidLiquidityAmount` for zero or more than the tracked liquidity. A partial
    ///      withdrawal leaves the rest readable through {getPolPosition}. Emits {POLPositionWithdrawn}.
    // slither-disable-next-line reentrancy-benign,reentrancy-events
    function withdrawPOL(address instance, uint128 liquidity)
        external
        onlyOwner
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        POLPosition storage pos = _polPositions[instance];
        if (pos.liquidity == 0) revert NoPOLPosition();
        if (liquidity == 0 || liquidity > pos.liquidity) revert InvalidLiquidityAmount();

        CallbackData memory cbData = CallbackData({
            operation: CallbackOperation.WITHDRAW_POL,
            data: abi.encode(
                WithdrawPOLCallbackData({
                    poolKey: pos.poolKey,
                    tickLower: pos.tickLower,
                    tickUpper: pos.tickUpper,
                    salt: pos.salt,
                    liquidity: liquidity
                })
            )
        });

        // Reduce the tracked position before the external call (the callback never reads it).
        unchecked {
            pos.liquidity -= liquidity;
        }

        bytes memory result = IPoolManager(v4PoolManager).unlock(abi.encode(cbData));
        BalanceDelta delta = abi.decode(result, (BalanceDelta));

        amount0 = delta.amount0() > 0 ? uint256(int256(delta.amount0())) : 0;
        amount1 = delta.amount1() > 0 ? uint256(int256(delta.amount1())) : 0;

        emit POLPositionWithdrawn(instance, liquidity, amount0, amount1);
    }

    // ============ V4 Callback ============

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != v4PoolManager) revert Unauthorized();

        CallbackData memory cbData = abi.decode(data, (CallbackData));

        if (cbData.operation == CallbackOperation.DEPLOY_POL) {
            return _handleDeployPOL(cbData.data);
        } else if (cbData.operation == CallbackOperation.WITHDRAW_POL) {
            return _handleWithdrawPOL(cbData.data);
        } else {
            return _handleCollectFees(cbData.data);
        }
    }

    // slither-disable-next-line unused-return
    function _handleDeployPOL(bytes memory data) internal returns (bytes memory) {
        DeployPOLCallbackData memory params = abi.decode(data, (DeployPOLCallbackData));

        PoolId poolId = params.poolKey.toId();
        (uint160 sqrtPriceX96,,,) = IPoolManager(v4PoolManager).getSlot0(poolId);
        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(params.tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(params.tickUpper);

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, params.amount0, params.amount1
        );

        IPoolManager.ModifyLiquidityParams memory modifyParams = IPoolManager.ModifyLiquidityParams({
            tickLower: params.tickLower,
            tickUpper: params.tickUpper,
            liquidityDelta: int256(uint256(liquidity)),
            salt: params.salt
        });

        (BalanceDelta delta,) = IPoolManager(v4PoolManager).modifyLiquidity(params.poolKey, modifyParams, "");
        _settleDelta(params.poolKey, delta);

        // Report the amounts the position actually pulled (negative deltas are debts we settled) so
        // `receivePOL` can refund any unconsumed escrow to the caller.
        int128 d0 = delta.amount0();
        int128 d1 = delta.amount1();
        uint256 used0 = d0 < 0 ? uint256(uint128(-d0)) : 0;
        uint256 used1 = d1 < 0 ? uint256(uint128(-d1)) : 0;

        return abi.encode(liquidity, used0, used1);
    }

    // slither-disable-next-line unused-return
    function _handleWithdrawPOL(bytes memory data) internal returns (bytes memory) {
        WithdrawPOLCallbackData memory params = abi.decode(data, (WithdrawPOLCallbackData));

        IPoolManager.ModifyLiquidityParams memory modifyParams = IPoolManager.ModifyLiquidityParams({
            tickLower: params.tickLower,
            tickUpper: params.tickUpper,
            liquidityDelta: -int256(uint256(params.liquidity)),
            salt: params.salt
        });

        (BalanceDelta delta,) = IPoolManager(v4PoolManager).modifyLiquidity(params.poolKey, modifyParams, "");
        _settleDelta(params.poolKey, delta);

        return abi.encode(delta);
    }

    // slither-disable-next-line unused-return
    function _handleCollectFees(bytes memory data) internal returns (bytes memory) {
        CollectFeesCallbackData memory params = abi.decode(data, (CollectFeesCallbackData));

        IPoolManager.ModifyLiquidityParams memory modifyParams = IPoolManager.ModifyLiquidityParams({
            tickLower: params.tickLower, tickUpper: params.tickUpper, liquidityDelta: 0, salt: params.salt
        });

        (BalanceDelta delta,) = IPoolManager(v4PoolManager).modifyLiquidity(params.poolKey, modifyParams, "");
        _settleDelta(params.poolKey, delta);

        return abi.encode(delta);
    }

    function _settleDelta(PoolKey memory poolKey, BalanceDelta delta) internal {
        IPoolManager pm = IPoolManager(v4PoolManager);
        int128 delta0 = delta.amount0();
        int128 delta1 = delta.amount1();

        if (delta0 < 0) {
            poolKey.currency0.settle(pm, address(this), uint128(-delta0), false);
        } else if (delta0 > 0) {
            poolKey.currency0.take(pm, address(this), uint128(delta0), false);
        }
        if (delta1 < 0) {
            poolKey.currency1.settle(pm, address(this), uint128(-delta1), false);
        } else if (delta1 > 0) {
            poolKey.currency1.take(pm, address(this), uint128(delta1), false);
        }
    }

    // ============ Owner Sweeps ============

    function withdrawETH(address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert InvalidRecipient();
        if (amount > address(this).balance) revert InsufficientBalance();
        SafeTransferLib.safeTransferETH(to, amount);
        emit ETHWithdrawn(to, amount);
    }

    function withdrawERC20(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert InvalidRecipient();
        SafeTransferLib.safeTransfer(token, to, amount);
        emit ERC20Withdrawn(token, to, amount);
    }

    // ============ Views ============

    function getPolPosition(address instance)
        external
        view
        returns (int24 tickLower, int24 tickUpper, bytes32 salt, uint128 liquidity)
    {
        POLPosition storage pos = _polPositions[instance];
        return (pos.tickLower, pos.tickUpper, pos.salt, pos.liquidity);
    }

    function polInstanceCount() external view returns (uint256) {
        return polInstances.length;
    }

    function getBalance() external view returns (uint256) {
        return address(this).balance;
    }
}
