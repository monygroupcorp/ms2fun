// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IAlignmentRegistry } from "../../master/interfaces/IAlignmentRegistry.sol";
import { IVaultPriceValidator } from "../../interfaces/IVaultPriceValidator.sol";
import { IV4PriceCheckpoint } from "../../interfaces/IV4PriceCheckpoint.sol";

/// @title ReferenceQuote
/// @notice The ETH value of a target token at its owner-pinned reference, whatever the reference's kind.
/// @dev Shared by the vaults' anti-sandwich floors. Fails closed throughout: an unset reference reverts
///      `NoReferencePool`, and an unusable one reverts inside the oracle it names, never a silent 0.
library ReferenceQuote {
    /// @dev Same signature, so the same selector, as the vaults' own `NoReferencePool`.
    error NoReferencePool();

    /// @dev `AlignmentRegistryV1.V4_REFERENCE`.
    uint8 internal constant V4_REFERENCE = 2;

    /// @notice A convert found its V4 reference without enough recent history to price from, recorded the pool,
    ///         and stopped without converting. Retry the convert: from cold the reference reads once three such
    ///         records stand about five minutes apart and the first is a window old.
    event ReferenceWarming(address indexed checkpoint, bytes32 indexed poolId, uint32 window);

    /// @notice Whether `ref`, the reference read for `(targetId, token)`, can price a convert now.
    /// @dev Only a V4 reference can be not ready: its checkpoint knows only what callers have recorded. This records
    ///      the pool on every call, so each convert against it is also a mark, and then reads the window the same
    ///      way the floor will. The record never feeds this read (a record weighs nothing in its own block), so a
    ///      checkpoint short of history stays short of it until a later block: the read fails, this returns false,
    ///      and the caller returns without reverting so the record is kept. The readiness test is the checkpoint's
    ///      own coverage floor over the pinned window, a freshness test: records that exist but are older than the
    ///      window do not count. Anything else the read reverts with is passed through.
    // slither-disable-next-line unused-return
    function v4Ready(
        IAlignmentRegistry registry,
        uint256 targetId,
        address token,
        IAlignmentRegistry.ReferencePool memory ref
    ) internal returns (bool) {
        if (ref.pool == address(0) || ref.kind != V4_REFERENCE) return true;
        bytes32 poolId = registry.getV4ReferenceLeg(targetId, token).poolId;
        IV4PriceCheckpoint checkpoint = IV4PriceCheckpoint(ref.pool);
        checkpoint.record(poolId);
        try checkpoint.consult(poolId, ref.twapWindow) {
            return true;
        } catch (bytes memory reason) {
            bytes4 selector = bytes4(reason);
            if (
                reason.length < 4
                    || (selector != IV4PriceCheckpoint.CheckpointHistoryTooShort.selector
                        && selector != IV4PriceCheckpoint.CheckpointHistoryStale.selector
                        && selector != IV4PriceCheckpoint.CheckpointCoverageTooThin.selector)
            ) {
                assembly {
                    revert(add(reason, 32), mload(reason))
                }
            }
            emit ReferenceWarming(ref.pool, poolId, ref.twapWindow);
            return false;
        }
    }

    /// @notice ETH value of `amount` of `token` under `targetId`'s pinned reference.
    function ethFor(
        IAlignmentRegistry registry,
        IVaultPriceValidator validator,
        uint256 targetId,
        address token,
        uint256 amount
    ) internal view returns (uint256) {
        return ethFor(registry, validator, targetId, token, registry.getReferencePool(targetId, token), amount);
    }

    /// @notice ETH value of `amount` of `token` under `ref`, the reference already read for `(targetId, token)`.
    /// @dev Kinds 0 and 1 are one TWAP, a V3 pool's or a ZAMM checkpoint's. Kind 2 is two: `token` priced in
    ///      its pair token from the V4 checkpoint, then that pair amount priced in ETH from the pair's own
    ///      kind-0 reference, read live.
    function ethFor(
        IAlignmentRegistry registry,
        IVaultPriceValidator validator,
        uint256 targetId,
        address token,
        IAlignmentRegistry.ReferencePool memory ref,
        uint256 amount
    ) internal view returns (uint256) {
        if (ref.pool == address(0)) revert NoReferencePool();
        if (ref.kind != V4_REFERENCE) {
            return validator.quoteEthForTokensVia(ref.pool, ref.kind, ref.twapWindow, token, amount);
        }

        IAlignmentRegistry.V4ReferenceLeg memory leg = registry.getV4ReferenceLeg(targetId, token);
        IAlignmentRegistry.ReferencePool memory pairRef = registry.getReferencePool(leg.pairTargetId, leg.pairToken);
        if (pairRef.pool == address(0)) revert NoReferencePool();
        // Both sides are ERC-20s, so currency0 is the lower address.
        uint256 pairAmount =
            IV4PriceCheckpoint(ref.pool).quote(leg.poolId, ref.twapWindow, token < leg.pairToken, amount);
        return validator.quoteEthForTokensVia(pairRef.pool, pairRef.kind, pairRef.twapWindow, leg.pairToken, pairAmount);
    }
}
