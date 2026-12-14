// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IContractURI (ERC-7572)
/// @notice Minimal read interface for the collection-level metadata URI, standalone so no other
///         instance interface has to require it.
interface IContractURI {
    function contractURI() external view returns (string memory);
}
