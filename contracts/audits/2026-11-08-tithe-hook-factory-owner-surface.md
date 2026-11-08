# UniTitheHookFactory — owner-settable surface audit

**Date:** 2026-11-08
**Scope:** `src/factories/erc404/hooks/UniTitheHookFactory.sol` — the `Ownable` base, `hookOwner`
storage, `setHookOwner`, and the `HookOwnerUpdated` event, all added by `47548592` (2026-09-23).
Plus the two places that read or write this surface: `script/MigrateOwnership.s.sol`'s D6 step and
read-back, and the storage-layout assumption in `test/factories/erc404/hooks/HookMineScanStart.t.sol`.
**Base:** `audit-hook-factory-owner-surface-20261108`, cut from `main` at `7c8ddf25`.
**Method:** read the contract, the migration script, and every existing test that touches
`hookOwner`/`setHookOwner`; checked the result against the 2026-09-17 pre-testnet audit, which
predates `47548592` and so never looked at this surface.

This closes the gap the 2026-09-17 report left open at `audits/2026-09-17-pre-testnet.md:197-207`:
`UniTitheHookFactory` was named there only as "the one unnamed contract with a permissionless entry
point that deploys fee-taking code" (`deployHook`), scoped to the mining/idempotency surface. The
owner surface below did not exist yet — the contract was not `Ownable` at all until six days after
that report's base commit.

---

## 1. Why the surface exists

`UniTitheHookFactory.deployHook` stamps a `hookOwner` address into every `UniAlignmentV4Hook` it
deploys; that address holds `setLpFeeRate` and `rescueQueuedFees` on the hook for the hook's whole
life, fixed at the hook's own construction — the factory has no way to reach back into a deployed
hook afterwards. Before `47548592`, `hookOwner` was an immutable set to the deploying EOA and the
factory was not `Ownable`, so `MigrateOwnership`'s governance handover had no path to move it: every
hook ever deployed would carry the deployer key on its fee rate and its queued-fee rescue, forever,
past the handover. `47548592` made the factory `Ownable` and `hookOwner` owner-settable via
`setHookOwner`, with a `HookOwnerUpdated` event, and taught `MigrateOwnership` to re-point it (D6)
while the deployer still owns the factory, and to read it back in `_verify`.

`hookOwner` is baked into the init-code hash `deployHook` mines against (one of ten constructor
arguments), so changing it changes the identity of hooks produced from then on — a hook mined under
the old value stays adoptable under its own `deployedHook` key, and a hook already deployed keeps
the owner it was built with. This is the correct shape: it is explicitly documented in the contract
and exercised by `test/script/MigrateOwnershipTest.t.sol:492-496`'s scope note.

## 2. What was checked, and found correct

- **`setHookOwner`** — `onlyOwner`, rejects `address(0)` with `InvalidAddress`, emits
  `HookOwnerUpdated(hookOwner, newHookOwner)` before writing the new value. No reentrancy surface
  (no external call). Correct.
- **`HookOwnerUpdated`** — both `address` parameters indexed, emitted with `(address(0), _hookOwner)`
  at construction and `(old, new)` on every `setHookOwner` call, so a single topic filter sees every
  change including the first. Correct.
- **Defense in depth on the stamped value** — `UniAlignmentV4Hook`'s own constructor independently
  null-checks `_owner` (`UniAlignmentV4Hook.sol:172`), so even a hypothetical zero `hookOwner` reaching
  `deployHook` would still revert at the hook's own construction, not just the factory's setter.
- **The migration (D6)** — `MigrateOwnership._migrate` calls `setHookOwner(timelock)` while the
  deployer still owns the factory, before the factory's own single-step `transferOwnership`, and
  `_verify` reads `hookOwner() == timelock` back. Both the happy path and the half-migrated case (the
  stamp moved but not re-verified, or vice versa) are driven through the real `deployHook` — not a
  hand-placed hook — in `test/script/MigrateOwnershipTest.t.sol`:
  `test_titheHookFactory_startsOwnedByAndStampingTheDeployer`,
  `test_titheHookFactory_bothHalvesMoveToTheTimelock`,
  `test_afterTheHandoverOnlyTheTimelockOwnsADeployedHook`,
  `test_verify_refusesAFactoryThatStillStampsTheDeployer`. All four pass on this branch.
