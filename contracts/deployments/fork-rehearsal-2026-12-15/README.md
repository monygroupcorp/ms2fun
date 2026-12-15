# Mainnet fork rehearsal — 2026-12-15, after the launch, with ZAMM pinned and both its vaults converting

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --port 8557 --fork-block 26616826` on commit 815e1d90 with a clean working
tree, against an anvil fork of mainnet at block 26,616,826. It records that run and nothing more. None
of it describes mainnet.

This is the first rehearsal run since the launch. Mainnet's head is no longer launch day: the deployer's
nonce is spent and the six registry addresses hold code, so the run forks the block before the
deployer's first mainnet transaction (the launch's deploy block, 26,616,827, is in
`../mainnet-launch.json`). The tree also carries the live record at `../mainnet.json`, which the run
holds aside for the deploy step and puts back; it is unchanged by this run.

Against `../fork-rehearsal-2026-12-12/` (a24a3fee), the launch gate, this run adds the two checks
that run carried no code for: ZAMM's pin is read back as the checkpoint of the exact pool
`DeployMainnet` names (ZAMM V0, 1%, native ETH against the token's Coins entry), not only as some
checkpoint of the deploy's factory, and ZAMM's ZAMM vault converts once off that checkpoint alongside
its Uni vault. The tree is `main` at 4d752337 with `PinZammReference.s.sol` and those checks on top.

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
| CULT | `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | 0 | 1800s | Uni vault: 0.0252 ETH swapped, 366,274.44 CULT bought |
| MS2 | none | | | Uni vault: reverted `NoReferencePool()` |
| SPX6900 | `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | 0 | 1800s | Uni vault: 0.025 ETH swapped, 152.89 SPX bought, the vault's first LP |
| MOG | `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | 0 | 1800s | Uni vault: 0.025 ETH swapped, 816,003,947.94 MOG bought, the vault's first LP |
| ZAMM | `0xD7789Cbd7Ef325553715516cE639AF63BC8eAe61` (fork-ephemeral checkpoint) | 1 | 1800s | Uni vault: 0.025 ETH swapped, 2,840.68 ZAMM bought, the vault's first LP; ZAMM vault: 0.025 ETH swapped, 2,797.17 ZAMM bought, 8.362 LP minted |

ZAMM's checkpoint is the one the deploy's `ZAMMReferenceCheckpointFactory` holds under `checkpointOf`
for the pool id the run derives from `DeployMainnet`'s fee and the Coins key; the registry's pin and
that lookup agree. MS2 remains unpinned at deploy; it is pinned afterwards through
`PinLaunchReferences`.

## The validator (step 10)

Over the state steps 1 to 9 leave, `ValidateMainnet` reads green. It was then run on four forks, each
altered in one place and reverted before the next, and read red at each of the same four checks as in
`../fork-rehearsal-2026-12-07/`; after the last revert it read green again.

## Gas

The deployer's total is 151 transactions and 100,339,998 gas: 3.01 ETH at 30 gwei, inside the runbook's
4.3 ETH funding. The per-step figures are in `rehearsal.json` under `gas`.
