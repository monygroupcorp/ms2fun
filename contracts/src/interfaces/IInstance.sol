// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IInstance
/// @notice Project card data common to every factory type.
interface IInstance {
    /// @dev Returns the card's current `price`, `supply`, `maxSupply` (0 if unlimited), whether it is
    ///      mintable, and factory-specific `extraData`. For ERC1155, `price` is the floor across editions
    ///      and `maxSupply` sums the limited supplies.
    function getCardData()
        external
        view
        returns (uint256 price, uint256 supply, uint256 maxSupply, bool isActive, bytes memory extraData);
}
