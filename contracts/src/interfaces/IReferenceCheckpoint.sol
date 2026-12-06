// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The write half of a reference checkpoint: the call that records its price accumulator now.
/// @dev Hand-written; the implementation is `peripherals/ZAMMReferenceCheckpoint.sol`. The vaults call it on a
///      kind-1 reference before reading the floor, so the checkpoint's history keeps pace with the vault's use.
interface IReferenceCheckpoint {
    /// @return recorded True when an observation was written; a call within `PERIOD` of the last is a no-op.
    function checkpoint() external returns (bool recorded);
}
