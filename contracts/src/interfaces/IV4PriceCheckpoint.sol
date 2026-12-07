// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The read and write surface of `V4PriceCheckpoint`, a time-weighted price for hookless V4 pools.
interface IV4PriceCheckpoint {
    function record(bytes32 poolId) external returns (bool written);
    function consult(bytes32 poolId, uint32 window) external view returns (int24 meanTick, uint32 weight);
    function quote(bytes32 poolId, uint32 window, bool baseIsCurrency0, uint256 baseAmount)
        external
        view
        returns (uint256 quoteAmount);
}
