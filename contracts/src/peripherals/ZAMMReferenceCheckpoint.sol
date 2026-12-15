// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev The ZAMM pool getter the checkpoint reads; V0 and V1 return the same seven words.
interface IZAMMPools {
    function pools(uint256 poolId)
        external
        view
        returns (
            uint112 reserve0,
            uint112 reserve1,
            uint32 blockTimestampLast,
            uint256 price0CumulativeLast,
            uint256 price1CumulativeLast,
            uint256 kLast,
            uint256 supply
        );
}

/// @dev A ZAMM pool key, as ZAMM hashes it into a pool id.
struct ZAMMPoolKey {
    uint256 id0;
    uint256 id1;
    address token0;
    address token1;
    uint256 feeOrHook;
}

/// @title ZAMMReferenceCheckpoint
/// @notice Keeps past values of one ZAMM pool's price accumulator, which ZAMM itself does not, so a
/// TWAP can be read from it.
///
/// @dev Note:
/// - Permissionless. {checkpoint} records at most one observation per `PERIOD`, so frequent calls
///   cannot push history out; the oldest retained observation is at least `MAX_WINDOW` old.
/// - Recording mid-block, even in a manipulated block, is safe: ZAMM accrues pre-swap reserves and
///   stamps the block at its first swap, so a price enters the average only for the time it stood.
/// - Only the ETH-per-token accumulator is kept. Values are UQ112x112 times seconds and wrap as in
///   ZAMM; differences are taken unchecked.
/// - Deployed only by {ZAMMReferenceCheckpointFactory}, which proves the pool pairs ETH with `token`.
contract ZAMMReferenceCheckpoint {
    error NoObservationOldEnough(uint32 window);
    error WindowTooLong(uint32 window, uint32 maximum);

    event Checkpointed(uint32 timestamp, uint256 cumulative);

    /// @dev Minimum spacing between two recorded observations, in seconds.
    uint32 public constant PERIOD = 300;
    /// @dev Number of observations retained.
    uint256 public constant CAPACITY = 24;
    /// @dev Longest window this checkpoint can always serve once it has been running that long.
    uint32 public constant MAX_WINDOW = uint32(PERIOD * (CAPACITY - 1));

    /// @dev The ZAMM deployment holding the pool.
    address public immutable zamm;
    /// @dev ZAMM's id for the pool: `keccak256(abi.encode(poolKey))`.
    uint256 public immutable poolId;
    /// @dev The ERC-20 this checkpoint prices in ETH.
    address public immutable token;
    /// @dev True when ETH is the pool's token0.
    bool public immutable ethIsToken0;

    struct Observation {
        uint32 timestamp;
        uint256 cumulative;
    }

    Observation[CAPACITY] internal _observations;
    /// @dev Number of observations recorded, capped at `CAPACITY`.
    uint256 public count;
    /// @dev Slot of the newest observation.
    uint256 internal _newest;

    constructor(address _zamm, uint256 _poolId, address _token, bool _ethIsToken0) {
        zamm = _zamm;
        poolId = _poolId;
        token = _token;
        ethIsToken0 = _ethIsToken0;
        _record(uint32(block.timestamp));
    }

    /// @dev Records the pool's accumulator now unless the newest observation is under `PERIOD` old.
    ///      Returns whether it recorded; a call too soon is a no-op, never a revert.
    ///      Emits a {Checkpointed} event when it records.
    function checkpoint() external returns (bool recorded) {
        uint32 now32 = uint32(block.timestamp);
        unchecked {
            if (now32 - _observations[_newest].timestamp < PERIOD) return false;
        }
        _record(now32);
        return true;
    }

    /// @dev Returns the ETH-per-token accumulator now, extended past the pool's last update with its
    ///      current reserves exactly as ZAMM would accrue them, and the current timestamp.
    function currentCumulative() public view returns (uint256 cumulative, uint32 timestamp) {
        (uint112 reserve0, uint112 reserve1, uint32 last, uint256 price0Cumulative, uint256 price1Cumulative,,) =
            IZAMMPools(zamm).pools(poolId);
        timestamp = uint32(block.timestamp);
        cumulative = ethIsToken0 ? price1Cumulative : price0Cumulative;
        unchecked {
            uint32 elapsed = timestamp - last;
            if (elapsed > 0 && reserve0 != 0 && reserve1 != 0) {
                uint256 priceX112 =
                    ethIsToken0 ? (uint256(reserve0) << 112) / reserve1 : (uint256(reserve1) << 112) / reserve0;
                cumulative += priceX112 * elapsed;
            }
        }
    }

    /// @dev Returns the newest observation at least `window` seconds old. Reverts {WindowTooLong} above
    ///      `MAX_WINDOW`, {NoObservationOldEnough} when none is.
    function observationAtLeast(uint32 window) external view returns (uint256 cumulative, uint32 timestamp) {
        if (window > MAX_WINDOW) revert WindowTooLong(window, MAX_WINDOW);
        uint32 now32 = uint32(block.timestamp);
        uint256 n = count;
        // Ring slot of the oldest observation; logical index i maps to slot (oldest + i) % CAPACITY,
        // and timestamps increase with i.
        uint256 oldest = n < CAPACITY ? 0 : (_newest + 1) % CAPACITY;
        unchecked {
            Observation storage first = _observations[oldest];
            if (now32 - first.timestamp < window) revert NoObservationOldEnough(window);
            // Largest i whose observation is old enough: the predicate holds for a prefix.
            uint256 lo = 0;
            uint256 hi = n - 1;
            while (lo < hi) {
                uint256 mid = (lo + hi + 1) / 2;
                if (now32 - _observations[(oldest + mid) % CAPACITY].timestamp >= window) lo = mid;
                else hi = mid - 1;
            }
            Observation storage o = _observations[(oldest + lo) % CAPACITY];
            return (o.cumulative, o.timestamp);
        }
    }

    function _record(uint32 now32) private {
        (uint256 cumulative,) = currentCumulative();
        uint256 slot = count == 0 ? 0 : (_newest + 1) % CAPACITY;
        _observations[slot] = Observation({ timestamp: now32, cumulative: cumulative });
        _newest = slot;
        if (count < CAPACITY) ++count;
        emit Checkpointed(now32, cumulative);
    }
}

