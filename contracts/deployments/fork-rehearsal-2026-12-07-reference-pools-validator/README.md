# Mainnet fork rehearsal — 2026-12-07, reference pools and the post-launch validator

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --name reference-pools-validator` on commit adc33bd6 with a clean working
tree, against an anvil fork of mainnet at block 26,575,010. It records that run and nothing more. None
of it describes mainnet.

This run replaces both `../fork-rehearsal-2026-12-06-reference-pools/` and
`../fork-rehearsal-2026-12-06-validator/` as the launch gate. Those two ran side by side off the
acquirer-rotation run, each with a step 9 the other lacked. This is the first run on a tree with both:
step 9 reads every reference pin `DeployMainnet` makes back and converts each launch Uni vault once,
and step 10 runs `ValidateMainnet` (runbook §4.6.1) over what steps 1 to 9 leave.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, with the Timelock, the registry owners, the gas per step, the collection
  figures, the acquirer rotation under `acquirerRotation`, the pins and converts under
  `referencePools`, and the validator's reads under `validation`.

## Result

Green, exit 0. Steps 1 to 8 as in the earlier runs: `DeployMainnet` from
`0x000888695d3e361434f67D9dbd110f1A443822b9` at nonce 0 with all six registry addresses empty; the
Timelock; both phases of `MigrateOwnership`; all six registries owned by the Timelock; none of the 77
swept contracts still owned by the deployer; the tithe on through the Timelock; one ERC-1155 and one
ERC-404 exercised; every launch Uni and ZAMM vault and both factory defaults rotated to a second
acquirer, and the CULT Uni vault converting 0.05 ETH twice through it.

## The reference pools (step 9)

| target | pinned by the deploy | window | Uni vault convert |
| --- | --- | ---: | --- |
| CULT | `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | 1800s | converted: 0.0254 ETH swapped, 397,171.21 CULT bought |
| MS2 | none | | reverted `NoReferencePool()` |
| SPX6900 | `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | 1800s | converted: 0.025 ETH swapped, 140.060 SPX bought, the vault's first LP |
| MOG | `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | 1800s | converted: 0.025 ETH swapped, 524,901,986.79 MOG bought, the vault's first LP |
| ZAMM | none | | reverted `NoReferencePool()` |

## The validator (step 10)

Over the state steps 1 to 9 leave, `ValidateMainnet` reads green. It was then run on four forks, each
altered in one place and reverted before the next:

| altered | the validator said |
| --- | --- |
| MasterRegistry's implementation slot cleared | `MasterRegistry: the proxy points at no implementation with code` |
| NICHE set to HYPE's rung | `preset 0: unitPerNFT is not the shipped rung` |
| CurveParamsComputer handed to an outside address | `CurveParamsComputer: owned by 0x9470…5064, not the Timelock` |
| one Uni vault set back to the deploy's first acquirer | `UniswapV4LP vault 0xD35F…9B2f: left on another acquirer` |

After the last revert it read green again. The alterations were made as the Timelock by impersonation
and are not a procedure.

## Gas

The deployer's total is 148 transactions and 96,157,831 gas: 2.88 ETH at 30 gwei. The runbook's 4.3 ETH
funding covers the 30 gwei case. The per-step figures are in `rehearsal.json` under `gas`.
