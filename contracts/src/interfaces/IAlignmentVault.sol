// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Currency } from "v4-core/types/Currency.sol";

/// @title IAlignmentVault
/// @notice The interface every alignment vault implements: it takes contributions, credits each to a
/// benefactor as shares, and pays benefactors their pro-rata part of the fees its strategy earns.
///
/// @dev Note:
/// - Instances stay vault-agnostic and reach a vault only through this interface.
/// - A vault credits the `benefactor` it is given, not `msg.sender`.
/// - `vaultType()` is non-empty and classifies the vault for governance.
interface IAlignmentVault {
    // ========== Events ==========

    /// @dev Emitted when `benefactor` is credited with a contribution of `amount` ETH.
    event ContributionReceived(address indexed benefactor, uint256 amount);

    /// @dev Emitted when `benefactor` claims `ethAmount` of fees.
    event FeesClaimed(address indexed benefactor, uint256 ethAmount);

    /// @dev Emitted when the vault's strategy adds `amount` to its accumulated fees.
    event FeesAccumulated(uint256 amount);

    // ========== Fee Reception ==========

    /// @dev Takes a contribution of `amount` in `currency` (native ETH is `address(0)`) and credits it to
    /// `benefactor`. Called by hooks, instances and meta-vaults. Emits a {ContributionReceived} event.
    function receiveContribution(Currency currency, uint256 amount, address benefactor) external payable;

    /// @dev Accepts native ETH sent directly.
    receive() external payable;

    // ========== Fee Claiming ==========

    /// @dev Pays the caller its share of accumulated fees not yet claimed. Returns the ETH paid.
    /// Emits a {FeesClaimed} event.
    function claimFees() external returns (uint256 ethClaimed);

    /// @dev Returns the fees {claimFees} would pay `benefactor` now.
    function calculateClaimableAmount(address benefactor) external view returns (uint256);

    // ========== Share Queries ==========

    /// @dev Returns `benefactor`'s lifetime contribution in ETH, which never decreases.
    function getBenefactorContribution(address benefactor) external view returns (uint256);

    /// @dev Returns `benefactor`'s shares, in vault-specific units.
    function getBenefactorShares(address benefactor) external view returns (uint256);

    // ========== Vault Info ==========

    /// @dev Returns the non-empty vault type identifier governance classifies the vault by.
    function vaultType() external view returns (string memory);

    /// @dev Returns a human-readable description of the vault's strategy.
    function description() external view returns (string memory);

    /// @dev Returns the ETH fees held for benefactor claims.
    function accumulatedFees() external view returns (uint256);

    /// @dev Returns the shares issued across all benefactors, in vault-specific units.
    function totalShares() external view returns (uint256);

    // ========== Capability Discovery ==========

    /// @dev Returns whether the vault supports `capability`, the `keccak256` of a capability name such as
    /// "YIELD_GENERATION", "GOVERNANCE", "STAKING_ENFORCEMENT", "SHARE_TRANSFER", "MULTI_ASSET" or
    /// "BENEFACTOR_DELEGATION".
    function supportsCapability(bytes32 capability) external view returns (bool);

    // ========== Policy & Compliance ==========

    /// @dev Returns the vault's policy, ABI-encoded in a vault-specific format; empty bytes means none.
    function currentPolicy() external view returns (bytes memory);

    /// @dev Returns whether `instance` meets the vault's requirements; always true for a vault with none.
    function validateCompliance(address instance) external view returns (bool);

    /// @dev Emitted when the policy parameter `key` changes to the encoded `value`.
    event VaultPolicyUpdated(bytes32 indexed key, bytes value);

    // ========== Benefactor Delegation ==========

    /// @dev Routes the caller's claimed fees to `delegate`; `address(0)` removes the delegation. The
    /// delegate receives fees and holds no shares.
    function delegateBenefactor(address delegate) external;

    /// @dev Returns `benefactor`'s delegate, or `benefactor` itself when none is set.
    function getBenefactorDelegate(address benefactor) external view returns (address);

    /// @dev Claims fees for each of `benefactors`, all of which MUST name the caller as delegate, and pays
    /// the caller the total in one transfer. Returns the total.
    function claimFeesAsDelegate(address[] calldata benefactors) external returns (uint256 totalClaimed);
}
