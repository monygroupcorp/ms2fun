// src/factories/erc404/ERC404StakingModule.sol
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IComponentModule } from "../../interfaces/IComponentModule.sol";
import { Ownable } from "solady/auth/Ownable.sol";

interface IMasterRegistryMin {
    function isRegisteredInstance(address instance) external view returns (bool);
}

/**
 * @title ERC404StakingModule
 * @notice Factory-scoped singleton accounting backend for ERC404 staking, keyed by instance address.
 * @dev Note:
 *      - Holds no ETH or tokens; custody stays in the instance, which pays what this module computes.
 *      - Every caller acts only on its own namespace (`msg.sender` is the instance). Entry paths
 *        require a MasterRegistry-registered instance; exit paths do not, so a de-listed instance's
 *        stakers can always leave and claim.
 *      - Synthetix `StakingRewards` accounting: fees stream over {rewardsDuration}, so a staker present
 *        for one block earns one block's `rewardRate`, which defeats the fee-post sandwich.
 */
contract ERC404StakingModule is IComponentModule, Ownable {
    error NotRegisteredInstance();
    error InvalidAddress();
    error AlreadyEnabled();
    error StakingNotEnabled();
    error AmountMustBePositive();
    error InsufficientStakedBalance();
    error NoStakedBalance();
    error NoPendingRewards();

    IMasterRegistryMin public immutable masterRegistry;

    // Per-instance state (all mappings keyed by instance address)
    mapping(address => bool) public stakingEnabled;
    mapping(address => mapping(address => uint256)) public stakedBalance; // instance => user => amount
    mapping(address => uint256) public totalStaked; // instance => total

    // rewardPerToken accounting
    mapping(address => uint256) public rewardPerTokenStored; // instance => cumulative ETH per token, 1e18
    mapping(address => mapping(address => uint256)) public rewardPerTokenPaid; // instance => user => checkpoint
    mapping(address => mapping(address => uint256)) public rewardsAccrued; // instance => user => unclaimed ETH

    // Synthetix streaming state: fees stream over a fixed window rather than a lump.
    /// @notice Fixed streaming window for staking rewards, Synthetix's default period. A constant, so
    ///         no creator can shorten it and reopen the flash-stake sandwich.
    uint256 public constant rewardsDuration = 7 days;
    mapping(address => uint256) public rewardRate; // instance => reward wei streamed per second
    mapping(address => uint256) public periodFinish; // instance => timestamp the current stream ends
    mapping(address => uint256) public lastUpdateTime; // instance => last accrual checkpoint timestamp

    // Wei a stream scheduled while `totalStaked == 0`, which no staker can accrue. Released to the
    // instance exactly once by `settleAndReleaseLeak`; the only streamed ETH known to be un-owed.
    mapping(address => uint256) public streamLeak; // instance => cumulative un-accruable wei, pending release

    // IComponentModule self-description (wizard metadata; owner-managed)
    string private _metadataURI;

    event StakingEnabled(address indexed instance);
    event Staked(address indexed instance, address indexed user, uint256 amount, uint256 newTotal);
    event Unstaked(address indexed instance, address indexed user, uint256 amount, uint256 newTotal);
    event FeesReceived(address indexed instance, uint256 delta, uint256 newCumulative);
    event RewardsClaimed(address indexed instance, address indexed user, uint256 amount);
    event StreamLeakReleased(address indexed instance, uint256 amount);

    modifier onlyRegisteredInstance() {
        if (!masterRegistry.isRegisteredInstance(msg.sender)) revert NotRegisteredInstance();
        _;
    }

    constructor(address _masterRegistry) {
        if (_masterRegistry == address(0)) revert InvalidAddress();
        masterRegistry = IMasterRegistryMin(_masterRegistry);
        _initializeOwner(msg.sender);
    }

    // ── Streaming views (Synthetix) ───────────────────────────────────────────

    /// @notice Last timestamp at which rewards still accrue for `instance` (min of now and periodFinish).
    function lastTimeRewardApplicable(address instance) public view returns (uint256) {
        uint256 pf = periodFinish[instance];
        return block.timestamp < pf ? block.timestamp : pf;
    }

    /// @notice Live cumulative ETH-per-staked-token for `instance`, including accrual since the last
    ///         checkpoint. Returns the stored value when nothing is staked (no accrual with 0 divisor).
    function rewardPerToken(address instance) public view returns (uint256) {
        uint256 total = totalStaked[instance];
        if (total == 0) return rewardPerTokenStored[instance];
        uint256 elapsed = lastTimeRewardApplicable(instance) - lastUpdateTime[instance];
        return rewardPerTokenStored[instance] + (elapsed * rewardRate[instance] * 1e18) / total; // round down
    }

    // ── Internal helpers ─────────────────────────────────────────────────────

    function _earned(address instance, address user) private view returns (uint256) {
        uint256 staked = stakedBalance[instance][user];
        uint256 rpt = rewardPerToken(instance); // live rate: includes streamed accrual since last checkpoint
        uint256 paid = rewardPerTokenPaid[instance][user];
        return rewardsAccrued[instance][user] + (staked * (rpt - paid)) / 1e18; // round down: favors pool
    }

    /// @dev Global + per-user reward checkpoint (Synthetix `updateReward`). Settles the streamed
    ///      `rewardPerTokenStored`/`lastUpdateTime` to now, then freezes `user`'s entitlement at the
    ///      new rate before their balance changes. Pass `address(0)` to settle only the global stream.
    function _updateReward(address instance, address user) private {
        // With nothing staked, the wei scheduled since `lastUpdateTime` accrues to no one: record it as
        // leak before the checkpoint jumps past it.
        if (totalStaked[instance] == 0) {
            uint256 applicable = lastTimeRewardApplicable(instance);
            uint256 last = lastUpdateTime[instance];
            if (applicable > last) {
                streamLeak[instance] += (applicable - last) * rewardRate[instance];
            }
        }
        rewardPerTokenStored[instance] = rewardPerToken(instance);
        lastUpdateTime[instance] = lastTimeRewardApplicable(instance);
        if (user != address(0)) {
            rewardsAccrued[instance][user] = _earned(instance, user);
            rewardPerTokenPaid[instance][user] = rewardPerTokenStored[instance];
        }
    }

    // ── Write functions (instance-only) ──────────────────────────────────────

    /// @notice Enable staking for the calling instance. Irreversible.
    function enableStaking() external onlyRegisteredInstance {
        if (stakingEnabled[msg.sender]) revert AlreadyEnabled();
        stakingEnabled[msg.sender] = true;
        emit StakingEnabled(msg.sender);
    }

    /// @notice Record that `user` has staked `amount` tokens (tokens already in instance)
    function recordStake(address user, uint256 amount) external onlyRegisteredInstance {
        if (!stakingEnabled[msg.sender]) revert StakingNotEnabled();
        if (amount == 0) revert AmountMustBePositive();

        address instance = msg.sender;

        // Checkpoint: settle the stream + freeze user's entitlement before changing their balance
        _updateReward(instance, user);

        // Record the new balance
        stakedBalance[instance][user] += amount;
        totalStaked[instance] += amount;

        emit Staked(instance, user, amount, totalStaked[instance]);
    }

    /// @notice Record that `user` has unstaked `amount` tokens. Returns the reward the caller (instance)
    ///         MUST pay `user` in ETH.
    /// @dev Note: An exit path, so not registry-gated: a de-listing must not confiscate stakers' principal
    ///      and accrued ETH.
    function recordUnstake(address user, uint256 amount) external returns (uint256 rewardAmount) {
        if (!stakingEnabled[msg.sender]) revert StakingNotEnabled();
        if (amount == 0) revert AmountMustBePositive();
        if (stakedBalance[msg.sender][user] < amount) revert InsufficientStakedBalance();

        address instance = msg.sender;

        // Checkpoint (settle stream + user) before changing balance
        _updateReward(instance, user);

        // Auto-claim
        rewardAmount = rewardsAccrued[instance][user];
        if (rewardAmount > 0) {
            rewardsAccrued[instance][user] = 0;
            emit RewardsClaimed(instance, user, rewardAmount);
        }

        stakedBalance[instance][user] -= amount;
        totalStaked[instance] -= amount;

        emit Unstaked(instance, user, amount, totalStaked[instance]);
    }

    /// @notice Record that `delta` ETH reached the instance and stream it, with any unfinished
    ///         window's leftover, over {rewardsDuration}.
    /// @dev Note: With nothing staked no stream starts and `delta` stays unowed in the instance, which
    ///      likewise books its `stakingReserve` only while `totalStaked > 0`.
    function recordFeesReceived(uint256 delta) external onlyRegisteredInstance {
        if (!stakingEnabled[msg.sender]) revert StakingNotEnabled();
        address instance = msg.sender;

        // Settle streamed accrual up to now at the current rate before repricing the window.
        _updateReward(instance, address(0));

        if (totalStaked[instance] > 0) {
            uint256 leftover = block.timestamp < periodFinish[instance]
                ? (periodFinish[instance] - block.timestamp) * rewardRate[instance]
                : 0;
            rewardRate[instance] = (delta + leftover) / rewardsDuration; // round down
            lastUpdateTime[instance] = block.timestamp;
            periodFinish[instance] = block.timestamp + rewardsDuration;
        }
        emit FeesReceived(instance, delta, rewardPerTokenStored[instance]);
    }

    /// @notice Compute and record a claim for `user`. Returns the ETH the caller (instance) MUST pay.
    /// @dev Note: An exit path, so not registry-gated; a de-listed instance's stakers can still claim.
    function computeClaim(address user) external returns (uint256 rewardAmount) {
        address instance = msg.sender;
        if (!stakingEnabled[instance]) revert StakingNotEnabled();
        if (stakedBalance[instance][user] == 0) revert NoStakedBalance();

        // Settle stream + user checkpoint, then pay out the freshly-accrued total.
        _updateReward(instance, user);

        rewardAmount = rewardsAccrued[instance][user];
        if (rewardAmount == 0) revert NoPendingRewards();

        rewardsAccrued[instance][user] = 0;

        emit RewardsClaimed(instance, user, rewardAmount);
    }

    /// @notice Checkpoints the caller's stream, returns its `totalStaked` and releases its {streamLeak},
    ///         zeroing it so each wei is released once. Emits {StreamLeakReleased}.
    /// @dev Note: Not registry-gated, so a de-listing cannot strand the owner's un-owed ETH. Both reads
    ///      in one call keep the instance under the EIP-170 ceiling.
    function settleAndReleaseLeak() external returns (uint256 totalStaked_, uint256 leaked) {
        if (!stakingEnabled[msg.sender]) revert StakingNotEnabled();
        address instance = msg.sender;
        _updateReward(instance, address(0)); // fold any leak accrued up to now into streamLeak
        totalStaked_ = totalStaked[instance];
        leaked = streamLeak[instance];
        if (leaked != 0) {
            streamLeak[instance] = 0;
            emit StreamLeakReleased(instance, leaked);
        }
    }

    // ── View functions (public) ───────────────────────────────────────────────

    /// @notice The `leaked` that {settleAndReleaseLeak} would return for `instance` now.
    function pendingStreamLeak(address instance) external view returns (uint256 leaked) {
        leaked = streamLeak[instance];
        if (totalStaked[instance] == 0) {
            uint256 applicable = lastTimeRewardApplicable(instance);
            uint256 last = lastUpdateTime[instance];
            if (applicable > last) leaked += (applicable - last) * rewardRate[instance];
        }
    }

    /// @notice Estimate pending rewards for a user without changing state
    function calculatePendingRewards(address instance, address user) external view returns (uint256) {
        if (!stakingEnabled[instance]) return 0;
        if (stakedBalance[instance][user] == 0) return 0;
        return _earned(instance, user);
    }

    /// @notice Get all staking stats for an instance+user pair
    function getStakingInfo(address instance, address user)
        external
        view
        returns (
            bool enabled,
            uint256 userStaked,
            uint256 globalTotalStaked,
            uint256 userProportion, // basis points
            uint256 pendingRewards
        )
    {
        enabled = stakingEnabled[instance];
        userStaked = stakedBalance[instance][user];
        globalTotalStaked = totalStaked[instance];
        userProportion = globalTotalStaked > 0
            ? (userStaked * 10000) / globalTotalStaked  // round down: view-only, no value transfer
            : 0;
        pendingRewards = _earned(instance, user);
    }

    // ── IComponentModule self-description (wizard) ──────────────────────────────

    function metadataURI() external view override returns (string memory) {
        return _metadataURI;
    }

    function setMetadataURI(string calldata uri) external override onlyOwner {
        _metadataURI = uri;
        emit MetadataURIUpdated(uri);
    }
}
