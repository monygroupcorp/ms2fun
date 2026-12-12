// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IComponentModule } from "./IComponentModule.sol";

/// @notice Interface for ERC404 liquidity deployer modules. Each module is configured with its AMM's
/// params at construction; the instance sends only the assets and graduation metadata.
interface ILiquidityDeployerModule is IComponentModule {
    struct DeployParams {
        uint256 ethReserve; // ETH to deploy (also sent as msg.value)
        uint256 tokenReserve; // ERC404 tokens to deploy (pre-transferred to deployer)
        address protocolTreasury;
        address vault; // alignment vault (receives 19% of raise + 19% of carve)
        address token; // ERC404 token address
        address instance; // same as token; benefactor to register with vault
        address creator; // receives 80% of the carve (instance passes owner())
        uint256 carveEth; // effective creator carve, resolved by the instance (0 = no carve)
        uint256 excessEth; // LP-share ETH the caller's parity clamp could not place at the pool price
    }

    /// @dev Opens the instance's pool and pays the graduation split. The caller sends `p.ethReserve`
    /// as `msg.value` and has transferred `p.tokenReserve` here.
    ///
    /// Note: `carveEth` and `excessEth` are split 80/19/1 as one sum but carried apart so the module can
    /// report them apart: `carveEth` is the creator's request, `excessEth` an output of the caller's
    /// own pool sizing. A caller with no clamp passes `excessEth = 0`.
    function deployLiquidity(DeployParams calldata p) external payable;
}

/// @notice The graduating instance's side of the deployer handshake: the module names its venue's coin
/// counterparties so the instance flags them NFT-skipping before any coin reaches them.
///
/// @dev Note:
/// - A callback, not a getter: a venue may create its pool during graduation, so only the module, at
///   that moment, knows the address. Unflagged, the pool would be minted one NFT id per `unit`.
/// - Implementations MUST authorize only the wired deployer module, and MUST NOT take a reentrancy
///   guard: the graduation frame already holds the instance's lock.
interface IGraduationSkipNFTTarget {
    /// @dev The caller is not this instance's wired liquidity deployer module.
    error NotLiquidityDeployer();

    /// @dev Permanently flags `counterparty`, a coin recipient of this graduation (the pool or a
    /// periphery on the way to it), as NFT-skipping. Reverts {NotLiquidityDeployer} for any caller but
    /// the wired deployer module.
    ///
    /// Note: Permanent, not restored: the pool receives coin on every later sell.
    function markGraduationSkipNFT(address counterparty) external;
}
