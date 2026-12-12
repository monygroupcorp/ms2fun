// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Hooks } from "v4-core/libraries/Hooks.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";

/**
 * @title HookAddressMiner
 * @notice Computes CREATE2 salts whose addresses carry exactly the Uniswap v4 hook permission bits a hook needs.
 * @dev Note:
 *      - v4 encodes hook permissions in the low 14 bits of the hook address, and the hook constructor's
 *        `validateHookPermissions()` requires an exact match: required flags set, every other flag clear.
 *      - UniAlignmentV4Hook needs BEFORE_SWAP (dynamic LP fee and the specified-side fee take), AFTER_SWAP
 *        (the unspecified-side take) and both swap RETURNS_DELTA flags: `0xCC`.
 */
library HookAddressMiner {
    /// @dev Every hook permission flag combined, bits 0-13.
    uint160 constant ALL_HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG | Hooks.AFTER_DONATE_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
    ); // = 0x3FFF (bits 0-13)

    /// @dev The UniAlignmentV4Hook flags: beforeSwap, afterSwap, beforeSwapReturnDelta, afterSwapReturnDelta.
    uint160 constant ULTRA_ALIGNMENT_HOOK_FLAGS = uint160(
        Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    ); // = 0xCC

    /// @dev Flags that MUST NOT be set on a UniAlignmentV4Hook address.
    uint160 constant ULTRA_ALIGNMENT_FORBIDDEN_FLAGS = ALL_HOOK_FLAGS ^ ULTRA_ALIGNMENT_HOOK_FLAGS;

    /// @dev Iteration ceiling of the offset-less {mineSalt}, which scans `0 .. MAX_ITERATIONS`.
    ///
    ///      Note: `SCAN_WINDOW <= MAX_ITERATIONS` is a library invariant asserted in the tests.
    uint256 constant MAX_ITERATIONS = 250_000;

    /// @dev Iterations one offset-scanning {mineSalt} performs before reverting `NoValidSaltFound`.
    ///
    ///      Note: Sized so a graduation that mines fits a 30M-gas block (~182 gas/iteration, measured in
    ///      `HookAddressMinerGas.t.sol`). A window misses a 14-bit exact match with probability ~2.2e-3,
    ///      and a retry with a fresh offset scans different salts.
    uint256 constant SCAN_WINDOW = 100_000;

    /// @dev No salt in the scanned range yields an address with exactly `requiredFlags`.
    error NoValidSaltFound(uint256 iterations, uint160 requiredFlags);

    /// @dev The address {verifySalt} computes differs from `expected`.
    error AddressMismatch(address expected, address actual);

    /// @dev Returns the first salt in `0 .. MAX_ITERATIONS` whose CREATE2 address from `deployer` and
    ///      `initCodeHash` has every `requiredFlags` bit set and no `forbiddenFlags` bit, and that address.
    ///      Reverts `NoValidSaltFound` if there is none.
    function mineSalt(address deployer, bytes32 initCodeHash, uint160 requiredFlags, uint160 forbiddenFlags)
        internal
        pure
        returns (bytes32 salt, address predictedAddress)
    {
        return _mineRange(deployer, initCodeHash, requiredFlags, forbiddenFlags, 0, MAX_ITERATIONS);
    }

    /// @dev As {mineSalt}, scanning `startOffset .. startOffset + SCAN_WINDOW`.
    ///
    ///      Note: The search is otherwise a pure function of fixed hook parameters, so a zero-offset miss
    ///      fails identically on every retry; the factory derives `startOffset` from block entropy. The
    ///      offset changes which valid address is found, never whether it is valid.
    function mineSalt(
        address deployer,
        bytes32 initCodeHash,
        uint160 requiredFlags,
        uint160 forbiddenFlags,
        uint256 startOffset
    ) internal pure returns (bytes32 salt, address predictedAddress) {
        return _mineRange(deployer, initCodeHash, requiredFlags, forbiddenFlags, startOffset, SCAN_WINDOW);
    }

    /// @dev Returns the first salt in `[startOffset, startOffset + window)` with exactly the required bits,
    ///      and its address. Reverts `NoValidSaltFound` if the window is exhausted. Body of both {mineSalt}s.
    function _mineRange(
        address deployer,
        bytes32 initCodeHash,
        uint160 requiredFlags,
        uint160 forbiddenFlags,
        uint256 startOffset,
        uint256 window
    ) private pure returns (bytes32 salt, address predictedAddress) {
        uint256 required = requiredFlags;
        uint256 forbidden = forbiddenFlags;
        uint256 found;

        // `startOffset + window` can exceed uint256; the end saturates at type(uint256).max, so the scan
        // is never empty or wrapped.
        uint256 end;
        unchecked {
            end = startOffset + window;
        }
        if (end < startOffset) end = type(uint256).max;

        // The 85-byte CREATE2 preimage (0xff ++ deployer ++ salt ++ initCodeHash) is laid out once above
        // the free-memory pointer; each iteration rewrites only the salt word, so the loop allocates nothing.
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(add(ptr, 0x40), initCodeHash)
            mstore(ptr, deployer) // right-aligned; the 12 preceding bytes are overwritten/ignored below
            let start := add(ptr, 0x0b) // final garbage byte of the deployer word becomes the 0xff prefix
            mstore8(start, 0xff)
            let saltSlot := add(ptr, 0x20)
            for { let i := startOffset } lt(i, end) { i := add(i, 1) } {
                mstore(saltSlot, i)
                let addr := and(keccak256(start, 85), 0xffffffffffffffffffffffffffffffffffffffff)
                if and(eq(and(addr, required), required), iszero(and(addr, forbidden))) {
                    salt := i
                    predictedAddress := addr
                    found := 1
                    break
                }
            }
        }

        if (found == 0) revert NoValidSaltFound(end - startOffset, requiredFlags);
    }

    /// @dev Returns {mineSalt} for exactly the UniAlignmentV4Hook flags, `ULTRA_ALIGNMENT_HOOK_FLAGS`.
    function mineSaltForUniAlignmentHook(address deployer, bytes32 initCodeHash)
        internal
        pure
        returns (bytes32 salt, address predictedAddress)
    {
        return mineSalt(deployer, initCodeHash, ULTRA_ALIGNMENT_HOOK_FLAGS, ULTRA_ALIGNMENT_FORBIDDEN_FLAGS);
    }

    /// @dev Returns the CREATE2 address of `initCodeHash` deployed by `deployer` with `salt`.
    ///
    ///      Note: Hashes the preimage in scratch memory above the free-memory pointer, leaving the pointer
    ///      untouched, so {mineSalt} stays linear where `abi.encodePacked` would allocate per call.
    ///      `HookAddressMinerGas.t.sol` asserts it equals the `abi.encodePacked` form.
    function computeAddress(address deployer, bytes32 salt, bytes32 initCodeHash) internal pure returns (address addr) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(add(ptr, 0x40), initCodeHash)
            mstore(add(ptr, 0x20), salt)
            mstore(ptr, deployer) // right-aligned; the 12 preceding bytes are overwritten/ignored below
            let start := add(ptr, 0x0b) // final garbage byte of the deployer word becomes the 0xff prefix
            mstore8(start, 0xff)
            addr := and(keccak256(start, 85), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }

    /// @dev Returns whether `addr` has every `requiredFlags` bit set and no `forbiddenFlags` bit.
    function hasExactFlags(address addr, uint160 requiredFlags, uint160 forbiddenFlags) internal pure returns (bool) {
        uint160 addrFlags = uint160(addr);
        bool hasRequired = (addrFlags & requiredFlags) == requiredFlags;
        bool noForbidden = (addrFlags & forbiddenFlags) == 0;
        return hasRequired && noForbidden;
    }

    /// @dev Returns whether `addr` has every `flags` bit set; other bits are not checked.
    function hasRequiredFlags(address addr, uint160 flags) internal pure returns (bool) {
        return uint160(addr) & flags == flags;
    }

    /// @dev Returns whether `addr` carries exactly the UniAlignmentV4Hook flags.
    function isValidUniAlignmentHookAddress(address addr) internal pure returns (bool) {
        return hasExactFlags(addr, ULTRA_ALIGNMENT_HOOK_FLAGS, ULTRA_ALIGNMENT_FORBIDDEN_FLAGS);
    }

    /// @dev Returns the keccak256 of `creationCode` followed by the ABI-encoded UniAlignmentV4Hook
    ///      constructor arguments, in the constructor's order.
    function computeInitCodeHash(
        bytes memory creationCode,
        address poolManager,
        address vault,
        address weth,
        address owner,
        address benefactor,
        uint256 hookFeeBips,
        uint24 initialLpFeeRate,
        address masterRegistry,
        address poolToken,
        int24 poolTickSpacing
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                creationCode,
                abi.encode(
                    poolManager,
                    vault,
                    weth,
                    owner,
                    benefactor,
                    hookFeeBips,
                    initialLpFeeRate,
                    masterRegistry,
                    poolToken,
                    poolTickSpacing
                )
            )
        );
    }

    /// @dev Reverts `AddressMismatch` unless `salt` deploys `initCodeHash` from `deployer` at `expectedAddress`.
    function verifySalt(address deployer, bytes32 salt, bytes32 initCodeHash, address expectedAddress) internal pure {
        address computed = computeAddress(deployer, salt, initCodeHash);
        if (computed != expectedAddress) {
            revert AddressMismatch(expectedAddress, computed);
        }
    }

    /// @dev Returns the hook permissions encoded in `addr`.
    function decodeFlags(address addr) internal pure returns (Hooks.Permissions memory) {
        uint160 flags = uint160(addr);
        return Hooks.Permissions({
            beforeInitialize: flags & Hooks.BEFORE_INITIALIZE_FLAG != 0,
            afterInitialize: flags & Hooks.AFTER_INITIALIZE_FLAG != 0,
            beforeAddLiquidity: flags & Hooks.BEFORE_ADD_LIQUIDITY_FLAG != 0,
            afterAddLiquidity: flags & Hooks.AFTER_ADD_LIQUIDITY_FLAG != 0,
            beforeRemoveLiquidity: flags & Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG != 0,
            afterRemoveLiquidity: flags & Hooks.AFTER_REMOVE_LIQUIDITY_FLAG != 0,
            beforeSwap: flags & Hooks.BEFORE_SWAP_FLAG != 0,
            afterSwap: flags & Hooks.AFTER_SWAP_FLAG != 0,
            beforeDonate: flags & Hooks.BEFORE_DONATE_FLAG != 0,
            afterDonate: flags & Hooks.AFTER_DONATE_FLAG != 0,
            beforeSwapReturnDelta: flags & Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG != 0,
            afterSwapReturnDelta: flags & Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG != 0,
            afterAddLiquidityReturnDelta: flags & Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG != 0,
            afterRemoveLiquidityReturnDelta: flags & Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG != 0
        });
    }
}
