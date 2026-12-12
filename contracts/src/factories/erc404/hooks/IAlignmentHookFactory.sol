// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IAlignmentVault } from "../../../interfaces/IAlignmentVault.sol";

/// @title IAlignmentHookFactory
/// @notice Deploys one Uniswap v4 alignment hook per graduation, at an address carrying exactly its
/// hook type's permission bits.
///
/// @dev Note:
/// - Each hook type registers one factory under the `FeatureUtils.ALIGNMENT_HOOK` component tag.
/// - The factory mines a CREATE2 salt for the permission bits; the hook's constructor
///   `validateHookPermissions()` reverts a mis-mined address.
/// - The factory holds the environment a hook needs (PoolManager, WETH, master registry, hook owner);
///   {deployHook} takes only per-graduation data, including the pool, since a hook binds its whole `PoolKey`.
interface IAlignmentHookFactory {
    /// @dev Returns the hook for the pool of `poolToken` (currency1, against native ETH) and
    /// `poolTickSpacing`, which forwards a `hookFeeBips` fee on the ETH side to `vault`, credited to
    /// `benefactor`, and starts the pool's dynamic LP fee at `lpFeeRate`.
    ///
    /// Note: Idempotent in its arguments: when the hook already exists at the derived address it is
    /// returned, not redeployed, so the result is not necessarily created by this call.
    function deployHook(
        IAlignmentVault vault,
        address benefactor,
        uint256 hookFeeBips,
        uint24 lpFeeRate,
        address poolToken,
        int24 poolTickSpacing
    ) external returns (address hook);

    /// @dev Returns the permission bits that MUST be `required` in, and `forbidden` from, this hook
    /// type's addresses.
    function hookFlags() external view returns (uint160 required, uint160 forbidden);
}
