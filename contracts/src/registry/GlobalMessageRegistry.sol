// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { SafeOwnableUUPS } from "../shared/SafeOwnableUUPS.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IMasterRegistry } from "../master/interfaces/IMasterRegistry.sol";
import { IGlobalMessageRegistry } from "./interfaces/IGlobalMessageRegistry.sol";

/// @title GlobalMessageRegistry
/// @notice Social layer (post, reply, quote, react) whose messages live only in {MessagePosted} events.
///
/// @dev Note:
/// - {postForAction} is for instances from an approved factory, forwarding a user's message with a
///   trade; {post} and {postBatch} are open to anyone, with any address as the channel.
/// - Nothing is filtered on chain; `postThreshold` is a display-side lever for the indexer.
/// - UUPS upgradeable; the owner is the Safe multisig via Timelock.
contract GlobalMessageRegistry is SafeOwnableUUPS, IGlobalMessageRegistry {
    // ============ Custom Errors ============

    error InvalidAddress();
    error InstanceMustBeCaller();
    error NotFromApprovedFactory();
    error EmptyBatch();
    error NoETHToWithdraw();
    error ValueMismatch();

    // ============ State Variables ============

    bool private _initialized;
    uint256 public messageCount;
    IMasterRegistry public masterRegistry;

    /// @dev Minimum attached `value` for the feed to index a post. Not enforced on chain.
    ///
    ///      Note: MUST stay after `masterRegistry` in the UUPS storage layout.
    uint256 public postThreshold;

    // ============ Events ============

    event MessagePosted(
        uint256 indexed messageId,
        address indexed instance,
        address indexed sender,
        uint8 messageType,
        uint256 refId,
        bytes32 actionRef,
        bytes32 metadata,
        uint256 value,
        string content
    );

    event MasterRegistrySet(address indexed masterRegistry);
    event ETHWithdrawn(address indexed to, uint256 amount);
    event PostThresholdSet(uint256 threshold);

    // ============ Constructor ============

    constructor() {
        _initializeOwner(msg.sender);
    }

    function initialize(address _owner, address _masterRegistry) public {
        if (_initialized) revert AlreadyInitialized();
        if (_owner == address(0)) revert InvalidAddress();
        if (_masterRegistry == address(0)) revert InvalidAddress();
        _initialized = true;
        _setOwner(_owner);
        masterRegistry = IMasterRegistry(_masterRegistry);
    }

    // ============ Write Functions ============

    /// @dev Posts `messageData`, ABI-encoded `(uint8, uint256, bytes32, bytes32, string)`, for `sender`
    ///      on channel `instance`. Reverts {InstanceMustBeCaller} unless `instance == msg.sender`, and
    ///      {NotFromApprovedFactory} for an instance not from an approved factory.
    function postForAction(address sender, address instance, bytes calldata messageData) external payable override {
        if (instance != msg.sender) revert InstanceMustBeCaller();
        if (!masterRegistry.isInstanceFromApprovedFactory(msg.sender)) revert NotFromApprovedFactory();
        if (sender == address(0)) revert InvalidAddress();

        _post(instance, sender, messageData, msg.value);
    }

    /// @dev Posts `content` from `msg.sender` on channel `instance`, any address. `messageType` takes
    ///      a {MessageTypes} value; `refId` is the message replied to, quoted or reacted to (0 for a post).
    ///      Emits a {MessagePosted} event.
    function post(
        address instance,
        uint8 messageType,
        uint256 refId,
        bytes32 actionRef,
        bytes32 metadata,
        string calldata content
    ) external payable {
        uint256 messageId = messageCount++;

        emit MessagePosted(messageId, instance, msg.sender, messageType, refId, actionRef, metadata, msg.value, content);
    }

    struct PostParams {
        address instance;
        uint8 messageType;
        uint256 refId;
        bytes32 actionRef;
        bytes32 metadata;
        uint256 value;
        string content;
    }

    /// @dev Posts every one of `posts` from `msg.sender`. Reverts {EmptyBatch} on none, {ValueMismatch}
    ///      unless the per-post values sum to `msg.value`.
    function postBatch(PostParams[] calldata posts) external payable {
        uint256 len = posts.length;
        if (len == 0) revert EmptyBatch();

        uint256 id = messageCount;
        uint256 valueSum;
        for (uint256 i; i < len; ++i) {
            valueSum += posts[i].value;
            emit MessagePosted(
                id++,
                posts[i].instance,
                msg.sender,
                posts[i].messageType,
                posts[i].refId,
                posts[i].actionRef,
                posts[i].metadata,
                posts[i].value,
                posts[i].content
            );
        }
        if (valueSum != msg.value) revert ValueMismatch();
        messageCount = id;
    }

    // ============ Configuration ============

    function setMasterRegistry(address _masterRegistry) external onlyOwner {
        if (_masterRegistry == address(0)) revert InvalidAddress();
        masterRegistry = IMasterRegistry(_masterRegistry);
        emit MasterRegistrySet(_masterRegistry);
    }

    /// @dev Sets `postThreshold` to `v`. Owner-only. Emits a {PostThresholdSet} event.
    function setPostThreshold(uint256 v) external onlyOwner {
        postThreshold = v;
        emit PostThresholdSet(v);
    }

    // slither-disable-next-line incorrect-equality
    function withdrawETH() external onlyOwner {
        uint256 balance = address(this).balance;
        if (balance == 0) revert NoETHToWithdraw();
        SafeTransferLib.safeTransferETH(msg.sender, balance);
        emit ETHWithdrawn(msg.sender, balance);
    }

    // ============ Internal ============

    function _post(address instance, address sender, bytes calldata messageData, uint256 value) internal {
        (uint8 messageType, uint256 refId, bytes32 actionRef, bytes32 metadata, string memory content) =
            abi.decode(messageData, (uint8, uint256, bytes32, bytes32, string));

        uint256 messageId = messageCount++;

        emit MessagePosted(messageId, instance, sender, messageType, refId, actionRef, metadata, value, content);
    }
}