- **The storage-layout assumption** — `hookOwner` took over slot 0 from the old immutable, pushing
  `deployedHook`'s base slot to 1. `test/factories/erc404/hooks/HookMineScanStart.t.sol:52-57`
  documents and asserts the slot directly (`vm.load` against the computed mapping slot) before an
  adoption-mapping wipe, specifically so a future layout change fails loudly there rather than turning
  the surrounding tests into silent no-ops. Passes on this branch.
- **The conditional-migration guard** — a network with no Uni rail has no factory to migrate, and one
  that has it cannot skip the step by leaving `UNI_TITHE_HOOK_FACTORY` unset:
  `_uniTitheHookFactory()` asserts the pair. Covered by
  `test_titheHookFactoryIsOptionalWhereThereIsNoUniRail`,
  `test_migrate_refusesWhenTheTitheHookFactoryIsUnsetOnAUniRailNetwork`,
  `test_plainOwnableList_refusesWhenTheTitheHookFactoryIsUnsetOnAUniRailNetwork`,
  `test_verify_refusesWhenTheTitheHookFactoryIsUnsetOnAUniRailNetwork`. All pass.

## 3. Findings

### LOW — `UniTitheHookFactory` sat outside the project's own no-renounce policy

**`src/factories/erc404/hooks/UniTitheHookFactory.sol:39`** (as it stood before this branch).

