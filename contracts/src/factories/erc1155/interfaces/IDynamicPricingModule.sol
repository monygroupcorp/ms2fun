// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IComponentModule } from "../../../interfaces/IComponentModule.sol";

/// @notice Pluggable exponential pricing module for ERC1155 LIMITED_DYNAMIC editions.
/// @dev Implementations registered in ComponentRegistry under tag keccak256("dynamic_pricing").
///      Both functions are pure — no state reads. Acts as a deployed math library.
interface IDynamicPricingModule is IComponentModule {
    error PriceCalculationError();

    /// @dev Returns the price of the next single mint after `minted`, from `basePrice` in wei rising
    ///      `priceIncreaseRate` basis points per mint.
    function calculatePrice(uint256 basePrice, uint256 priceIncreaseRate, uint256 minted)
        external
        pure
        returns (uint256);

    /// @dev Returns the total cost of minting `amount` tokens after `startMinted`, priced as in
    ///      {calculatePrice}.
    function calculateBatchCost(uint256 basePrice, uint256 priceIncreaseRate, uint256 startMinted, uint256 amount)
        external
        pure
        returns (uint256);
}