/// @title ZAMMReferenceCheckpointFactory
/// @notice Deploys one {ZAMMReferenceCheckpoint} per ZAMM pool; the alignment registry checks a ZAMM
/// reference's origin against it.
///
/// @dev Note:
/// - Permissionless. Accepts a pool only on a known ZAMM deployment, with ETH (native or WETH) on one
///   side and the token, as its ERC-20 or its Coins ledger entry, on the other.
/// - It proves the pair, not the depth: whether a pool is deep enough to price is the pinning owner's call.
contract ZAMMReferenceCheckpointFactory {
    error UnknownZAMM();
    error NotAnEthPair();
    error PoolEmpty();

    event CheckpointCreated(address indexed zamm, uint256 indexed poolId, address indexed token, address checkpoint);

    /// @dev Canonical WETH, accepted as the ETH side of an ERC-20-keyed pool.
    address public immutable weth;
    /// @dev The ERC-6909 Coins ledger whose entries are keyed by their ERC-20's address; `address(0)` = none.
    address public immutable coins;
    /// @dev The original ZAMM deployment; `address(0)` = not on this network.
    address public immutable zammV0;
    /// @dev The current ZAMM deployment; `address(0)` = not on this network.
    address public immutable zammV1;

    /// @dev Whether this factory deployed `checkpoint`.
    mapping(address checkpoint => bool) public isCheckpoint;
    /// @dev The checkpoint for a pool, or `address(0)`.
    mapping(address zamm => mapping(uint256 poolId => address)) public checkpointOf;

    constructor(address _weth, address _coins, address _zammV0, address _zammV1) {
        weth = _weth;
        coins = _coins;
        zammV0 = _zammV0;
        zammV1 = _zammV1;
    }

    /// @dev Returns the checkpoint for `key` on `zamm`, deploying it on first call. Reverts {UnknownZAMM},
    ///      {NotAnEthPair} or {PoolEmpty}. Emits a {CheckpointCreated} event on deployment.
    function create(address zamm, ZAMMPoolKey calldata key) external returns (address checkpoint) {
        if (zamm == address(0) || (zamm != zammV0 && zamm != zammV1)) revert UnknownZAMM();
        uint256 poolId = uint256(keccak256(abi.encode(key)));
        checkpoint = checkpointOf[zamm][poolId];
        if (checkpoint != address(0)) return checkpoint;

        bool ethIsToken0;
        address token;
        if (_isEth(key.token0, key.id0)) {
            ethIsToken0 = true;
            token = _tokenOf(key.token1, key.id1);
        } else if (_isEth(key.token1, key.id1)) {
            token = _tokenOf(key.token0, key.id0);
        }
        if (token == address(0)) revert NotAnEthPair();

        (uint112 reserve0, uint112 reserve1,,,,,) = IZAMMPools(zamm).pools(poolId);
        if (reserve0 == 0 || reserve1 == 0) revert PoolEmpty();

        checkpoint = address(
            new ZAMMReferenceCheckpoint{ salt: keccak256(abi.encode(zamm, poolId)) }(zamm, poolId, token, ethIsToken0)
        );
        isCheckpoint[checkpoint] = true;
        checkpointOf[zamm][poolId] = checkpoint;
        emit CheckpointCreated(zamm, poolId, token, checkpoint);
    }

    function _isEth(address t, uint256 id) private view returns (bool) {
        return id == 0 && (t == address(0) || t == weth);
    }

    /// @dev The ERC-20 a pool side holds, or `address(0)` if it is ETH or not a recognised token key.
    function _tokenOf(address t, uint256 id) private view returns (address) {
        if (id == 0) return (t == address(0) || t == weth) ? address(0) : t;
        if (t != coins || t == address(0) || id > type(uint160).max) return address(0);
        return address(uint160(id));
    }
}
