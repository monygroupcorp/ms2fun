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

    /// @dev A convert found its V4 reference short of recent history, recorded the pool, and stopped
    /// without converting. Retrying the convert warms the checkpoint until it covers `window`.
    event ReferenceWarming(address indexed checkpoint, bytes32 indexed poolId, uint32 window);

    /// @dev Records the pool on `ref`'s V4 checkpoint and returns whether it can price a convert now.
    /// Returns true for a non-V4 or unset reference. Returns false and emits {ReferenceWarming} when the
    /// checkpoint lacks fresh coverage of the window; any other read failure is re-thrown.
    ///
    /// Note: A record weighs nothing in its own block, so a short checkpoint stays short until a later
    /// block. The caller MUST return without reverting on false, or the record is lost.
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
