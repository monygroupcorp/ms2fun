// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The read and write surface of `V4PriceCheckpoint`, a time-weighted price for hookless V4 pools.
interface IV4PriceCheckpoint {
    /// @notice No record is old enough to start a `window`-second average.
    error CheckpointHistoryTooShort();
    /// @notice The records over the window weigh less than half of it: the pool has not been recorded often
    ///         enough recently to say what it traded at.
    error CheckpointCoverageTooThin(uint256 weight, uint256 required);
    /// @notice The record a `window`-second average starts from was written more than `MAX_RECORD_WEIGHT` seconds
    ///         before the window opened, so the weight it carries is a price from before the window.
    error CheckpointHistoryStale(uint32 anchorTimestamp, uint32 windowStart);

    function record(bytes32 poolId) external returns (bool written);
    function consult(bytes32 poolId, uint32 window) external view returns (int24 meanTick, uint32 weight);
    function quote(bytes32 poolId, uint32 window, bool baseIsCurrency0, uint256 baseAmount)
        external
        view
        returns (uint256 quoteAmount);
}
