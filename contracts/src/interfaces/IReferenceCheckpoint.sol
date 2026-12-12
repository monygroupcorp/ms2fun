// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The write half of a reference checkpoint: records its price accumulator now.
/// @dev Implemented by `peripherals/ZAMMReferenceCheckpoint.sol`. Vaults call it on a kind-1 reference
/// before reading the floor, so the checkpoint's history keeps pace with their use.
interface IReferenceCheckpoint {
    /// @dev Returns true when an observation was written; a call within `PERIOD` of the last is a no-op.
    function checkpoint() external returns (bool recorded);
}
