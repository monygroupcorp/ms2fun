# Mainnet fork rehearsal — 2026-12-06, with the launch reference pools

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --name reference-pools` on commit 7859faf7 with a clean working tree,
against an anvil fork of mainnet at block 26,572,142. It records that run and nothing more. None of it
describes mainnet.

This run replaces `../fork-rehearsal-2026-12-05-acquirer-rotation/` as the launch gate. That run found
that no reference pool was pinned at launch, so every Uni and ZAMM vault's convert reverted
`NoReferencePool()`, and it pinned CULT's through the Timelock by hand. `DeployMainnet` now pins the
reference pools itself as it registers each target, and the rehearsal gains a step 9 that reads every
pin back and converts each launch Uni vault once.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, with the Timelock, the registry owners, the gas per step, the collection
  figures, the acquirer rotation under `acquirerRotation`, and the pins and converts under
  `referencePools`.

## Result

Green, exit 0. Steps 1 to 8 are as in the acquirer-rotation run: `DeployMainnet` from
`0x000888695d3e361434f67D9dbd110f1A443822b9` at nonce 0 with all six registry addresses empty; the
Timelock at an 86,400s delay; both phases of `MigrateOwnership`; all six registries owned by the
Timelock; none of the 76 swept contracts still owned by the deployer; the tithe on through the
Timelock; one ERC-1155 and one ERC-404 exercised; every launch Uni and ZAMM vault and both factory
defaults rotated to a second acquirer through the Safe and the Timelock, and the CULT Uni vault
converting 0.05 ETH twice through it. Those two converts no longer need a pin from the Timelock first:
the deploy made it.

## The reference pools

Every pin was read off the alignment registry (`getReferencePool`) and checked against the pool
`DeployMainnet` names. Then each launch Uni vault took 0.05 ETH and was told to convert.

| target | pinned by the deploy | window | Uni vault convert |
| --- | --- | ---: | --- |
| CULT | V3 1%, `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | 1800s | converted: 0.0254 ETH swapped, 406,493.65 CULT bought |
| MS2 | none | | reverted `NoReferencePool()` |
| SPX6900 | V3 0.3%, `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | 1800s | converted: 0.025 ETH swapped, 142.157 SPX bought, the vault's first LP |
| MOG | V3 1%, `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | 1800s | converted: 0.025 ETH swapped, 507,089,987.38 MOG bought, the vault's first LP |
| ZAMM | none | | reverted `NoReferencePool()` |

MS2 and ZAMM launch unpinned by design: MS2's only WETH V3 pool is empty and sits at the minimum tick,
and ZAMM has no WETH V3 pool. The runbook's §7 says what their vaults can and cannot do, and how a pin
lands later.

Outside the scripted run, on the same fork after it finished, each launch ZAMM vault took 0.05 ETH and
its `convertAndAddLiquidity(1, 0, 0)` was simulated with `eth_call`. CULT's, SPX6900's and MOG's
returned liquidity, and MS2's and ZAMM's reverted `NoReferencePool()` (`0x980713bf`). Those calls are
not in `rehearsal.json`.

## Gas

| step | tx | gas |
| --- | ---: | ---: |
| `DeployMainnet` | 116 | 92,384,112 |
| `DeployTimelock` | 2 | 1,136,798 |
| `MigrateOwnership` phase 2 | 29 | 894,445 |
| **deployer total** | **147** | **94,415,355** |
| phase 1, Safe propose + Timelock execute | 2 | 336,892 |
| tithe on, Safe propose + Timelock execute | 2 | 120,697 |
| collections: create | 5 | 3,466,343 |
| collections: mint, withdraw, buy out, graduate | 4 | 9,060,227 |
| second acquirer deployed | 1 | 948,020 |
| acquirer rotation, Safe propose + Timelock execute | 2 | 341,124 |
| CULT Uni vault: two contributions, two converts (step 8) | 4 | 3,655,212 |
| CULT Uni vault: contribution, convert (step 9) | 2 | 1,738,635 |
| SPX6900 Uni vault: contribution, convert | 2 | 4,393,001 |
| MOG Uni vault: contribution, convert | 2 | 9,611,464 |
| MS2 and ZAMM Uni vaults: one contribution each | 2 | 362,508 |

`DeployMainnet` is three transactions and 351,696 gas above the acquirer-rotation run: the three
`setReferencePool` calls, each running the registry's probe. The deployer's total is 94,415,355 gas,
0.094 ETH at 1 gwei and 2.83 ETH at 30 gwei. The runbook's 4.3 ETH funding covers the 30 gwei case.

SPX6900's and MOG's converts are the first each vault makes, and they cost 4.2M and 9.4M gas against
CULT's 1.7M. Both are well inside a block, but the caller of a first convert on those vaults pays for
it.
