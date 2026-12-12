// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ERC404BondingStorage,
    IStakingTotals,
    InsufficientTokenBalance,
    TokenAmountMustBePositive,
    TokenAmountMustRepresentNFT,
    BalanceMismatchAfterReroll,
    TiersNotConfigured,
    InvalidBand,
    BandExhausted,
    NotBandId,
    NotTierZeroId,
    TierOpFailed,
    BondingEnded,
    BondingNotConfigured,
    TooEarly,
    GatingNotAllowed,
    FreeMintDisabled,
    FreeMintAlreadyClaimed,
    FreeMintExhausted,
    StakingModuleNotSet,
    NothingToWithdraw,
    WithdrawFailed,
    OnlyFactory,
    NotInitialized,
    AlreadyInitialized,
    InvalidOwner,
    InvalidGlobalMessageRegistry,
    ModuleAlreadySet,
    TimeMustBeInFuture,
    OpenTimeMustBeSetFirst,
    MaturityMustBeAfterOpenTime,
    MaturityTooFarAfterOpenTime,
    OpenTimeNotSet,
    CannotActivateAfterLiquidityDeployed,
    StakingAlreadyActive,
    NoFeeClaimingVault,
    NotSupported,
    AlreadyDeployed,
    NoReserve,
    NothingForPool,
    MAX_BONDING_DURATION
} from "./ERC404BondingStorage.sol";
// Interface-only import (no bytecode, no storage): `ICarveParamsSource` is declared alongside the
// instance because that file is what the app's binding generator globs. See the note there.
import { ICarveParamsSource } from "./ERC404BondingInstance.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { BondingCurveMath } from "./libraries/BondingCurveMath.sol";
import { RevenueSplitLib } from "../../shared/libraries/RevenueSplitLib.sol";
import { ILiquidityDeployerModule } from "../../interfaces/ILiquidityDeployerModule.sol";
import { IAlignmentVault } from "../../interfaces/IAlignmentVault.sol";
import { IMasterRegistry } from "../../master/interfaces/IMasterRegistry.sol";
import { IGlobalMessageRegistry } from "../../registry/interfaces/IGlobalMessageRegistry.sol";
import { IERC404StakingModule } from "../../interfaces/IERC404StakingModule.sol";
import {
    IInstanceLifecycle,
    STATE_BONDING,
    STATE_PAUSED,
    STATE_GRADUATED
} from "../../interfaces/IInstanceLifecycle.sol";
import { GatingScope } from "../../gating/IGatingModule.sol";

/**
 * @title ERC404BondingOps
 * @notice Externalized bodies for `ERC404BondingInstance`, reached only through the instance's
 *         `delegatecall`, so each body runs in the instance's own storage.
 * @dev Note:
 *      - Holds the reroll, tier, value-path and init/admin/setter bodies, keeping the instance under EIP-170.
 *      - Inherits the instance's `ERC404BondingStorage` base, so the layout is identical (CI-gated) and the
 *        DN404 `$`, Ownable owner and ReentrancyGuard slots resolve to the same fixed slots.
 *      - Declares no storage of its own: a state variable here would collide with the instance's layout.
 *      - `msg.sender` and `msg.value` survive the `delegatecall`, so `onlyOwner` and every staker-keyed
 *        module call resolve against the instance's caller.
 *      - Guards (`nonReentrant`, `onlyOwner`, the factory and owner-or-agent gates) live here only; the
 *        instance trampolines carry none, since guarding both ends would self-revert.
 */