The factory extended plain Solady `Ownable`, whose public `renounceOwnership()` is reachable by the
owner with no override. The project already has a named policy against exactly this shape:
`src/shared/SafeOwnable.sol`, introduced on `87705f24` (2026-09-17 — the same day as the pre-testnet
audit, as its fix for that report's L-3) for "contracts that must never become ownerless", and used
by every vault factory (`UniAlignmentVaultFactory`, `ZAMMAlignmentVaultFactory`,
`AlignmentEndowmentVaultFactory`) for the identical reason: the factory's owner is the only address
that can ever move a capability the factory alone gates, and an ownerless factory can never move it
again.

`UniTitheHookFactory` is that shape. A renounce — accidental (run before `MigrateOwnership`, which is
non-atomic and deployer-broadcast) or deliberate — freezes `hookOwner` at whatever it last was, with
no address left able to call `setHookOwner`. If that happens before the handover, every hook this
factory deploys from then on stamps the deployer EOA as its permanent `setLpFeeRate` /
`rescueQueuedFees` holder, with no governance path to ever move it — the exact failure `47548592`
was written to close, reopened by the one guard `47548592` didn't carry over.

`47548592` landed six days after `SafeOwnable` existed and did not use it; this is a gap, not a
design choice — no ruling defends a renounce path for this contract, and the contract's own docstring
says the opposite ("hookOwner is owner-settable state, moved only by this factory's owner").

Low, not Medium or High, for the same reason the original L-3 was Low: it requires owner intent
(the T0 boundary is trusted to be honest but not infallible; this is a mistake class, not a theft
class) and nothing downstream of it moves user funds — `deployHook` stays permissionless and
unaffected, and already-deployed hooks are untouched regardless.

**Fixed on this branch.** `UniTitheHookFactory` now extends `SafeOwnable` in place of `Ownable`
(same single-step `transferOwnership`, `renounceOwnership` reverts `RenounceDisabled`). The two
`@dev` comments describing the ownership model were updated to match. No behavior change to
`deployHook`, `setHookOwner`, the event, or `MigrateOwnership` — `SafeOwnable` *is* `Ownable` with one
function overridden, so every existing call site and test keeps working unchanged.

### INFO — `setHookOwner`'s own revert path and event were untested in isolation

Before this branch, `setHookOwner(address(0))` reverting `InvalidAddress`, and `HookOwnerUpdated`
being emitted with the right topics on both the constructor and `setHookOwner`, were not directly
exercised anywhere in the suite. The behavior was never wrong — `MigrateOwnershipTest.t.sol` already
proves `setHookOwner` moves the value correctly and reverts `Unauthorized` for a non-owner post-
migration — but the zero-address guard and the event shape had no test of their own, only the
production path around them.

**Fixed on this branch.** `test/factories/UniTitheHookFactory.t.sol` gained five tests:
`test_constructor_emitsHookOwnerUpdated`, `test_setHookOwner_updatesStateAndEmits`,
`test_setHookOwner_rejectsZero`, `test_setHookOwner_onlyOwner`, `test_renounceOwnership_disabled`
(the last one proving the LOW finding's fix).

## 4. Disposition

Both findings are fixed on this branch, not deferred — the fix is a one-line base-contract swap this
codebase already has a name and a precedent for, and the new tests are the first-line proof for the
rest of this surface. Nothing here is a design question for the proprietor: SafeOwnable's shape is
already an accepted pattern (it covers every vault factory), and extending it to the one other
factory with the same "owner gates a value nothing else can ever move" shape is not a new decision.

No other defect was found in the surface added by `47548592`. The migration script's D6 step, its
read-back, and the storage-layout assumption the mining tests depend on were already fully exercised
by `test/script/MigrateOwnershipTest.t.sol` and `test/factories/erc404/hooks/HookMineScanStart.t.sol`
before this branch, through the real `deployHook` path rather than a hand-placed hook.

### What this audit does not cover

Everything else `UniTitheHookFactory` does — the CREATE2 mine, the permission-bit mask, idempotent
adoption keyed on the init-code hash, the pool-binding fix for L-6 — is in scope of the 2026-09-17
report (`audits/2026-09-17-pre-testnet.md:197-207`) and was not re-walked here; nothing in `47548592`
touched any of it. This report is only the owner-settable surface that commit added.

The file's `RE-AUDIT BEFORE DEPLOY` banner, which the 2026-09-17 report cited as standing and not
discharged by it, was removed on `58af3f51` (2026-10-26) as part of a repo-wide comment-style
cleanup — `contracts/AGENTS.md` now says plainly that a comment must not promise future work
("audit required", "re-audit", …) and that audit status lives in `audits/`, not in the source. This
report is what now carries that status for the owner surface specifically; the banner's removal was
not itself a ruling that the surface had been re-audited, and is corrected by this filing.

### Gate

Run on this branch at `HEAD` (`7c8ddf25` plus the fix above):

```
cd contracts && export FOUNDRY_THREADS=6 && forge fmt --check && forge build && \
  bash test/factories/erc404/eip170-diet-gate.sh && FOUNDRY_PROFILE=ci forge test && \
  FOUNDRY_CONFIG=foundry.v4.toml forge test --match-path test/hooks/UniAlignmentV4Hook_RealSettlement.t.sol
```

- `forge fmt --check` — clean
- `forge build` — exit 0
- EIP-170 diet gate — PASS (`ERC404BondingOps` 23,655B, headroom 921B against a 500B floor;
  storage-layout parity between `ERC404BondingInstance` and `ERC404BondingOps` holds)
- `FOUNDRY_PROFILE=ci forge test` — **2618 passed, 0 failed, 29 skipped** of 2647, across 238 suites;
  exit 0
- the real-v4 leg — **26 passed, 0 failed**, 4 suites (`UniAlignmentV4Hook_RealSettlement`,
  `GraduatedHookedPoolIsTradeable_RealSettlement`, `LiquidityDeployerModuleGraduation_RealSettlement`,
  `UniTitheHookFactory_RealSettlement`)

Focused runs, included in the totals above: `UniTitheHookFactoryTest` (10 passed, including the 5
new ones), `MigrateOwnershipTest` (25 passed), `HookMineScanStartTest` (8 passed).
