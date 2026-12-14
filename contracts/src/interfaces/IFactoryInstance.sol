// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IFactoryInstance
/// @notice Minimal interface every factory-deployed instance MUST implement; the MasterRegistry checks
///         {vault} and {protocolTreasury} at registration.
interface IFactoryInstance {
    /// @dev Returns the vault this instance is aligned to; non-zero and deployed.
    function vault() external view returns (address);

    /// @dev Returns the protocol treasury fees route to; non-zero.
    function protocolTreasury() external view returns (address);

    /// @dev Returns the instance creator (its Ownable owner), whom every creator-facing payout leg pays.
    function owner() external view returns (address);

    /// @dev Returns the global message registry.
    function getGlobalMessageRegistry() external view returns (address);

    /// @dev Migrates this instance to registered vault `newVault`, which shares its alignment target.
    ///      Owner-only. The registry appends it to the instance's vault list.
    function migrateVault(address newVault) external;

    /// @dev Claims fees from every vault this instance has held, per the registry's vault list.
    function claimAllFees() external;
}
