# Mainnet fork rehearsal — 2026-12-05, with the acquirer rotation

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --name acquirer-rotation` on commit fecbdb17 with a clean working tree,
against an anvil fork of mainnet at block 26,566,870. It records that run and nothing more. None of it
describes mainnet.

This run replaces `../fork-rehearsal-2026-12-05/` as the launch gate. Since that run, every vault
reaches its `RouteAcquirer` through an address its factory owner can change, and the rehearsal gains
a step 8 that exercises the change: the runbook's §6 procedure, end to end, through the Safe and the
Timelock.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, with the Timelock, the registry owners, the gas per step, the collection
  figures and, under `acquirerRotation`, the rotation and the two converts.

## Result

Green, exit 0. Steps 1 to 7 are as in the 2026-12-05 run: `DeployMainnet` from
`0x000888695d3e361434f67D9dbd110f1A443822b9` at nonce 0 with all six registry addresses empty; the
Timelock at an 86,400s delay; phase 1 of `MigrateOwnership` proposed by the Safe and executed by the
Timelock, phase 2 and `verify()`; all six registries owned by the Timelock; 82 created contracts,
the 6 UUPS implementations excluded and none of the other 76 still owned by the deployer; the tithe
on through the Timelock; one ERC-1155 and one ERC-404 exercised, the module left holding nothing.

## The acquirer rotation

| what | value |
| --- | --- |
| the deploy's acquirer | `0x5524B257A9D5Da64a64159dE9bAd5162A86FF21A` |
| the second acquirer (`RotateAcquirer.deployAcquirer()`) | `0x858a04949d4950d13b6d2ec7d9b7d04fb7b1cdde` |
| calls in the batch (`printRotationBatch()`) | 12: both factory defaults, 5 Uni vaults, 5 ZAMM vaults |
| proposed by | the Safe, to the Timelock; executed after the 24h delay |
| read back | `RotateAcquirer.verify()` and the rehearsal's own reads: all 10 vaults and both factory defaults hold the second acquirer |

Then the CULT Uni vault (`0x26d20Cd4f439c878077716EC6772cd66781fF0DD`) took two 0.05 ETH contributions
and converted after each. For each convert, the call trace shows the vault paying the second acquirer
exactly once, and the vault's `LiquidityAdded` event gives the CULT received:

| convert | ETH the vault paid the acquirer | CULT received | LP units after | ETH left pending |
| --- | ---: | ---: | ---: | ---: |
| 1 | 0.500950 | 8,733,074.14 | 2,077,175,120,309,777,289,120 | 0.006891 |
| 2 | 0.028445 | 495,306.01 | 2,194,984,416,950,164,156,051 | 0.000424 |

The first convert also swept the alignment share the vault had already been paid by the ERC-404's
graduation in step 7, which is why it swapped more than its 0.05 ETH. Both buys went through CULT's
WETH/CULT V3 1% pool at the same price, about 17.4M CULT per ETH. After both converts the second
acquirer held no ETH and no CULT.

### Found on the way: no reference pool is pinned at launch

The first attempt at the converts reverted `NoReferencePool()` before reaching any acquirer. A Uni or
ZAMM vault reads its price floor from the reference pool the alignment registry holds for its
`(target, token)`, and nothing in `DeployMainnet` or the runbook pins one. On mainnet as deployed
today, **every Uni and ZAMM vault's convert reverts until the Timelock pins a reference pool for that
target's token**. The rehearsal pins CULT's (`0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2`, the pool
`VaultAcquireLegFork` uses) through the Safe and the Timelock before the converts, and the gas table
lists that step separately. Pinning the other four targets is not done here.

The run before this one also had the second convert send with anvil's own gas estimate and run out of
gas inside the reentrancy guard (1.79M used). The converts are now sent at half again over the estimate.

## Gas

| step | tx | gas |
| --- | ---: | ---: |
| `DeployMainnet` | 113 | 92,032,416 |
| `DeployTimelock` | 2 | 1,136,798 |
| `MigrateOwnership` phase 2 | 29 | 894,445 |
| **deployer total** | **144** | **94,063,659** |
| phase 1, Safe propose + Timelock execute | 2 | 336,868 |
| tithe on, Safe propose + Timelock execute | 2 | 120,697 |
| collections: create | 5 | 3,466,343 |
| collections: mint, withdraw, buy out, graduate | 4 | 8,829,128 |
| second acquirer deployed | 1 | 948,020 |
| acquirer rotation, Safe propose + Timelock execute | 2 | 341,124 |
| CULT reference pool, Safe propose + Timelock execute | 2 | 164,811 |
| CULT Uni vault: two contributions, two converts | 4 | 3,661,185 |

The deployer's total is 690,060 gas above the 2026-12-05 run: 689,994 of it in `DeployMainnet`, one
transaction more, which deploys the shared `RouteAcquirer`, and 66 in phase 2. That is 0.094 ETH at 1
gwei, 2.82 ETH at 30 gwei. The runbook's 4.3 ETH funding
covers the 30 gwei case.
