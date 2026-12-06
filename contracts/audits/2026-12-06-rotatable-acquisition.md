# Rotatable acquisition: review of the acquirer diff

**Scope:** the rotatable-acquisition change set (PRs #588 to #593). That covers `RouteAcquirer`
(new), the deletion of the `BestRouteAcquirer` library, the acquire leg of `UniAlignmentVault` and
`ZAMMAlignmentVault`, the factories' `setDefaultAcquirer` / `setVaultAcquirer` rotation, and the
known-venue hint that `DeployCore` bakes into the acquirer and `DeployMainnet` sets for ZAMM.
**Diff:** `git diff 9ed4ddc7 c064ebdd -- contracts/src`, six files, +636 −366. `9ed4ddc7` is `main`
before #588, and `c064ebdd` is `main` with all six PRs merged. Line numbers below are at `c064ebdd`.
`DeployCore._knownVenues` and the ZAMM entry in `DeployMainnet._mainnetConfig` were read as the hint's
inputs.
**Method:** one reviewer pass in this project's usual form. Each hypothesis was hunted against the
diff and settled by a Foundry test, on a mainnet fork wherever the outcome depends on live pools.
A finding counts only if its proof fails on `c064ebdd`. Trust levels are those of the 2026-09-17
audit (section 1.2): the factory owner (the Timelock) is trusted, and an acquirer it rotates to is
trusted not to be malicious. The vault is still built so that a broken acquirer cannot take its ETH.
**Fixes:** M-1 is fixed in `src/shared/RouteAcquirer.sol` on this branch.

## Result

| ID | Severity | Finding | Status | Proof |
|---|---|---|---|---|
| M-1 | Medium | A dust pool the quoter can see pre-empts a token's known venue, so every floored ZAMM acquisition reverts | Fixed | `test/fork/RouteAcquirerDustPreempt.t.sol`, `test/shared/RouteAcquirer.t.sol::test_knownVenue_takesOverFromAQuotedRouteUnderTheFloor` |
| I-1 | Info | A shallow pool priced at the floor still outranks the known venue | Accepted (bounded by the floor) | reasoning below |
| I-2 | Info | A caller can shape gas so the aggregate quote fails and the sweep decides | Accepted (bounded by the floor) | reasoning below, no test |

There is no finding on the rotation surface or on the vault's acceptance checks. Section 3 lists what
was tried there.

## 1. What changed

| Commit | Change |
|---|---|
| `b38b611f` | `RouteAcquirer`, a standalone, ownerless contract: an aggregate `getQuotes` read, then a per-venue sweep in gas-capped `staticcall`s when the aggregate fails, then the vault's fixed leg |
| `7c18a921` | Both vault families call the acquirer through a stored address. Each measures its own token delta against `minOut` and its own ETH balance against the exact spend. The `BestRouteAcquirer` library is deleted |
| `2a49d6f6` | Known venues: a per-token pool baked in at construction and used when no quoted route applies |
| `2283bfef` | Known venues can name a ZAMM or ZAMM V0 pool, keyed by an ERC-6909 coin id |
| PR #589 | `setDefaultAcquirer` / `setVaultAcquirer` on both factories, `onlyOwner` |

## 2. Findings

### M-1: a dust pool the quoter can see pre-empts the known venue

`RouteAcquirer._tryBestRoute` (`RouteAcquirer.sol:342-351` at `c064ebdd`) dispatched the aggregate's
best route whenever `amountOut != 0`, and consulted the token's known venue only after that. The
router enforces `minOut` as `amountLimit`, so a best route under the floor reverted the acquisition.
That is by design for a token with no known venue (`test_minOut_enforcedOnBestRoute`).

A known venue is, by definition, a pool the quoter cannot see. ZAMM has one because `zQuoter` searches
ZAMM by its ERC-20 key and finds no route, while the token trades in a 1% ZAMM V0 pool keyed by its
Coins-ledger id. Any pool the quoter *can* see therefore outranks the known pool, however shallow it
is. Anyone can create one. On a mainnet fork, an attacker buys 0.001 ETH of ZAMM and seeds a
Uniswap V2 WETH/ZAMM pair with 1e12 wei of WETH and 1% of that ZAMM. After that:

- `getQuotes(ETH → ZAMM, 0.05 ETH)` answers 1.12 ZAMM (it answered 0 before);
- the known pool would still pay about 5,520 ZAMM, so a floor at 95% of it is about 5,244 ZAMM;
- `acquireV4` and `acquireVZ` at that floor both revert (`Slippage()` from the V2 leg), so every
  ZAMM-target vault's convert reverts, in both vault families;
- an unfloored buy goes through the dust pair.

The attack costs about 0.001 ETH, most of which the attacker keeps as ZAMM and LP. It needs no
upkeep, and it stays in force until the Timelock rotates every vault to a new acquirer, which takes at
least 24 hours. Anyone can re-arm it against that new acquirer. No funds are lost: the vault's
contributions stay pending. So the impact is a denial of conversion, and the likelihood is high.

*Exposure at launch.* A ZAMM-target vault also needs a reference pool pinned before it converts at
all, and ZAMM may have no V3 pool that the registry accepts (tracked separately). The defect is
therefore latent on day one. It bites as soon as ZAMM's vaults can convert, and it bites them only.
The other four launch tokens have deep pools the quoter sees, and a dust pool cannot outrank them.

*Fix* (`b9ad5524`). A quoted route short of `minOut` now yields to the token's known venue, which
enforces the same floor itself. A token with no known venue keeps today's behaviour: the below-floor
route still executes and reverts, and the fixed leg is never swapped through silently. The proofs fail
without the fix and pass with it:

| test | on `c064ebdd` | with the fix |
|---|---|---|
| `test_knownVenue_takesOverFromAQuotedRouteUnderTheFloor` (unit) | FAIL `RecordingRouter: insufficient output` | PASS |
| `test_dustPair_doesNotPreemptTheKnownVenue` (mainnet fork) | FAIL `Slippage()` | PASS, both entries buy through the known pool |

The rest of `RouteAcquirer.t.sol` (48 tests) and `RouteAcquirerFork.t.sol` (5) pass with the fix.

### I-1: a shallow pool priced at the floor still wins

After the fix, a visible pool whose quote reaches `minOut` still executes ahead of the known venue. An
attacker who prices a pool to pay exactly the floor captures the gap between the floor and the known
pool's price. That gap is the vault's own slippage allowance (`maxPriceDeviationBps` off the reference
TWAP), the loss any sandwich of a floored swap can take, and the floor exists to bound it. Accepted.
Comparing every quoted route against the known venue on each buy would close the gap, at the cost of
a quote this acquirer cannot make: the quoter cannot price the known pool.

### I-2: gas shaping can push the choice to the sweep

`convertAndAddLiquidity` is permissionless, and the aggregate `staticcall` is not gas-capped. A caller
can pick a gas limit at which `getQuotes` runs out of gas inside its 63/64 share, which sends the
acquisition to the known venue or the sweep. A tighter limit could also starve a late sweep candidate
(each one is capped at `QUOTE_GAS` = 1M, and the dearest healthy one measured 426k) while leaving
enough for the swap and the LP add that follow. Whatever route results must still reach the
oracle floor, so the worst case is I-1's bounded gap. No test was written for this one. Accepted.

## 3. Tried and defended

| hypothesis | why it holds | proof |
|---|---|---|
| a broken or hostile acquirer takes, strands or under-delivers vault ETH | the vault checks `tokenDelta ≥ minOut` and `balance == before − ethToSwap` right after the call, before the LP add; a refund, a kept ETH, a short or third-party payout, and an over-report all revert, in both families | `test/vaults/VaultAcquirerTrust.t.sol` (10 attack cases + 2 controls) |
| ETH rests in the acquirer, or someone can send it some | no `receive()`; exactly `msg.value` is forwarded; a router refund reverts the acquisition | `test_custody_refundRevertsRatherThanResting`, `test_custody_rejectsPlainEth`, fork deltas in `RouteAcquirerFork.t.sol` |
| a quoter reply (unknown enum member, no code, truncated, oversized fee) reverts acquisitions | hand-decoded `staticcall` with the source word range-checked; each case degrades to the next step | `test_fallback_*` in `RouteAcquirer.t.sol` |
| one broken pool in the sweep takes the others down | each candidate runs in its own `staticcall{gas: QUOTE_GAS}` and scores 0 on failure | `test_sweep_survivesARevertingCandidate`, `test_sweep_survivesAGasBurningCandidate`, `test_quoteGas_fitsTheCap` (fork) |
| the acquirer is a route to an arbitrary-call executor | typed legs only; no `snwap` selector in the runtime | `test_noSnwapSelectorInRuntime` |
| someone other than the factory owner rotates an acquirer, or a factory rotates a vault it did not deploy | `setVaultAcquirer` and `setDefaultAcquirer` are `onlyOwner`; the vault's `setAcquirer` is `onlyOwner`, and the owner is the deploying factory; zero is refused | `test_setVaultAcquirer_*`, `test_setDefaultAcquirer_*`, `test_vaultSetAcquirer_directCallReverts`, `test_zeroAcquirerReverts` in both factory suites |
| `setDefaultAcquirer` rewires live vaults | it applies only to vaults deployed afterwards | `test_setDefaultAcquirer_appliesToNewVaultsOnly` (both families) |
| the ZAMM V0 coin-keyed payout is not the balance the vault measures | the ZAMM ERC-20 reads its balance from the Coins ledger, so the ERC-20 balance rises by exactly the pool's output | `test_zamm_buysThroughItsKnownVenue` (fork) |
| an unusable known venue is baked in | the constructor refuses a zero token, a duplicate, `NONE`, a V4 fee or spacing out of `PoolManager` bounds, and a ZAMM venue with a tick spacing or an id without its contract | `test_knownVenue_constructorRefusesAnUnusableVenue` |
| the rotation works end to end through the Safe and the Timelock | every launch vault is rotated on a mainnet fork, and a CULT Uni vault converts twice afterwards | `contracts/deployments/fork-rehearsal-*/rehearsal.json` (PR #593) |

## 4. Not covered

- `_dispatch` was ported unchanged from the deleted library, including its ZAMM leg, which reaches the
  current ZAMM deployment. It was read here but not re-hunted. Whether the canonical quoter's `ZAMM`
  source ever means ZAMM V0 was not checked, and the floor bounds it either way.
- The deploy scripts were read only for the hint's values. `MigrateOwnership` and the Sepolia route
  quoter were not reviewed.