contract ERC404BondingOps is ERC404BondingStorage {
    // ============ Reroll (delegatecall) ============

    /// @dev Rerolls the caller's NFTs through a coin round trip of `tokenAmount`, keeping every id in
    ///      `exemptedNFTIds` and every band NFT the caller owns. Reverts `TokenAmountMustRepresentNFT`
    ///      when `tokenAmount` covers no NFT beyond the exempted ones. Emits {RerollInitiated} and
    ///      {RerollCompleted}.
    ///
    ///      Note: The round trip would burn an unexempted band id into a `pendingEscrowRelease` claim, so
    ///      {_effectiveExemptions} protects every owned band. A protected band consumes one unit of
    ///      `tokenAmount`, as an explicit exemption does. Deliberate dissolution goes through {mintDown}.
    function rerollSelectedNFTs(uint256 tokenAmount, uint256[] calldata exemptedNFTIds) external nonReentrant {
        if (tokenAmount == 0) revert TokenAmountMustBePositive();
        if (balanceOf(msg.sender) < tokenAmount) revert InsufficientTokenBalance();

        // The effective list is used at every site below; reading calldata at any one site would
        // exempt an id on one leg and burn it on the other.
        uint256[] memory exempted = _effectiveExemptions(exemptedNFTIds);

        DN404Storage storage $ = _getDN404Storage();
        AddressData storage addressData = $.addressData[msg.sender];

        uint256 unitSize = _unit();
        uint256 exemptCount = exempted.length;
        if (tokenAmount < exemptCount * unitSize) revert TokenAmountMustRepresentNFT();

        uint256 rerollAmount = tokenAmount - (exemptCount * unit);
        // Round down: integer NFT count. A holder whose entire position is band NFTs lands here —
        // auto-exemption leaves no rerollable remainder — and reverts with their NFTs intact.
        if (rerollAmount / unit == 0) revert TokenAmountMustRepresentNFT();

        uint256 balanceBefore = addressData.balance;

        // The effective list, not the caller's: an indexer reading the caller's list would misreport
        // which ids were protected.
        emit RerollInitiated(msg.sender, tokenAmount, exempted);

        for (uint256 i = 0; i < exemptCount; i++) {
            _initiateTransferFromNFT(msg.sender, address(this), exempted[i], msg.sender);
        }

        _transfer(msg.sender, address(this), rerollAmount);

        bool originalSkipNFT = getSkipNFT(msg.sender);
        _setSkipNFT(msg.sender, false);
        _transfer(address(this), msg.sender, rerollAmount);
        _setSkipNFT(msg.sender, originalSkipNFT);

        for (uint256 i = 0; i < exemptCount; i++) {
            _initiateTransferFromNFT(address(this), msg.sender, exempted[i], address(this));
        }

        if (addressData.balance != balanceBefore) revert BalanceMismatchAfterReroll();

        emit RerollCompleted(msg.sender, tokenAmount);
    }

    /// @dev Returns `supplied` followed by every band id the caller owns that `supplied` does not name, or
    ///      `supplied` unchanged on an untiered instance.
    ///
    ///      Note: The dedupe is load-bearing: an id listed twice would be transferred out twice (the second
    ///      reverts) and would inflate `exemptCount` in the `tokenAmount` guard. Lives here, not in the
    ///      shared base, so it spends no `ERC404BondingInstance` EIP-170 headroom.
    function _effectiveExemptions(uint256[] calldata supplied) private view returns (uint256[] memory effective) {
        // Untiered instances structurally cannot hold a band id: one SLOAD, then out.
        if (tierBands.length == 0) return supplied;

        DN404Storage storage $ = _getDN404Storage();
        // Band ids live strictly above `idLimit` (`initTierBands` enforces it), so `id <= idLimit` is
        // ordinary and skips the band walk. The sealed `maxSupply / unit` is read, not live `totalSupply`:
        // graduation lowers live supply, but ordinary ids up to this ceiling stay outstanding.
        uint256 idLimit = maxSupply / _unit();

        uint256[] memory owned = _ownedIds(msg.sender, 0, type(uint256).max);
        uint256 suppliedLen = supplied.length;
        uint256 ownedLen = owned.length;

        // Over-allocate to the maximum possible length, fill, then shrink to the true count.
        effective = new uint256[](suppliedLen + ownedLen);
        for (uint256 i = 0; i < suppliedLen; i++) {
            effective[i] = supplied[i];
        }

        uint256 count = suppliedLen;
        for (uint256 i = 0; i < ownedLen; i++) {
            uint256 id = owned[i];
            if (id <= idLimit) continue; // ordinary id space — the O(1) early-out
            (bool isBand,,) = _bandOf(id); // the shared band walk
            if (!isBand) continue;
            bool alreadyNamed;
            for (uint256 j = 0; j < suppliedLen; j++) {
                if (supplied[j] == id) {
                    alreadyNamed = true;
                    break;
                }
            }
            if (alreadyNamed) continue;
            effective[count] = id;
            count++;
        }

        // Shrink in place: `count <= suppliedLen + ownedLen`, so this only narrows this function's allocation.
        /// @solidity memory-safe-assembly
        assembly {
            mstore(effective, count)
        }
    }

    // ============ Token Tiers (delegatecall) ============
    // A tier-N NFT is one DN404 unit of balance plus `(w_N - 1) * unit` of the holder's coin escrowed in
    // the instance. Both ops are an in-place id swap plus an escrow transfer: nothing is minted, burned or
    // taken from the curve, and `reserve` and `totalBondingSupply` are untouched. The buy cap is
    // counter-based, so escrow in the instance's balance cannot inflate the buyable pool.

    /// @dev Converts the caller's ordinary `tierZeroId` plus `(w_N - 1) * unit` of their coin, escrowed
    ///      here, into one band NFT of 1-based tier `tierN`. Reversed by {mintDown}. Reverts
    ///      `NotTierZeroId` unless the caller owns `tierZeroId`. Emits {MintedUp}.
    ///
    ///      Note: Pass a `tierZeroId` at a low index of the caller's `owned` array: the escrow leg burns
    ///      NFTs LIFO from the end, and a burned `tierZeroId` reverts the call.
    function mintUp(uint8 tierN, uint256 tierZeroId) external nonReentrant {
        (TierBand memory band, uint256 idx) = _bandOfTier(tierN);
        DN404Storage storage $ = _getDN404Storage();
        uint256 unitSize = _unit();

        // (a) `tierZeroId` must be an ordinary id. The ceiling is the sealed `maxSupply / unit`, not live
        //     `totalSupply`, which graduation lowers.
        if (tierZeroId == 0 || tierZeroId > maxSupply / unitSize) revert NotTierZeroId();

        uint256 escrowAmount = (uint256(band.weight) - 1) * unitSize;

        // (b) Escrow leg first, then re-read ownership. DN404 reconciles this transfer by burning the
        //     caller's NFTs LIFO off the tail of `owned[caller]`; swapping first would make the new band id
        //     the burn candidate and orphan its escrow. In this order the worst case is a clean revert.
        _transfer(msg.sender, address(this), escrowAmount);

        Uint32Map storage oo = $.oo;
        uint32 holderAlias = _get(oo, _ownershipIndex(tierZeroId));
        if ($.aliasToAddress[holderAlias] != msg.sender) revert NotTierZeroId();

        // (c) Pop a band id: LIFO of returned ids first, then the never-issued high-water cursor.
        uint256 bandId = _popBandId(idx, band);

        // (d) Swap the ids in place, mirroring `DN404._transferFromNFT`'s map writes. `ownedLength`,
        //     `balance` and `totalNFTSupply` are unchanged — one id leaves, one arrives.
        _swapOwnedId($, oo, msg.sender, holderAlias, tierZeroId, bandId);

        // (d2) Swap the band id into owned index 0, so a later debit's LIFO tail burn reaches it last.
        //      This protects the most recently moved band only: an earlier band is displaced to an
        //      interior slot, where a partial spend can burn it (its escrow is still credited via `_bandOf`).
        _moveOwnedIdToFront($, oo, msg.sender, holderAlias, bandId);

        // (e) Escrow accounting.
        totalTierEscrow += escrowAmount;

        // (f) ERC721 face: the tier-0 id burns, the band id mints.
        _logMirrorTransfer($, msg.sender, address(0), tierZeroId);
        _logMirrorTransfer($, address(0), msg.sender, bandId);
        emit MintedUp(msg.sender, tierN, tierZeroId, bandId);
    }

    /// @dev Inverse of {mintUp}: swaps the caller's `bandId` back to a free ordinary id and returns the
    ///      escrowed `(w_N - 1) * unit`, which re-mints tier-0 NFTs through DN404's own mint loop.
    ///      Reverts `NotBandId` unless the caller owns band id `bandId`. Emits {MintedDown}.
    function mintDown(uint256 bandId) external nonReentrant {
        if (!_tiersSealed) revert TiersNotConfigured();
        // `_bandOf` is the shared, non-reverting range walk in `ERC404BondingStorage`: the burn-safety
        // hook and `coinBalanceOf` resolve escrow with the same code, so the amount credited on a
        // burn cannot drift from the amount charged on a `mintUp`.
        (bool isBand, uint256 idx, uint256 weight) = _bandOf(bandId);
        if (!isBand) revert NotBandId();

        DN404Storage storage $ = _getDN404Storage();
        Uint32Map storage oo = $.oo;
        uint32 holderAlias = _get(oo, _ownershipIndex(bandId));
        if ($.aliasToAddress[holderAlias] != msg.sender) revert NotBandId();

        uint256 unitSize = _unit();
        // The sealed ceiling, not live supply, so the returned id is one {mintUp} would accept.
        uint256 idLimit = maxSupply / unitSize;
        uint256 tierZeroId = _nextFreeTierZeroId($, oo, idLimit);

        _swapOwnedId($, oo, msg.sender, holderAlias, bandId, tierZeroId);
        // Advance the mint cursor exactly as DN404's own mint loop does after consuming an id.
        $.nextTokenId = uint32(_wrapNFTId(tierZeroId + 1, idLimit));

        bandFreed[idx].push(uint32(bandId));

        uint256 escrowAmount = (weight - 1) * unitSize;
        totalTierEscrow -= escrowAmount;

        _logMirrorTransfer($, msg.sender, address(0), bandId);
        _logMirrorTransfer($, address(0), msg.sender, tierZeroId);

        // Release the escrow LAST: this is the leg that mints the caller's replacement tier-0 NFTs,
        // and it must see the swap already settled (`tierZeroId` marked owned + existing) so the mint
        // loop cannot hand out the very id we just installed.
        _transfer(address(this), msg.sender, escrowAmount);

        emit MintedDown(msg.sender, uint8(idx + 1), bandId, tierZeroId);
    }

    // ── Token Tiers internals ────────────────────────────────────────────────────────────────────

    /// @dev Resolve a 1-based tier number to its sealed band.
    function _bandOfTier(uint8 tierN) private view returns (TierBand memory band, uint256 idx) {
        if (!_tiersSealed) revert TiersNotConfigured();
        if (tierN == 0 || tierN > tierBands.length) revert InvalidBand();
        unchecked {
            idx = uint256(tierN) - 1;
        }
        band = tierBands[idx];
    }

    /// @dev Per-band LIFO free list, then the high-water cursor. O(1), never scans.
    function _popBandId(uint256 idx, TierBand memory band) private returns (uint256 bandId) {
        uint32[] storage freed = bandFreed[idx];
        uint256 n = freed.length;
        if (n != 0) {
            unchecked {
                bandId = freed[n - 1];
            }
            freed.pop();
        } else {
            uint256 cursor = bandNextFree[idx];
            if (cursor > band.idEnd) revert BandExhausted();
            bandId = cursor;
            unchecked {
                bandNextFree[idx] = cursor + 1;
            }
        }
    }

    /// @dev Replaces `oldId` with `newId` in the same slot of `holder`'s owned array: the map writes of
    ///      `DN404._transferFromNFT` without the balance legs, so `ownedLength == balance / unit` holds.
    function _swapOwnedId(
        DN404Storage storage $,
        Uint32Map storage oo,
        address holder,
        uint32 holderAlias,
        uint256 oldId,
        uint256 newId
    ) private {
        uint32 slot = _get(oo, _ownedIndex(oldId));
        _set($.owned[holder], slot, uint32(newId));
        _setOwnerAliasAndOwnedIndex(oo, newId, holderAlias, slot);
        _setOwnerAliasAndOwnedIndex(oo, oldId, 0, 0);
        if (_useExistsLookup()) {
            _set($.exists, oldId, false);
            _set($.exists, newId, true);
        }
        if (_get($.mayHaveNFTApproval, oldId)) {
            _set($.mayHaveNFTApproval, oldId, false);
            delete $.nftApprovals[oldId];
        }
    }

    /// @dev Moves `id` to index 0 of `holder`'s owned array by swapping it with the id there.
    ///
    ///      Note: DN404 burns ids LIFO off the tail on every debit, so index 0 survives any partial spend;
    ///      the final unit of a full spend still burns it. Both ids' `oo` owned-index entries are
    ///      rewritten, since DN404 trusts `oo` absolutely.
    function _moveOwnedIdToFront(
        DN404Storage storage $,
        Uint32Map storage oo,
        address holder,
        uint32 holderAlias,
        uint256 id
    ) private {
        uint32 slot = _get(oo, _ownedIndex(id));
        if (slot == 0) return;

        Uint32Map storage ownedIds = $.owned[holder];
        uint256 displacedId = _get(ownedIds, 0);

        _set(ownedIds, 0, uint32(id));
        _set(ownedIds, slot, uint32(displacedId));

        _setOwnerAliasAndOwnedIndex(oo, id, holderAlias, 0);
        _setOwnerAliasAndOwnedIndex(oo, displacedId, holderAlias, slot);
    }

    /// @dev Returns the next free ordinary id, found as DN404's mint loop finds one and bounded by the
    ///      sealed `idLimit`, so band ids are never seen.
    ///
    ///      Note: Terminates while a band NFT is outstanding: total balance is at most `idLimit` units and a
    ///      band NFT costs a unit while holding an id above `idLimit`, so some id in `[1..idLimit]` is free.
    function _nextFreeTierZeroId(DN404Storage storage $, Uint32Map storage oo, uint256 idLimit)
        private
        view
        returns (uint256 id)
    {
        id = _wrapNFTId($.nextTokenId, idLimit);
        while (_get(oo, _ownershipIndex(id)) != 0) {
            id = _useExistsLookup()
                ? _wrapNFTId(_findFirstUnset($.exists, id + 1, idLimit), idLimit)
                : _wrapNFTId(id + 1, idLimit);
        }
    }

    /// @dev Emits one ERC721 {Transfer} on the mirror through `logDirectTransfer(address,address,uint256[])`
    ///      (selector 0x144027d3), as DN404's private `_directLogsSend` does. The mirror accepts it only
    ///      from its `baseERC20`, this instance under delegatecall. Reverts `TierOpFailed` on failure.
    function _logMirrorTransfer(DN404Storage storage $, address from, address to, uint256 id) private {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        (bool ok, bytes memory ret) = $.mirrorERC721.call(abi.encodeWithSelector(0x144027d3, from, to, ids));
        if (!ok || ret.length != 32 || abi.decode(ret, (uint256)) != 1) revert TierOpFailed();
    }

    // ============ Value paths (delegatecall) ============
    // Every dependency below is shared storage in the base; Ops has no constructor and no immutables.

    /// @dev Transfers one NFT's worth of coin (`unit`) to the caller for free, once per address, while the
    ///      curve is open. `gatingData` goes to the gating module unless its scope is `PAID_ONLY`.
    ///      Emits {FreeMintClaimed}.
    // slither-disable-next-line reentrancy-no-eth
    function claimFreeMint(bytes calldata gatingData) external nonReentrant {
        if (freeMintAllocation == 0) revert FreeMintDisabled();
        // Free mints are part of the bonding curve: once graduated the curve is closed, so a claim
        // would mint tokens against a drained curve / already-deployed pool.
        if (graduated) revert BondingEnded();
        // Free mints are part of the curve, not a pre-sale: no claim before it opens (the same open
        // reference the buy/graduation paths use).
        if (bondingOpenTime == 0) revert BondingNotConfigured();
        if (block.timestamp < bondingOpenTime) revert TooEarly();
        if (freeMintClaimed[msg.sender]) revert FreeMintAlreadyClaimed();
        if (freeMintsClaimed >= freeMintAllocation) revert FreeMintExhausted();

        if (address(gatingModule) != address(0) && gatingActive && gatingScope != GatingScope.PAID_ONLY) {
            // Single curve → editionId 0.
            (bool allowed, bool permanent) = gatingModule.canMint(msg.sender, 0, unit, bondingOpenTime, gatingData);
            if (!allowed) revert GatingNotAllowed();
            if (permanent) gatingActive = false;
            gatingModule.onMint(msg.sender, 0, unit);
        }

        freeMintClaimed[msg.sender] = true;
        freeMintsClaimed++;
        _transfer(address(this), msg.sender, unit);
        emit FreeMintClaimed(msg.sender);
    }

    /// @dev Pulls fees from every vault of this instance and, while staking is active, streams the ETH
    ///      delta to stakers and books it in `stakingReserve`. Only the owner.
    // slither-disable-next-line calls-loop,unused-return
    function claimAllFees() external onlyOwner nonReentrant {
        uint256 before = address(this).balance;
        address[] memory allVaults = _instanceVaults();
        for (uint256 i = 0; i < allVaults.length; i++) {
            // A vault with no pull-claim model reverts `NotSupported()`; skip it so it cannot block the sweep.
            try IAlignmentVault(payable(allVaults[i])).claimFees() { } catch { }
        }
        if (stakingActive) {
            address sm = address(stakingModule); // cache: one SLOAD for the module calls below
            uint256 delta = address(this).balance - before;
            // A revoked instance is not credited: the module's `onlyRegisteredInstance` gate would revert
            // the whole sweep. The delta stays as surplus, recoverable through {withdrawDust}.
            bool credited = delta != 0 && masterRegistry.isRegisteredInstance(address(this));
            if (credited) {
                IERC404StakingModule(sm).recordFeesReceived(delta);
            }
            // Single round-trip: settle the stream, read totalStaked for the credit guard, and release
            // any un-accruable stream leak (ETH a prior stream scheduled during a zero-stake gap that
            // no staker can accrue). One call keeps the instance under EIP-170.
            (uint256 totalStaked, uint256 leaked) = IStakingTotals(sm).settleAndReleaseLeak();
            // Credit `stakingReserve` only when the delta was streamed and has stakers to accrue it;
            // otherwise it stays recoverable by {withdrawDust}. `delta` over-estimates the liability
            // (the module truncates rewardPerToken), the safe direction.
            if (credited && totalStaked != 0) {
                stakingReserve += delta;
            }
            // Debit the released leak so it drops out of `stakingReserve` and withdrawDust can sweep it.
            // `_debitStakingReserve` clamps, so a 0 leak (a live staker still accruing) is a no-op.
            _debitStakingReserve(leaked);
        }
    }

    /// @dev Sends the owner the instance's ETH above `reserve + stakingReserve`. Only the owner.
    ///      Reverts `NothingToWithdraw` when there is no surplus.
    ///
    ///      Note: `reserve` backs sell refunds and `stakingReserve` is owed to stakers; neither is swept.
    function withdrawDust() external onlyOwner nonReentrant {
        uint256 bal = address(this).balance;
        uint256 locked = reserve + stakingReserve;
        // Guard against underflow: never withdraw if balance is at/below the locked liabilities.
        if (bal <= locked) revert NothingToWithdraw();
        uint256 surplus = bal - locked;
        (bool ok,) = payable(owner()).call{ value: surplus }("");
        if (!ok) revert WithdrawFailed();
    }

    /// @notice Stake `amount` tokens. Tokens are held by this contract while staked.
    function stake(uint256 amount) external nonReentrant {
        if (!stakingActive) revert StakingModuleNotSet();
        _transfer(msg.sender, address(this), amount);
        stakingModule.recordStake(msg.sender, amount);
        emit Staked(msg.sender, amount);
    }

    /// @notice Unstake `amount` tokens and auto-claim any pending ETH rewards.
    function unstake(uint256 amount) external nonReentrant {
        if (!stakingActive) revert StakingModuleNotSet();
        uint256 rewardAmount = stakingModule.recordUnstake(msg.sender, amount);
        _transfer(address(this), msg.sender, amount);
        if (rewardAmount > 0) {
            _debitStakingReserve(rewardAmount);
            SmartTransferLib.smartTransferETH(msg.sender, rewardAmount, weth);
        }
        emit Unstaked(msg.sender, amount, rewardAmount);
    }

    /// @notice Claim pending ETH staking rewards without unstaking.
    function claimStakingRewards() external nonReentrant {
        if (!stakingActive) revert StakingModuleNotSet();
        uint256 rewardAmount = stakingModule.computeClaim(msg.sender);
        _debitStakingReserve(rewardAmount);
        SmartTransferLib.smartTransferETH(msg.sender, rewardAmount, weth);
        emit StakingRewardsClaimed(msg.sender, rewardAmount);
    }

    // ============ Graduation (delegatecall) ============

    /**
     * @dev Graduates the collection: opens the venue pool at the curve's marginal price, settles the raise
     *      through the deployer module and burns the coin the pool does not take. Owner or agent, once,
     *      after the bonding open time and with a non-zero raise. Emits {GraduationEthDiverted} and
     *      {LiquidityDeployed}.
     *
     *      Note:
     *      - The coin side is sized at the price the curve reached, `p(S) = kCoeff / ((poleWad - s) *
     *        normalizationFactor)`, not from the create-time `liquidityReserve`, so a partial raise never
     *        opens the pool below the last curve price. A full sale reproduces `liquidityReserve`.
     *      - When parity costs more coin than the instance holds, the ETH is clamped, never the price; the
     *        unplaced LP-share ETH rides the module's 80/19/1 split beside the carve.
     *      - Coin the pool does not take is burned: after `graduated` no path can move it, and returning
     *        it to the creator would pay them for cutting the sale early.
     *      - `carveRequestBps` is the share of the carve allowance the creator takes. From an agent it is
     *        floored at `declaredMaxAllowanceBps` (a floor, since a one-bps request forfeits as much as
     *        zero), so only the owner can waive the creator's carve.
     */
    // slither-disable-next-line reentrancy-eth,timestamp,reentrancy-events
    function deployLiquidity(uint256 carveRequestBps) external nonReentrant {
        _requireOwnerOrAgent();
        if (bondingOpenTime == 0) revert BondingNotConfigured();
        if (block.timestamp < bondingOpenTime) revert TooEarly();
        if (graduated) revert AlreadyDeployed();
        if (reserve == 0) revert NoReserve();

        // CEI: capture and zero reserve before external calls
        uint256 ethToSend = reserve;
        reserve = 0;
        bondingActive = false;

        // The LP share and carve clamp of `splitGraduation`, from the primitive the deployer module uses,
        // so the two agree on the pool's ETH.
        uint256 lp = RevenueSplitLib.split(ethToSend).remainder;
        // Floor an agent's request at the declared allowance; past `_requireOwnerOrAgent`, any caller
        // that is not the owner is an agent.
        uint256 carveBps = carveRequestBps;
        if (msg.sender != owner()) {
            uint256 declaredBps = declaredMaxAllowanceBps;
            if (carveBps < declaredBps) carveBps = declaredBps;
        }
        // A renounced launch has no creator, and the deployer module then zeroes the diverted leg
        // (`LiquidityDeployerModule._computeAmounts`); sizing against a carve here would open the pool
        // above the curve's last price. Reachable through a pre-configured agent.
        uint256 carveEth = owner() == address(0) ? 0 : _effectiveCarve(ethToSend, carveBps);
        if (carveEth > lp) carveEth = lp;

        (uint256 tokensForPool, uint256 ethForPool) = _sizePoolAtCurvePrice(lp - carveEth);

        // LP-share ETH the clamp could not place joins the carve on the module's 80/19/1 split, as its own
        // `DeployParams` leg so `CreatorCarvePaid` reports the creator's request alone.
        // `carveEth + excessEth == lp - ethForPool <= lp`, so `splitGraduation`'s re-clamp never engages.
        uint256 excessEth = lp - carveEth - ethForPool;

        _markGraduationCounterpartiesSkipNFT();
        _transfer(address(this), address(liquidityDeployer), tokensForPool);

        liquidityDeployer.deployLiquidity{ value: ethToSend }(
            ILiquidityDeployerModule.DeployParams({
                ethReserve: ethToSend,
                tokenReserve: tokensForPool,
                protocolTreasury: protocolTreasury,
                vault: address(vault),
                token: address(this),
                instance: address(this),
                creator: owner(),
                carveEth: carveEth,
                excessEth: excessEth
            })
        );

        // Second burn pass: coin the venue declined and the deployer module returned (a pool already
        // initialized off the graduation price takes one side in full). `_placeableCoin` nets out
        // custodial coin, so this reaches only what came back.
        uint256 declined = _placeableCoin();
        if (declined != 0) {
            _burn(address(this), declined);
            emit GraduationResidueBurned(declined);
        }

        graduated = true;
        emit GraduationEthDiverted(ethForPool, excessEth, carveEth);
        emit LiquidityDeployed(address(liquidityDeployer), tokensForPool, ethToSend);
        emit IInstanceLifecycle.StateChanged(STATE_GRADUATED);
    }

    /// @dev Returns the pool's coin side and the ETH that buys it at the curve's marginal price at
    ///      `totalBondingSupply`, with `ethToPool <= ethForPool`, and burns the rest of the placeable coin.
    ///      Reverts `NothingForPool` when no coin can be placed. Emits {GraduationSupplyBurned}.
    ///
    ///      Note: Tokens round down and a clamped ETH side rounds up, so neither branch opens the pool
    ///      under the curve.
    function _sizePoolAtCurvePrice(uint256 ethForPool) private returns (uint256 tokensForPool, uint256 ethToPool) {
        BondingCurveMath.Params memory c = curveParams;
        // The library's own floor: supply is normalized by truncating division everywhere it is read.
        uint256 sWad = totalBondingSupply / c.normalizationFactor;
        if (sWad >= c.poleWad) revert NothingForPool();
        // 1 / p(S), scaled: tokens per wei = (poleWad - s) * normalizationFactor / kCoeff.
        uint256 inversePriceNum = (c.poleWad - sWad) * c.normalizationFactor;

        uint256 available = _placeableCoin();
        uint256 want = FixedPointMathLib.fullMulDiv(ethForPool, inversePriceNum, c.kCoeff);

        if (want <= available) {
            // Parity is affordable: the pool takes the full LP-share ETH and the coin that price buys.
            tokensForPool = want;
            ethToPool = ethForPool;
        } else {
            // Parity costs more coin than the instance holds. Clamp the ETH, never the parity.
            tokensForPool = available;
            ethToPool = FixedPointMathLib.fullMulDivUp(available, c.kCoeff, inversePriceNum);
        }

        // Nothing to open a pool with — a raise too small to buy one base unit at the curve's price, or
        // a carve that consumed the entire LP share. Refuse before any coin is destroyed.
        if (tokensForPool == 0) revert NothingForPool();

        uint256 burned = available - tokensForPool;
        if (burned != 0) _burn(address(this), burned);
        emit GraduationSupplyBurned(available, tokensForPool, burned);
    }

    /// @dev Returns the coin this instance is free to place at graduation, read off the live balance net
    ///      of custodial coin (staked coin, tier escrow, released but unpulled escrow), which stays owed to
    ///      holders after graduation.
    function _placeableCoin() private view returns (uint256) {
        uint256 custodial = totalTierEscrow + totalPendingEscrowRelease;
        if (stakingActive) custodial += IStakingTotals(address(stakingModule)).totalStaked(address(this));
        uint256 bal = balanceOf(address(this));
        return bal > custodial ? bal - custodial : 0;
    }

    /// @dev Marks the deployer module NFT-skipping, permanently, before the pool's coin side moves.
    ///
    ///      Note: This instance's `_skipNFTDefault` is false for every address, so without the flag the
    ///      module is minted one id per unit and burns them on the settle leg, a cost that scales with the
    ///      collection. The venue's own counterparties are flagged by the module (`markGraduationSkipNFT`).
    function _markGraduationCounterpartiesSkipNFT() private {
        _setSkipNFT(address(liquidityDeployer), true);
    }

    /// @dev Returns the carve ETH for `raise` and `carveRequestBps`, or zero without calling the factory
    ///      when the request, the declared allowance or the raise is zero. Mirrors the instance's `previewCarve`.
    function _effectiveCarve(uint256 raise, uint256 carveRequestBps) private view returns (uint256) {
        uint256 declared = declaredMaxAllowanceBps;
        if (carveRequestBps == 0 || declared == 0 || raise == 0) return 0;
        return ICarveParamsSource(factory).effectiveCarveEth(raise, declared, carveRequestBps);
    }

    // ============ Config paths (delegatecall) ============
    // No value moves on these paths. `migrateVault`, `initialize` and `initializeMetadata` stay in the
    // instance.

    /// @dev Field-for-field mirror of `ERC404BondingInstance.ProtocolParams`, so `initializeProtocol` has the
    ///      same selector on both. Not hoisted into the base: Solidity does not expose an inherited struct
    ///      through the derived contract's name. `ERC404OpsSelectorParity.t.sol` pins the selectors equal.
    struct ProtocolParams {
        address globalMessageRegistry;
        address protocolTreasury;
        address masterRegistry;
        uint256 bondingFeeBps;
        address weth;
    }

    /**
     * @notice Set protocol params. Called by factory immediately after initialize().
     */
    function initializeProtocol(ProtocolParams calldata protocol) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (!_initialized) revert NotInitialized();

        if (protocol.globalMessageRegistry == address(0)) revert InvalidGlobalMessageRegistry();

        masterRegistry = IMasterRegistry(protocol.masterRegistry);
        globalMessageRegistry = IGlobalMessageRegistry(protocol.globalMessageRegistry);
        protocolTreasury = protocol.protocolTreasury;
        weth = protocol.weth;
        bondingFeeBps = protocol.bondingFeeBps;
    }

    /// @notice Update the per-token base URI consumed by `tokenURI(tokenId)`.
    function setMetadataURI(string calldata uri) external {
        _requireOwnerOrAgent();
        metadataURI = uri;
    }

    /// @notice Update the collection-level ERC-7572 `contractURI`, read by marketplaces and
    ///         `QueryAggregator`. Same owner-or-agent gate as `setMetadataURI`.
    function setContractURI(string calldata uri) external {
        _requireOwnerOrAgent();
        contractURI = uri;
    }

    /// @notice Set free mint params. Called by factory once after initialize().
    /// @param allocation NFT count reserved for free claims (0 = disabled).
    /// @param scope      Controls which entry points the gating module guards.
    function initializeFreeMint(uint256 allocation, GatingScope scope) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (_freeMintInitialized) revert AlreadyInitialized();
        _freeMintInitialized = true;
        freeMintAllocation = allocation;
        gatingScope = scope;
    }

    /// @dev Seals the Token Tiers ladder: `bands[i]` is tier `i + 1`, ascending, non-overlapping and
    ///      strictly above `idLimit`, with strictly increasing weights `>= 2` and at most `idLimit / weight`
    ///      ids each. Factory-only, once. Reverts `InvalidBand` otherwise. Emits {TierBandsSealed}.
    ///
    ///      Note: Set-once, since changed weights would reprice every outstanding band NFT. Bands above
    ///      `idLimit` are unreachable by DN404's auto-mint, and the burn-safety hook's early-out and
    ///      `(weight - 1)` escrow arithmetic rely on these checks. A band capped below `idLimit / weight`
    ///      can sell out, so `BandExhausted` is reachable on it. `idEnd` is a `uint32`, so DN404's id
    ///      ceiling holds by width; `ERC404Factory` rejects a derived range that overflows it.
    function initTierBands(TierBand[] calldata bands) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (_tiersSealed) revert AlreadyInitialized();
        if (unit == 0) revert NotInitialized();
        _tiersSealed = true;

        uint256 n = bands.length;
        if (n == 0) revert InvalidBand();
        uint256 idLimit = maxSupply / unit; // the sealed ceiling: DN404's idLimit at create
        uint256 prevEnd = idLimit; // bands start strictly above the ordinary id space
        uint256 prevWeight = 1; // w_0
        for (uint256 i = 0; i < n; i++) {
            uint256 idStart = bands[i].idStart;
            uint256 idEnd = bands[i].idEnd;
            uint256 weight = bands[i].weight;
            if (idStart <= prevEnd) revert InvalidBand();
            if (weight <= prevWeight) revert InvalidBand();
            if (idEnd < idStart) revert InvalidBand();
            uint256 maxSize = idLimit / weight; // round down: a band never over-promises ids
            if (maxSize == 0) revert InvalidBand();
            uint256 actual = idEnd - idStart + 1;
            if (actual > maxSize) revert InvalidBand();
            tierBands.push(bands[i]);
            bandNextFree[i] = idStart;
            prevEnd = idEnd;
            prevWeight = weight;
        }
        emit TierBandsSealed(n);
    }

    /// @notice Wire in a staking module. Called by factory after masterRegistry.registerInstance.
    ///         The module is dormant until the owner calls activateStaking().
    function initializeStaking(address _stakingModule) external {
        if (msg.sender != factory) revert OnlyFactory();
        stakingModule = IERC404StakingModule(_stakingModule);
    }

    /// @notice Wire a keyed module pointer (e.g. METADATA_RESOLVER). Factory-only, set-once per role, so
    ///         the resolution mechanism is sealed at construction. The factory registry-validates `m`;
    ///         the read path stays defensive (try/catch).
    function initModule(bytes32 role, address m) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (modules[role] != address(0)) revert ModuleAlreadySet();
        modules[role] = m;
        emit ModuleSet(role, m);
    }

    /// @notice Toggle agent delegation for this instance
    function setAgentDelegation(bool enabled) external {
        if (msg.sender != owner()) revert InvalidOwner();
        agentDelegationEnabled = enabled;
        emit AgentDelegationChanged(enabled);
    }

    /// @notice Called by factory to enable delegation for agent-created instances
    function setAgentDelegationFromFactory() external {
        if (msg.sender != factory) revert OnlyFactory();
        agentDelegationEnabled = true;
    }

    /// @dev Sets `bondingOpenTime` to the future `timestamp`. Owner or agent. Emits {BondingOpenTimeSet}.
    ///
    ///      Note: Re-checks a stored maturity, since moving the open time moves the window
    ///      {setBondingMaturityTime} bounded; a violation reverts rather than clearing the maturity.
    // slither-disable-next-line timestamp
    function setBondingOpenTime(uint256 timestamp) external {
        _requireOwnerOrAgent();
        if (timestamp <= block.timestamp) revert TimeMustBeInFuture();
        uint256 maturity = bondingMaturityTime;
        if (maturity != 0) {
            // Same two bounds `setBondingMaturityTime` applies, read from the other side of the pair.
            if (maturity <= timestamp) revert MaturityMustBeAfterOpenTime();
            if (maturity - timestamp > MAX_BONDING_DURATION) revert MaturityTooFarAfterOpenTime();
        }
        bondingOpenTime = timestamp;
        emit BondingOpenTimeSet(timestamp);
    }

    /// @dev Sets `bondingMaturityTime` to `timestamp`, after `bondingOpenTime` and at most
    ///      `MAX_BONDING_DURATION` past it. Owner or agent. Emits {BondingMaturityTimeSet}.
    ///
    ///      Note: Bounded at the writer because the app and on-chain readers take the field as a real
    ///      date; `DeployBondEscrow.forfeit` does not read it.
    // slither-disable-next-line timestamp
    function setBondingMaturityTime(uint256 timestamp) external {
        _requireOwnerOrAgent();
        if (timestamp <= block.timestamp) revert TimeMustBeInFuture();
        if (bondingOpenTime == 0) revert OpenTimeMustBeSetFirst();
        if (timestamp <= bondingOpenTime) revert MaturityMustBeAfterOpenTime();
        if (timestamp - bondingOpenTime > MAX_BONDING_DURATION) revert MaturityTooFarAfterOpenTime();
        bondingMaturityTime = timestamp;
        emit BondingMaturityTimeSet(timestamp);
    }

    /// @dev Sets `bondingActive`; activation reverts once graduated. Owner or agent. Emits
    ///      {BondingActiveChanged} and `IInstanceLifecycle.StateChanged`, the latter through the qualified
    ///      emit form, since Ops does not inherit the interface.
    function setBondingActive(bool _active) external {
        _requireOwnerOrAgent();
        if (bondingOpenTime == 0) revert OpenTimeNotSet();
        if (_active && graduated) revert CannotActivateAfterLiquidityDeployed();
        bondingActive = _active;
        emit BondingActiveChanged(_active);
        emit IInstanceLifecycle.StateChanged(_active ? STATE_BONDING : STATE_PAUSED);
    }

    /// @notice Activate staking for this instance. Irreversible. Requires stakingModule to be set.
    /// @dev Reverts `NoFeeClaimingVault` when every registered vault lacks a pull-claim model: the staking
    ///      stream is fed only by the {claimAllFees} pull, so such a set could never pay stakers. A
    ///      fee-pushing vault registered beside it makes the call succeed. An empty set is not refused.
    function activateStaking() external {
        _requireOwnerOrAgent();
        if (address(stakingModule) == address(0)) revert StakingModuleNotSet();
        if (stakingActive) revert StakingAlreadyActive();
        if (_vaultSetCannotFundStaking()) revert NoFeeClaimingVault();
        stakingActive = true;
        stakingModule.enableStaking();
        emit StakingActivated(address(stakingModule));
    }

    /// @dev Returns the instance's registered vault set; one accessor for {claimAllFees} and
    ///      {_vaultSetCannotFundStaking}, saving bytes near EIP-170.
    function _instanceVaults() internal view returns (address[] memory) {
        return masterRegistry.getInstanceVaults(address(this));
    }

    /// @dev Gas for one vault's `claimFees()` probe, sized for an immediate `NotSupported()` revert.
    uint256 private constant _PROBE_GAS = 50_000;

    /// @dev True when the instance has a registered vault set and every vault answers a `staticcall` of
    ///      `claimFees()` with `NotSupported()`; any other outcome counts as a fee source.
    ///
    ///      Note: The gas cap is load-bearing: a funded vault moving ETH in a static context halts and
    ///      consumes all forwarded gas. An out-of-gas probe reads as a source, so activation proceeds, and
    ///      `NotSupported` is a first-statement revert the cap cannot cut short.
    // slither-disable-next-line calls-loop,low-level-calls
    function _vaultSetCannotFundStaking() internal view returns (bool) {
        address[] memory allVaults = _instanceVaults();
        for (uint256 i = 0; i < allVaults.length; i++) {
            (bool ok, bytes memory ret) =
                allVaults[i].staticcall{ gas: _PROBE_GAS }(abi.encodeWithSelector(IAlignmentVault.claimFees.selector));
            if (ok || ret.length < 4 || bytes4(ret) != NotSupported.selector) return false;
        }
        return allVaults.length != 0;
    }

    // ============ DN404 concrete stubs ============
    // DN404 leaves these abstract; Ops is never a token surface, so the stubs are never observed.

    function name() public view virtual override returns (string memory) {
        return "";
    }

    function symbol() public view virtual override returns (string memory) {
        return "";
    }

    function _tokenURI(uint256) internal view virtual override returns (string memory) {
        return "";
    }

    /// @dev Matches `ERC404BondingInstance`'s override, so {mintDown}'s escrow release mints NFTs to a
    ///      contract holder as the instance would (DN404's default skips any address with code).
    function _skipNFTDefault(address) internal pure virtual override returns (bool) {
        return false;
    }
}
