// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Ownable } from "solady/auth/Ownable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IAlignmentRegistry } from "./interfaces/IAlignmentRegistry.sol";

/// @dev Minimal read surface for the dup guard: AlignmentRegistryV1's `hasActiveTarget`, which scans every
///      target the token is registered under, not just the first.
interface IAlignmentRegistryDup {
    function hasActiveTarget(address token) external view returns (bool);
}

/// @title AlignmentTargetRequestRegistry
/// @notice Permissionless intake for proposing a new alignment target (a community and its token), with
///         owner-only approval.
/// @dev Note:
///      - Sits in front of AlignmentRegistryV1 and never registers a target: the owner registers it with
///        `registerAlignmentTarget`, then approves the request against the resulting id.
///      - Anti-spam is a refundable ETH deposit, escrowed here while Pending: refunded on approve, expiry or
///        good-faith reject, forfeited to the treasury on a spam reject.
///      - Refunds are pull-payments ({withdrawRefund}), so a requester that cannot receive ETH never reverts
///        an owner action.
///      - Non-upgradeable; the owner is a Safe or Timelock.
contract AlignmentTargetRequestRegistry is Ownable, ReentrancyGuard {
    // ── Errors ──────────────────────────────────────────────────────────────
    error InvalidAddress();
    error InvalidTitle();
    error NoAssets();
    error IncorrectDeposit();
    error QueueFull();
    error NotPending();
    error TokenAlreadyActive();
    error TokenNotInAssets();
    error TargetNotRegistered();
    error TokenNotInTarget();
    error NotExpired();
    error NoRefund();

    // ── Types ───────────────────────────────────────────────────────────────
    enum Status {
        None,
        Pending,
        Approved,
        Rejected,
        Expired
    }

    struct Request {
        address requester;
        address token; // primary token — feeds the pool scout + the dup guard
        string title;
        string description;
        string metadataURI;
        uint256 deposit; // escrowed while Pending
        uint40 submittedAt;
        Status status;
        uint256 targetId; // set on approval — the target this request was approved against (0 until then)
    }

    // ── Storage ─────────────────────────────────────────────────────────────
    IAlignmentRegistry public immutable alignmentRegistry;
    address public protocolTreasury;

    /// @notice Required ETH deposit to submit (0 disables the deposit). Owner-tuned.
    uint256 public requestDeposit;
    /// @notice Max simultaneously-Pending requests (anti-DoS bound on the queue).
    uint256 public maxPending;
    /// @notice A Pending request older than this can be pruned (auto reject + refund). 0 disables.
    uint256 public requestTTL;

    uint256 public nextRequestId; // 1-based; id 0 is the "none" sentinel
    mapping(uint256 => Request) internal _requests;
    mapping(uint256 => IAlignmentRegistry.AlignmentAsset[]) internal _requestAssets;

    /// @notice ETH owed to each requester from an approved, good-faith-rejected or expired request,
    ///         claimed through {withdrawRefund}.
    mapping(address => uint256) public refunds;

    // Bounded list of Pending ids (swap-and-pop; index is 1-based, 0 = not present).
    uint256[] internal _pending;
    mapping(uint256 => uint256) internal _pendingIndex;

    // ── Events ──────────────────────────────────────────────────────────────
    event RequestSubmitted(
        uint256 indexed id, address indexed requester, address indexed token, string title, uint256 deposit
    );
    event RequestApproved(uint256 indexed id, address indexed requester, uint256 indexed targetId, uint256 refunded);
    event RequestRejected(uint256 indexed id, address indexed requester, bool forfeited, uint256 amount);
    event RequestExpired(uint256 indexed id, address indexed requester, uint256 refunded);
    event RefundWithdrawn(address indexed to, uint256 amount);
    event RequestDepositUpdated(uint256 newDeposit);
    event MaxPendingUpdated(uint256 newMax);
    event RequestTTLUpdated(uint256 newTTL);
    event ProtocolTreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);

    constructor(
        address _owner,
        IAlignmentRegistry _alignmentRegistry,
        address _protocolTreasury,
        uint256 _requestDeposit,
        uint256 _maxPending,
        uint256 _requestTTL
    ) {
        if (_owner == address(0) || address(_alignmentRegistry) == address(0) || _protocolTreasury == address(0)) {
            revert InvalidAddress();
        }
        _initializeOwner(_owner);
        alignmentRegistry = _alignmentRegistry;
        protocolTreasury = _protocolTreasury;
        requestDeposit = _requestDeposit;
        maxPending = _maxPending;
        requestTTL = _requestTTL;
    }

    // ── Intake (permissionless) ───────────────────────────────────────────────

    /// @notice Propose a new alignment target. Escrows exactly `requestDeposit` ETH.
    /// @dev Queues a Pending request for primary `token` and `assets` and returns its id. Reverts unless
    ///      `token` is one of `assets` and in no active target, and the queue has room. Emits
    ///      {RequestSubmitted}.
    ///
    ///      Note: Mirrors AlignmentRegistryV1's own validation (non-empty title, at least one asset, nonzero
    ///      asset tokens), so `registerAlignmentTarget` cannot revert on the proposed data at approval.
    function submitRequest(
        address token,
        string calldata title,
        string calldata description,
        string calldata metadataURI,
        IAlignmentRegistry.AlignmentAsset[] calldata assets
    ) external payable nonReentrant returns (uint256 id) {
        if (token == address(0)) revert InvalidAddress();
        if (bytes(title).length == 0 || bytes(title).length > 256) revert InvalidTitle();
        if (assets.length == 0) revert NoAssets();
        bool tokenInAssets;
        for (uint256 i = 0; i < assets.length; i++) {
            if (assets[i].token == address(0)) revert InvalidAddress();
            if (assets[i].token == token) tokenInAssets = true;
        }
        // The primary token must be a proposed asset, so registering the assets puts it in the new target
        // ({approveRequest} checks this) and the dup-guarded token is a real aligned asset.
        if (!tokenInAssets) revert TokenNotInAssets();
        if (msg.value != requestDeposit) revert IncorrectDeposit();
        if (_pending.length >= maxPending) revert QueueFull();
        if (_tokenHasActiveTarget(token)) revert TokenAlreadyActive();

        id = ++nextRequestId;
        _requests[id] = Request({
            requester: msg.sender,
            token: token,
            title: title,
            description: description,
            metadataURI: metadataURI,
            deposit: msg.value,
            submittedAt: uint40(block.timestamp),
            status: Status.Pending,
            targetId: 0
        });
        for (uint256 i = 0; i < assets.length; i++) {
            _requestAssets[id].push(assets[i]);
        }
        _pending.push(id);
        _pendingIndex[id] = _pending.length; // 1-based

        emit RequestSubmitted(id, msg.sender, token, title, msg.value);
    }

    // ── Admin review (owner) ──────────────────────────────────────────────────

    /// @notice Approve request `id` against the active `targetId` registered for it, and refund its deposit.
    /// @dev Reverts `TargetNotRegistered` unless `targetId` is active and `TokenNotInTarget` unless it holds
    ///      the requested token. Emits {RequestApproved}.
    ///
    ///      Note: Approval names its target because several requests may name the same not-yet-active
    ///      token; a token-level check would make all of them approvable by one registration.
    function approveRequest(uint256 id, uint256 targetId) external onlyOwner nonReentrant {
        Request storage r = _requests[id];
        if (r.status != Status.Pending) revert NotPending();
        // The target must exist first, or the owner could refund and delist a request without registering it.
        if (!alignmentRegistry.isAlignmentTargetActive(targetId)) revert TargetNotRegistered();
        // The target must be one this request could have produced: its asset set carries the requested token.
        if (!alignmentRegistry.isTokenInTarget(targetId, r.token)) revert TokenNotInTarget();
        r.status = Status.Approved;
        r.targetId = targetId;
        _removePending(id);
        uint256 amount = r.deposit;
        r.deposit = 0;
        if (amount > 0) refunds[r.requester] += amount; // pull-payment (claim via withdrawRefund)
        emit RequestApproved(id, r.requester, targetId, amount);
    }

    /// @notice Reject a request. `forfeit=true` sends the deposit to the treasury (spam); `forfeit=false`
    ///         refunds the requester (good-faith-but-declined).
    function rejectRequest(uint256 id, bool forfeit) external onlyOwner nonReentrant {
        Request storage r = _requests[id];
        if (r.status != Status.Pending) revert NotPending();
        r.status = Status.Rejected;
        _removePending(id);
        uint256 amount = r.deposit;
        r.deposit = 0;
        if (amount > 0) {
            // A forfeit goes to the trusted treasury by force-send, so a treasury that cannot take a plain
            // send never wedges the owner; a good-faith reject is a pull-payment.
            if (forfeit) SafeTransferLib.forceSafeTransferETH(protocolTreasury, amount);
            else refunds[r.requester] += amount;
        }
        emit RequestRejected(id, r.requester, forfeit, amount);
    }

    // ── Expiry (permissionless anti-DoS) ──────────────────────────────────────

    /// @notice Prune a Pending request past its TTL: auto-reject and refund the requester (expiry is not
    ///         spam). Callable by anyone so the queue can't be wedged full by un-acted requests.
    function pruneExpired(uint256 id) external nonReentrant {
        Request storage r = _requests[id];
        if (r.status != Status.Pending) revert NotPending();
        if (requestTTL == 0 || block.timestamp <= uint256(r.submittedAt) + requestTTL) revert NotExpired();
        r.status = Status.Expired;
        _removePending(id);
        uint256 amount = r.deposit;
        r.deposit = 0;
        if (amount > 0) refunds[r.requester] += amount; // pull-payment (claim via withdrawRefund)
        emit RequestExpired(id, r.requester, amount);
    }

    /// @notice Claim ETH owed to the caller from an approved / good-faith-rejected / expired request.
    /// @dev Reverts `NoRefund` when nothing is owed. Emits {RefundWithdrawn}.
    function withdrawRefund() external nonReentrant returns (uint256 amount) {
        amount = refunds[msg.sender];
        if (amount == 0) revert NoRefund();
        refunds[msg.sender] = 0;
        SafeTransferLib.safeTransferETH(msg.sender, amount);
        emit RefundWithdrawn(msg.sender, amount);
    }

    // ── Views ─────────────────────────────────────────────────────────────────

    function getRequest(uint256 id) external view returns (Request memory) {
        return _requests[id];
    }

    function getRequestAssets(uint256 id) external view returns (IAlignmentRegistry.AlignmentAsset[] memory) {
        return _requestAssets[id];
    }

    /// @notice The current Pending request ids (bounded by maxPending).
    function getPending() external view returns (uint256[] memory) {
        return _pending;
    }

    function pendingCount() external view returns (uint256) {
        return _pending.length;
    }

    // ── Config (owner) ─────────────────────────────────────────────────────────

    function setRequestDeposit(uint256 v) external onlyOwner {
        requestDeposit = v;
        emit RequestDepositUpdated(v);
    }

    function setMaxPending(uint256 v) external onlyOwner {
        maxPending = v;
        emit MaxPendingUpdated(v);
    }

    function setRequestTTL(uint256 v) external onlyOwner {
        requestTTL = v;
        emit RequestTTLUpdated(v);
    }

    function setProtocolTreasury(address v) external onlyOwner {
        if (v == address(0)) revert InvalidAddress();
        address old = protocolTreasury;
        protocolTreasury = v;
        emit ProtocolTreasuryUpdated(old, v);
    }

    // ── Internal ────────────────────────────────────────────────────────────────

    /// @dev Returns whether `token` belongs to any active alignment target.
    function _tokenHasActiveTarget(address token) internal view returns (bool) {
        return IAlignmentRegistryDup(address(alignmentRegistry)).hasActiveTarget(token);
    }

    function _removePending(uint256 id) internal {
        uint256 idx = _pendingIndex[id];
        if (idx == 0) return;
        uint256 last = _pending.length;
        if (idx != last) {
            uint256 movedId = _pending[last - 1];
            _pending[idx - 1] = movedId;
            _pendingIndex[movedId] = idx;
        }
        _pending.pop();
        delete _pendingIndex[id];
    }
}
