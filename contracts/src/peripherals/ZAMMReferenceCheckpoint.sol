// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The ZAMM pool getter the checkpoint reads. Both deployments (V0 and V1) store the same
///         `Pool` struct, so its public getter returns the same seven words on each.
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

/// @notice A ZAMM pool key, as ZAMM hashes it into a pool id.
struct ZAMMPoolKey {
    uint256 id0;
    uint256 id1;
    address token0;
    address token1;
    uint256 feeOrHook;
}

/**
 * @title ZAMMReferenceCheckpoint
 * @notice Remembers past values of one ZAMM pool's price accumulator so a time-weighted average price
 *         can be read from it. ZAMM keeps Uniswap-V2-style cumulative prices but, unlike Uniswap V3,
 *         no history: a TWAP needs the accumulator as it stood at least a window ago, and this
 *         contract is where that value is kept.
 * @dev Permissionless. Anyone may call {checkpoint}; it records at most one observation per `PERIOD`,
 *      so calling it often cannot push old observations out faster than one per `PERIOD`. With
 *      `CAPACITY` slots the oldest retained observation is always at least `MAX_WINDOW` older than the
 *      newest, which is why a reference window may not exceed `MAX_WINDOW`.
 *
 *      Recording at any moment is safe, including in the middle of a manipulated block. The value
 *      recorded is the accumulator extended to now with the pool's current reserves, and ZAMM accrues
 *      the pre-swap reserves and stamps the block at its first swap of a block. A swap in this block
 *      therefore adds nothing to the extension, and a price only enters the average for the time it
 *      actually stood in the pool.
 *
 *      Only the accumulator that prices the token in ETH is kept: `price1CumulativeLast` when ETH is
 *      token0 (reserve0 / reserve1), `price0CumulativeLast` when ETH is token1. Values are UQ112x112
 *      times seconds and wrap on overflow, as in ZAMM; differences are taken unchecked.
 *
 *      Deployed only by {ZAMMReferenceCheckpointFactory}, which proves the pool pairs ETH with `token`.
 */
contract ZAMMReferenceCheckpoint {
    error NoObservationOldEnough(uint32 window);
    error WindowTooLong(uint32 window, uint32 maximum);

    event Checkpointed(uint32 timestamp, uint256 cumulative);

    /// @notice Minimum spacing between two recorded observations.
    uint32 public constant PERIOD = 300;
    /// @notice Number of observations retained.
    uint256 public constant CAPACITY = 24;
    /// @notice Longest window this checkpoint can always serve once it has been running that long.
    uint32 public constant MAX_WINDOW = uint32(PERIOD * (CAPACITY - 1));

    /// @notice The ZAMM deployment holding the pool.
    address public immutable zamm;
    /// @notice ZAMM's id for the pool: `keccak256(abi.encode(poolKey))`.
    uint256 public immutable poolId;
    /// @notice The ERC-20 this checkpoint prices in ETH.
    address public immutable token;
    /// @notice True when ETH is the pool's token0.
    bool public immutable ethIsToken0;

    struct Observation {
        uint32 timestamp;
        uint256 cumulative;
    }

    Observation[CAPACITY] internal _observations;
    /// @notice Number of observations recorded, capped at `CAPACITY`.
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

    /// @notice Record the pool's accumulator now, unless the newest observation is under `PERIOD` old.
    /// @return recorded True when an observation was written. A call too soon is a no-op, never a revert,
    ///         so keepers and integrators can call it unconditionally.
    function checkpoint() external returns (bool recorded) {
        uint32 now32 = uint32(block.timestamp);
        unchecked {
            if (now32 - _observations[_newest].timestamp < PERIOD) return false;
        }
        _record(now32);
        return true;
    }

    /// @notice The ETH-per-token accumulator as it stands now, extended past the pool's last update with
    ///         its current reserves exactly as ZAMM would accrue them at its next update.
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

    /// @notice The newest observation at least `window` seconds old.
    /// @dev Reverts `NoObservationOldEnough` when none is. The average read against it spans between
    ///      `window` seconds and `window` plus the gap to the next observation.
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

/**
 * @title ZAMMReferenceCheckpointFactory
 * @notice Deploys one {ZAMMReferenceCheckpoint} per ZAMM pool and is the origin the alignment registry
 *         checks a ZAMM reference against, as it checks the canonical Uniswap V3 factory for a V3 one.
 * @dev Permissionless. It accepts a pool only on a ZAMM deployment it was built with, and only when one
 *      side is ETH (native, or WETH as an ERC-20) and the other is the priced token, held either as its
 *      own ERC-20 (id 0) or as an entry in the Coins ledger whose id is the token's address. It proves
 *      the pair, not the depth: whether a pool is deep enough to be a price is the pinning owner's call.
 */
contract ZAMMReferenceCheckpointFactory {
    error UnknownZAMM();
    error NotAnEthPair();
    error PoolEmpty();

    event CheckpointCreated(address indexed zamm, uint256 indexed poolId, address indexed token, address checkpoint);

    /// @notice Canonical WETH, accepted as the ETH side of an ERC-20-keyed pool.
    address public immutable weth;
    /// @notice The ERC-6909 Coins ledger whose entries are keyed by their ERC-20's address; `address(0)` = none.
    address public immutable coins;
    /// @notice The original ZAMM deployment; `address(0)` = not on this network.
    address public immutable zammV0;
    /// @notice The current ZAMM deployment; `address(0)` = not on this network.
    address public immutable zammV1;

    /// @notice Whether this factory deployed `checkpoint`.
    mapping(address checkpoint => bool) public isCheckpoint;
    /// @notice The checkpoint for a pool, or `address(0)`.
    mapping(address zamm => mapping(uint256 poolId => address)) public checkpointOf;

    constructor(address _weth, address _coins, address _zammV0, address _zammV1) {
        weth = _weth;
        coins = _coins;
        zammV0 = _zammV0;
        zammV1 = _zammV1;
    }

    /// @notice Return the checkpoint for `key` on `zamm`, deploying it on first call.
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
