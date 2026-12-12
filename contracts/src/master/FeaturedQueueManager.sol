// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { SafeOwnableUUPS } from "../shared/SafeOwnableUUPS.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { IMasterRegistry } from "./interfaces/IMasterRegistry.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SmartTransferLib } from "../libraries/SmartTransferLib.sol";

/// @title FeaturedQueueManager
/// @notice Competitive featured placement for the protocol landing page.
///
/// @dev Note:
/// - Three separate payments: {rentFeatured} buys time plus rank, {boostRank} adds rank, and
///   {renewDuration} adds time. Anyone may boost or renew an active slot. No refunds on being outranked.
/// - Every payment forwards whole to `protocolTreasury`, outside the 80/19/1 alignment split:
///   placement is advertising with no alignment target to split to.
/// - Rank decays geometrically, keeping `(1 - dailyDecayRate/10000)` of the remaining rank per day,
///   computed lazily. Rank is instance-bound and carries forward, decayed, into a re-rental.
/// - A slot is visible, and occupies one of `maxFeaturedSize` seats, only while unexpired AND live in
///   the master registry.
// slither-disable-next-line missing-inheritance
contract FeaturedQueueManager is SafeOwnableUUPS, ReentrancyGuard {
    // ── Custom Errors ─────────────────────────────────────────────────────
    error InvalidAddress();
    error InstanceNotRegistered();
    error AlreadyFeatured();
    error InvalidDuration();
    error InsufficientPayment();
    error QueueFull();
    error MustSendETH();
    error SlotNotActive();
    error SlotExpired();
    error DurationTooShort();
    /// @dev A {renewDuration} increment exceeds `maxDuration`, or the resulting `expiresAt` would sit
    ///      more than `maxDuration` from now.
    error DurationTooLong();
    error InvalidBounds();
    error InvalidSize();
    error TreasuryNotSet();
    error SlotStillActive();

    // ── Data ───────────────────────────────────────────────────────────────

    struct FeaturedSlot {
        address renter;
        uint256 rankScore; // raw accumulated rank (before decay)
        uint256 lastBoostTime; // decay reference — updated on every rank write
        uint256 expiresAt; // visibility cutoff
    }

    // ── State ──────────────────────────────────────────────────────────────

    IMasterRegistry public masterRegistry;

    mapping(address => FeaturedSlot) public slots;
    address[] private _featuredList;
    mapping(address => bool) private _inList;
    mapping(address => uint256) private _featuredListIndex;

    uint256 public dailyRate = 0.001 ether; // duration cost per day
    uint256 public dailyDecayRate = 500; // geometric rank decay, bps of REMAINING rank per day (500 = 5%/day)
    uint256 public minDuration = 7 days;
    uint256 public maxDuration = 365 days;
    uint256 public maxFeaturedSize = 100;

    address public protocolTreasury;
    address public weth;

    bool private _initialized;

    // ── Events ─────────────────────────────────────────────────────────────

    event FeaturedRented(
        address indexed instance,
        address indexed renter,
        uint256 duration,
        uint256 durationCost,
        uint256 rankBoost,
        uint256 expiresAt
    );
    event RankBoosted(address indexed instance, address indexed booster, uint256 amount, uint256 newEffectiveRank);
    event DurationRenewed(
        address indexed instance,
        address indexed renewer,
        uint256 additionalDuration,
        uint256 cost,
        uint256 newExpiresAt
    );
    event ProtocolTreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event MasterRegistrySet(address indexed registry);

    // ── Constructor / Init ─────────────────────────────────────────────────

    constructor() {
        _initializeOwner(msg.sender);
    }

    function initialize(address _masterRegistry, address _owner) external {
        if (_initialized) revert AlreadyInitialized();
        if (_masterRegistry == address(0)) revert InvalidAddress();
        if (_owner == address(0)) revert InvalidAddress();

        _initialized = true;
        masterRegistry = IMasterRegistry(_masterRegistry);
        _setOwner(_owner);

        dailyRate = 0.001 ether;
        dailyDecayRate = 500; // bps of REMAINING rank per day (5%/day)
        minDuration = 7 days;
        maxDuration = 365 days;
        maxFeaturedSize = 100;
    }

    // ── Core Write Functions ───────────────────────────────────────────────

    /// @dev Features `instance` for `duration` seconds and adds `rankBoost` to its decayed rank. Requires
    ///      `msg.value >= durationCost + rankBoost`; refunds the excess. Reverts {AlreadyFeatured} while a
    ///      slot is active, {QueueFull} at capacity. Emits a {FeaturedRented} event.
    // slither-disable-next-line timestamp
    function rentFeatured(address instance, uint256 duration, uint256 rankBoost) external payable nonReentrant {
        if (protocolTreasury == address(0)) revert TreasuryNotSet();
        if (!_isInstanceRegistered(instance)) revert InstanceNotRegistered();
        if (block.timestamp < slots[instance].expiresAt) revert AlreadyFeatured();
        if (duration < minDuration || duration > maxDuration) revert InvalidDuration();

        uint256 durationCost = (dailyRate * duration) / 1 days; // round down: favors renter
        uint256 totalDue = durationCost + rankBoost;
        if (msg.value < totalDue) revert InsufficientPayment();
        if (_activeCount() >= maxFeaturedSize) revert QueueFull();

        _addToList(instance);

        // Rank is instance-bound: a re-renter inherits the project's decayed rank.
        uint256 newRank = _effectiveRank(slots[instance]) + rankBoost;

        slots[instance] = FeaturedSlot({
            renter: msg.sender,
            rankScore: newRank,
            lastBoostTime: block.timestamp,
            expiresAt: block.timestamp + duration
        });

        SafeTransferLib.safeTransferETH(protocolTreasury, totalDue);

        if (msg.value > totalDue) {
            SmartTransferLib.smartTransferETH(msg.sender, msg.value - totalDue, weth);
        }

        emit FeaturedRented(instance, msg.sender, duration, durationCost, rankBoost, slots[instance].expiresAt);
    }

    /// @dev Crystallises `instance`'s decayed rank and adds `msg.value`. Permissionless. Reverts
    ///      {SlotNotActive} for an expired slot, {InstanceNotRegistered} for a revoked instance, whose rank
    ///      no one can see. Emits a {RankBoosted} event.
    // slither-disable-next-line timestamp
    function boostRank(address instance) external payable nonReentrant {
        if (protocolTreasury == address(0)) revert TreasuryNotSet();
        if (!_isInstanceRegistered(instance)) revert InstanceNotRegistered();
        if (msg.value == 0) revert MustSendETH();
        if (block.timestamp >= slots[instance].expiresAt) revert SlotNotActive();

        uint256 newRank = _effectiveRank(slots[instance]) + msg.value;
        slots[instance].rankScore = newRank;
        slots[instance].lastBoostTime = block.timestamp;

        SafeTransferLib.safeTransferETH(protocolTreasury, msg.value);

        emit RankBoosted(instance, msg.sender, msg.value, newRank);
    }

    /// @dev Extends `instance`'s active slot by `additionalDuration` at `dailyRate`, leaving rank alone.
    ///      Permissionless; refunds the excess. Reverts {SlotExpired}, {InstanceNotRegistered}, or
    ///      {DurationTooLong}. Emits a {DurationRenewed} event.
    ///
    ///      Note: `maxDuration` caps total occupancy ahead of now, so a slot within `minDuration` of the
    ///      cap cannot be renewed; this keeps a slot from being prepaid indefinitely at today's rate.
    // slither-disable-next-line timestamp
    function renewDuration(address instance, uint256 additionalDuration) external payable nonReentrant {
        if (protocolTreasury == address(0)) revert TreasuryNotSet();
        if (!_isInstanceRegistered(instance)) revert InstanceNotRegistered();
        if (block.timestamp >= slots[instance].expiresAt) revert SlotExpired();
        if (additionalDuration < minDuration) revert DurationTooShort();
        if (additionalDuration > maxDuration) revert DurationTooLong();

        uint256 newExpiresAt = slots[instance].expiresAt + additionalDuration;
        if (newExpiresAt > block.timestamp + maxDuration) revert DurationTooLong();

        uint256 cost = (dailyRate * additionalDuration) / 1 days; // round down: favors renter
        if (msg.value < cost) revert InsufficientPayment();

        slots[instance].expiresAt = newExpiresAt;

        SafeTransferLib.safeTransferETH(protocolTreasury, cost);

        if (msg.value > cost) {
            SmartTransferLib.smartTransferETH(msg.sender, msg.value - cost, weth);
        }

        emit DurationRenewed(instance, msg.sender, additionalDuration, cost, slots[instance].expiresAt);
    }

    // ── Read Functions ─────────────────────────────────────────────────────

    /// @dev Returns up to `limit` visible instances from `offset`, sorted by effective rank descending,
    ///      and the `total` visible count.
    // slither-disable-next-line timestamp
    function getFeaturedInstances(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory instances, uint256 total)
    {
        // Pass 1: count visible (unexpired AND registry-live)
        uint256 activeCount = 0;
        for (uint256 i = 0; i < _featuredList.length; i++) {
            if (_isFeaturedVisible(_featuredList[i])) activeCount++;
        }
        total = activeCount;

        if (offset >= activeCount || limit == 0) return (new address[](0), total);

        // Pass 2: collect visible addresses and their effective ranks
        address[] memory active = new address[](activeCount);
        uint256[] memory ranks = new uint256[](activeCount);
        uint256 idx = 0;
        for (uint256 i = 0; i < _featuredList.length; i++) {
            address inst = _featuredList[i];
            if (_isFeaturedVisible(inst)) {
                active[idx] = inst;
                ranks[idx] = _effectiveRank(slots[inst]);
                idx++;
            }
        }

        // Pass 3: insertion sort descending by effective rank
        for (uint256 i = 1; i < activeCount; i++) {
            address keyAddr = active[i];
            uint256 keyRank = ranks[i];
            uint256 j = i;
            while (j > 0 && ranks[j - 1] < keyRank) {
                active[j] = active[j - 1];
                ranks[j] = ranks[j - 1];
                j--;
            }
            active[j] = keyAddr;
            ranks[j] = keyRank;
        }

        // Pass 4: return paginated slice
        uint256 end = offset + limit > activeCount ? activeCount : offset + limit;
        instances = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            instances[i - offset] = active[i];
        }
    }

    /// @dev Returns `instance`'s renter, decayed rank, expiry, and whether it is unexpired.
    // slither-disable-next-line timestamp
    function getRentalInfo(address instance)
        external
        view
        returns (address renter, uint256 effectiveRank, uint256 expiresAt, bool isActive)
    {
        FeaturedSlot memory slot = slots[instance];
        return (slot.renter, _effectiveRank(slot), slot.expiresAt, block.timestamp < slot.expiresAt);
    }

    /// @dev Returns `instance`'s rank after decay.
    function getEffectiveRank(address instance) external view returns (uint256) {
        return _effectiveRank(slots[instance]);
    }

    /// @dev Returns the number of visible slots, the `total` of {getFeaturedInstances}.
    function queueLength() external view returns (uint256) {
        return _activeCount();
    }

    /// @dev Returns the cost of `duration` seconds at `dailyRate`, rounded down.
    function quoteDurationCost(uint256 duration) external view returns (uint256) {
        return (dailyRate * duration) / 1 days; // round down: favors renter
    }

    // ── Internal Helpers ───────────────────────────────────────────────────

    /// @dev Returns `slot.rankScore * (1 - dailyDecayRate/10000) ** (elapsed / 1 days)`, continuous in
    ///      elapsed seconds. A rate of 0 keeps rank; 10000 or more reads 0 after any elapsed time.
    ///
    ///      Note: The curve is cadence-independent: decaying over `a + b` equals decaying over `a`,
    ///      crystallising, then `b`, up to 1 wei of truncation per write.
    // slither-disable-next-line incorrect-equality,timestamp
    function _effectiveRank(FeaturedSlot memory slot) internal view returns (uint256) {
        if (slot.lastBoostTime == 0) return 0;
        uint256 rank = slot.rankScore;
        if (rank == 0) return 0;

        uint256 elapsed = block.timestamp - slot.lastBoostTime; // seconds, no flooring
        if (elapsed == 0) return rank;

        uint256 rate = dailyDecayRate;
        if (rate == 0) return rank;
        if (rate >= 10000) return 0;

        // Per-day retention factor in WAD, e.g. 500 bps -> 0.95e18.
        int256 dailyRetention = int256(((10000 - rate) * 1e18) / 10000);
        // Exponent in WAD days: 1 days -> 1e18, 12 hours -> 0.5e18.
        int256 exponentDays = int256((elapsed * 1e18) / 1 days);

        // powWad = exp(ln(base) * exponent); expWad saturates to 0 well before it can revert, so a
        // very long idle gap floors the rank instead of reverting the read path.
        uint256 retained = uint256(FixedPointMathLib.powWad(dailyRetention, exponentDays));
        return FixedPointMathLib.mulWad(rank, retained);
    }

    /// @dev Returns the number of visible slots, the single occupancy count `maxFeaturedSize` caps. A
    ///      registry revocation frees the seat.
    // slither-disable-next-line timestamp
    function _activeCount() internal view returns (uint256) {
        uint256 count = 0;
        for (uint256 i = 0; i < _featuredList.length; i++) {
            if (_isFeaturedVisible(_featuredList[i])) count++;
        }
        return count;
    }

    function _addToList(address instance) internal {
        if (!_inList[instance]) {
            // The caller passed the cap check, so visible < maxFeaturedSize <= list length: at least one
            // entry is invisible and gets pruned, and the list cannot grow past the cap.
            if (_featuredList.length >= maxFeaturedSize) _pruneOneInvisible();
            _featuredListIndex[instance] = _featuredList.length;
            _featuredList.push(instance);
            _inList[instance] = true;
        }
    }

    /// @dev Swap-and-pops the first expired or revoked entry out of the list.
    // slither-disable-next-line timestamp
    function _pruneOneInvisible() internal {
        uint256 len = _featuredList.length;
        for (uint256 i = 0; i < len; i++) {
            address inst = _featuredList[i];
            if (!_isFeaturedVisible(inst)) {
                address last = _featuredList[len - 1];
                _featuredList[i] = last;
                _featuredListIndex[last] = i;
                _featuredList.pop();
                _inList[inst] = false;
                delete _featuredListIndex[inst];
                return;
            }
        }
    }

    /// @dev Swap-and-pops expired `instance` out of the list. Permissionless. Reverts {SlotStillActive}
    ///      for an unexpired slot.
    // slither-disable-next-line timestamp
    function pruneExpired(address instance) external {
        if (block.timestamp < slots[instance].expiresAt) revert SlotStillActive();
        if (!_inList[instance]) return;

        uint256 idx = _featuredListIndex[instance];
        address last = _featuredList[_featuredList.length - 1];

        _featuredList[idx] = last;
        _featuredListIndex[last] = idx;
        _featuredList.pop();

        _inList[instance] = false;
        delete _featuredListIndex[instance];
    }

    /// @dev Returns whether `instance`'s slot is unexpired AND live in the master registry.
    // slither-disable-next-line timestamp
    function _isFeaturedVisible(address instance) internal view returns (bool) {
        if (block.timestamp >= slots[instance].expiresAt) return false;
        return _registrySaysLive(instance);
    }

    /// @dev Returns whether the master registry reports `instance` registered, and true when the
    ///      registry is unset or unreadable.
    ///
    ///      Note: MUST NOT revert, since it backs the landing page; a raw `staticcall` is used because a
    ///      high-level call reverts on a malformed return even inside `try`. Failing open keeps an
    ///      unreadable registry from hiding every slot at once.
    function _registrySaysLive(address instance) internal view returns (bool) {
        address registry = address(masterRegistry);
        if (registry == address(0)) return true;

        (bool ok, bytes memory data) =
            registry.staticcall(abi.encodeWithSelector(IMasterRegistry.isRegisteredInstance.selector, instance));
        if (!ok || data.length < 32) return true;

        uint256 word;
        // solhint-disable-next-line no-inline-assembly
        assembly {
            word := mload(add(data, 0x20))
        }
        return word != 0;
    }

    // slither-disable-next-line unused-return
    function _isInstanceRegistered(address instance) internal view returns (bool) {
        try masterRegistry.getInstanceInfo(instance) returns (IMasterRegistry.InstanceInfo memory) {
            return true;
        } catch {
            return false;
        }
    }

    // ── Admin ──────────────────────────────────────────────────────────────

    function setMasterRegistry(address _masterRegistry) external onlyOwner {
        if (_masterRegistry == address(0)) revert InvalidAddress();
        masterRegistry = IMasterRegistry(_masterRegistry);
        emit MasterRegistrySet(_masterRegistry);
    }

    function setWeth(address _weth) external onlyOwner {
        if (_weth == address(0)) revert InvalidAddress();
        weth = _weth;
    }

    function setProtocolTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert InvalidAddress();
        address old = protocolTreasury;
        protocolTreasury = _treasury;
        emit ProtocolTreasuryUpdated(old, _treasury);
    }

    // slither-disable-next-line events-maths
    function setDailyRate(uint256 _dailyRate) external onlyOwner {
        dailyRate = _dailyRate;
    }

    /// @dev Sets the rank decay to `_dailyDecayRate` bps of remaining rank per day (see {_effectiveRank}).
    // slither-disable-next-line events-maths
    function setDailyDecayRate(uint256 _dailyDecayRate) external onlyOwner {
        dailyDecayRate = _dailyDecayRate;
    }

    // slither-disable-next-line events-maths
    function setDurationBounds(uint256 _min, uint256 _max) external onlyOwner {
        if (_min == 0 || _max <= _min) revert InvalidBounds();
        minDuration = _min;
        maxDuration = _max;
    }

    // slither-disable-next-line events-maths
    function setMaxFeaturedSize(uint256 _max) external onlyOwner {
        if (_max == 0) revert InvalidSize();
        maxFeaturedSize = _max;
    }
}
