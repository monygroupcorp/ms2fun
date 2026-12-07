# Mainnet fork rehearsal — 2026-12-07, ZAMM priced from its ZAMM pool

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --port 8561 --name zamm-reference` on commit 6e5928a3 with a clean working
tree, against an anvil fork of mainnet at block 26,578,348. It records that run and nothing more. None
of it describes mainnet.

This run replaces `../fork-rehearsal-2026-12-07-reference-pools-validator/` as the launch gate. It is the
first on a deploy that pins ZAMM's reference itself: the checkpoint of ZAMM's 1% ZAMM V0 pool against
native ETH, keyed by its Coins entry, as a kind-1 reference. Step 9 now reads that pin back against the
checkpoint factory's entry for the pool `DeployMainnet` names, and converts ZAMM's ZAMM vault as well as
its Uni vault, since both price their floor off the same checkpoint.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, laid out as in the earlier records; ZAMM's entry under `referencePools`
  carries its ZAMM vault's convert under `zammConvert`.

## Result

Green, exit 0. Steps 1 to 8 and 10 as in the run this replaces; the deployer's total is 151 transactions
and 98,558,742 gas, 2.96 ETH at 30 gwei, inside the runbook's 4.3 ETH funding.

## The reference pools (step 9)

| target | pinned by the deploy | kind | window | convert |
| --- | --- | ---: | ---: | --- |
| CULT | `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | 0 | 1800s | Uni vault: 0.0254 ETH swapped, 397,227.37 CULT bought |
| MS2 | none | | | Uni vault: reverted `NoReferencePool()` |
| SPX6900 | `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | 0 | 1800s | Uni vault: 0.025 ETH swapped, 139.158 SPX bought, the vault's first LP |
| MOG | `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | 0 | 1800s | Uni vault: 0.025 ETH swapped, 535,760,913.85 MOG bought, the vault's first LP |
| ZAMM | `0xDEa49b2DaC18506d1d4d6F53C27f3d116B677cfa` (fork-ephemeral checkpoint) | 1 | 1800s | Uni vault: 0.025 ETH swapped, 2,780.76 ZAMM bought, the vault's first LP; ZAMM vault: 0.025 ETH swapped, 2,738.61 ZAMM bought, 8.274 LP minted |

ZAMM's checkpoint was created by the deploy, so by step 9 its first observation is more than a day old
(the Timelock delay is warped twice before it) and the 30-minute window is covered without a keeper.
MS2 remains unpinned at deploy; it is pinned afterwards through `PinLaunchReferences`.
