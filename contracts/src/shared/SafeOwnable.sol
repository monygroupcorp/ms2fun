// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Ownable } from "solady/auth/Ownable.sol";

/// @title SafeOwnable
/// @notice Ownable base for contracts that must never become ownerless.
///
/// @dev Note:
/// - A vault factory's owner is the only address that can deploy or wire its vaults, so renouncing
///   would strand them for good; {renounceOwnership} reverts.
/// - Single-step `transferOwnership` stays available, since a Timelock cannot broadcast the request
///   leg of Solady's two-step handover without a governance proposal per contract.
abstract contract SafeOwnable is Ownable {
    error RenounceDisabled();

    /// @dev Always reverts {RenounceDisabled}.
    function renounceOwnership() public payable override {
        revert RenounceDisabled();
    }
}
