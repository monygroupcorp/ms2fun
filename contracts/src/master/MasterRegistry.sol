// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title MasterRegistry
/// @notice ERC1967 proxy for MasterRegistryV1; upgrades go through the UUPS implementation.
contract MasterRegistry {
    error InitializationFailed();
    /// @dev The implementation address carries no code. A `delegatecall` to it would succeed empty, and
    ///      every instance would read the registry's answers as `false` or empty.
    error InvalidImplementation();

    /// @dev ERC1967 implementation slot: keccak256("eip1967.proxy.implementation") - 1
    bytes32 internal constant _ERC1967_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev Sets `implementation` and, when `_data` is non-empty, delegatecalls it, bubbling any revert.
    ///      Reverts {InvalidImplementation} if `implementation` has no code.
    ///
    ///      Note: The only other writer of the slot is the implementation's `upgradeToAndCall`, which
    ///      rejects a code-less target through its `proxiableUUID()` check.
    // slither-disable-next-line controlled-delegatecall
    constructor(address implementation, bytes memory _data) {
        if (implementation.code.length == 0) revert InvalidImplementation();
        assembly {
            sstore(_ERC1967_IMPLEMENTATION_SLOT, implementation)
        }
        if (_data.length > 0) {
            (bool success, bytes memory returndata) = implementation.delegatecall(_data);
            if (!success) {
                if (returndata.length > 0) {
                    assembly {
                        revert(add(32, returndata), mload(returndata))
                    }
                } else {
                    revert InitializationFailed();
                }
            }
        }
    }

    /// @dev Delegates every call to the implementation in the ERC1967 slot.
    fallback() external payable {
        assembly {
            let impl := sload(_ERC1967_IMPLEMENTATION_SLOT)
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    receive() external payable {
        assembly {
            let impl := sload(_ERC1967_IMPLEMENTATION_SLOT)
            let result := delegatecall(gas(), impl, 0, 0, 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}
