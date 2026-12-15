// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Swap sizing and TWAP quotes for alignment vaults.
interface IVaultPriceValidator {
    /// @dev Returns the 1e18-scaled fraction of pending ETH to swap into `token` for a zap-in to the
    /// `[tickLower, tickUpper]` position, priced at the V4 spot of `poolId` on `poolManager`. Returns
    /// 5e17 when no position exists (zero ticks), and 5e17 at every price for a full range.
    function calculateSwapProportion(
        address token,
        int24 tickLower,
        int24 tickUpper,
        address poolManager,
        bytes32 poolId
    ) external view returns (uint256 proportionToSwap);

    /// @dev As {calculateSwapProportion}, priced at a caller-supplied spot `sqrtPriceX96` instead of a
    /// V4 pool, with the same TWAP cross-check and [35%, 65%] clamp.
    ///
    /// Note: `ethIsCurrency0` MUST describe the pool that produced `sqrtPriceX96`: `true` for a V4
    /// native-ETH pool, `weth < token` for a WETH pool. The wrong flag inverts the price and mis-sizes
    /// the swap.
    function calculateSwapProportionFromSqrtPrice(
        address token,
        int24 tickLower,
        int24 tickUpper,
        uint160 sqrtPriceX96,
        bool ethIsCurrency0
    ) external view returns (uint256 proportion);

    /// @dev Returns the ETH value of `amount` of `token` at the TWAP of the pinned `pool` over at
    /// least `window` seconds (0 uses `twapSecondsAgo`), with no slippage deduction. `kind` 0 is a
    /// Uniswap V3 pool; `kind` 1 is a `ZAMMReferenceCheckpoint`. Reverts `UnsupportedPoolKind` for
    /// another `kind`, and `ReferenceTwapUnavailable` rather than return 0 when the TWAP is unusable.
    ///
    /// Note: The validator does not read the registry; the caller resolves the canonical reference.
    function quoteEthForTokensVia(address pool, uint8 kind, uint32 window, address token, uint256 amount)
        external
        view
        returns (uint256 ethAmount);
}
