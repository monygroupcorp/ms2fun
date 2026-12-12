// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Minimal CreateX interface for CREATE3 deployments
interface ICreateX {
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address);
    function computeCreate3Address(bytes32 salt, address deployer) external pure returns (address);
    function computeCreate3Address(bytes32 salt) external view returns (address);
}

/// @dev CreateX canonical deployment address (same on all chains)
address constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;

/// @title CreateXSalt
/// @notice The salt shape the factories hand CreateX, and the guarded salt CreateX derives from it.
/// @dev Note:
/// - CreateX picks its front-run guard from the shape of the salt (`_parseSalt`). Only a salt whose
///   first 20 bytes are the caller and whose 21st byte is `0x00` binds the address to that caller.
/// - Any other shape, including a bare `keccak256(creator, salt)`, has no sender term, so anyone who
///   reads the salt from the mempool can deploy to the address first.
/// - The creator is folded into the 11 bytes of entropy the permissioned shape leaves free.
library CreateXSalt {
    /// @notice The salt to hand `deployCreate3` so that `deployer` alone can reach the address.
    /// @param deployer The contract that calls CreateX — `address(this)` at both the deploy and the
    ///                 preview, so the two agree by construction.
    /// @param creator  The account the address is derived for; distinct creators get distinct addresses.
    /// @param salt     The caller-supplied salt.
    function permissioned(address deployer, address creator, bytes32 salt) internal pure returns (bytes32) {
        bytes11 entropy = bytes11(keccak256(abi.encodePacked(creator, salt)));
        return bytes32(abi.encodePacked(deployer, bytes1(0x00), entropy));
    }

    /// @notice The guarded salt CreateX derives internally for a `permissioned` salt.
    /// @dev `0x00` in the 21st byte omits `block.chainid` from the hash, so the same (deployer, creator,
    ///      salt) resolves to the same address on every chain.
    function guarded(address deployer, bytes32 permissionedSalt) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(uint256(uint160(deployer)), permissionedSalt));
    }
}
