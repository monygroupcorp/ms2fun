# Mainnet fork rehearsal — 2026-12-09, on main at 1c9bdeab with ZAMM pinned

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --port 8563` on commit 6e8f3bda with a clean working tree, against an
anvil fork of mainnet at block 26,592,353. It records that run and nothing more. None of it describes
mainnet.

This run replaces both `../fork-rehearsal-2026-12-07/` (15d54c31) and
`../fork-rehearsal-2026-12-07-zamm-reference/` (6e5928a3) as the launch gate. Each of those carried
half of what launches: 15d54c31 had `main`'s graduated-pool LP fee routing, zRouter funding fixes and
on-demand V4 reference mark, but left ZAMM unpinned and reverting `NoReferencePool()`; 6e5928a3 pinned
ZAMM's reference at deploy but was cut before any of that landed. 6e8f3bda is `main` at 1c9bdeab, which
also carries the V4-priced convert that marks and warms instead of reverting, with ZAMM's pin on top.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, laid out as in the earlier records; ZAMM's entry under `referencePools`
  carries its ZAMM vault's convert under `zammConvert`.

## Result

Green, exit 0. `DeployMainnet` from `0x000888695d3e361434f67D9dbd110f1A443822b9` at nonce 0 with all
six registry addresses empty; the Timelock; both phases of `MigrateOwnership`; all six registries
owned by the Timelock; none of the swept contracts still owned by the deployer; the tithe on through
the Timelock; one ERC-1155 minted and withdrawn; one ERC-404 bought out and graduated into a hooked
pool, with the liquidity module left holding 0 ETH and 0 coin (A-C5); every launch Uni and ZAMM vault
and both factory defaults rotated to a second acquirer, and the CULT Uni vault converting 0.05 ETH
twice through it.

## The reference pools (step 9)

| target | pinned by the deploy | kind | window | convert |
| --- | --- | ---: | ---: | --- |
| CULT | `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | 0 | 1800s | Uni vault: 0.0255 ETH swapped, 366,142.40 CULT bought |
| MS2 | none | | | Uni vault: reverted `NoReferencePool()` |
| SPX6900 | `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | 0 | 1800s | Uni vault: 0.025 ETH swapped, 141.982 SPX bought, the vault's first LP |
| MOG | `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | 0 | 1800s | Uni vault: 0.025 ETH swapped, 538,713,382.77 MOG bought, the vault's first LP |
| ZAMM | `0xDEa49b2DaC18506d1d4d6F53C27f3d116B677cfa` (fork-ephemeral checkpoint) | 1 | 1800s | Uni vault: 0.025 ETH swapped, 2,840.68 ZAMM bought, the vault's first LP; ZAMM vault: 0.025 ETH swapped, 2,797.17 ZAMM bought, 8.362 LP minted |

MS2 remains unpinned at deploy; it is pinned afterwards through `PinLaunchReferences`.

## The validator (step 10)

Over the state steps 1 to 9 leave, `ValidateMainnet` reads green. It was then run on four forks, each
altered in one place and reverted before the next, and read red at each of the same four checks
as in `../fork-rehearsal-2026-12-07/`; after the last revert it read green again.

## Gas

The deployer's total is 151 transactions and 99,439,168 gas: 2.98 ETH at 30 gwei, inside the runbook's
4.3 ETH funding. The per-step figures are in `rehearsal.json` under `gas`.
