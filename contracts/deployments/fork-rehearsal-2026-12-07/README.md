# Mainnet fork rehearsal — 2026-12-07, on main at 15d54c31

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet` on commit 15d54c31 with a clean working tree, against an anvil fork of
mainnet at block 26,578,149. It records that run and nothing more. None of it describes mainnet.

This run replaces `../fork-rehearsal-2026-12-07-reference-pools-validator/` (adc33bd6) as the launch
gate. The steps are the same; the contracts are not. Since adc33bd6, `main` took the graduated pool's
LP fees routed to the vault and the instance's creator (`LiquidityDeployerModule`), zRouter funding
ETH-input legs and `addLiquidity`'s token sides only from what the transaction or the caller brought,
and the V4 reference marked on demand before it is swept (`V4PriceCheckpoint`,
`PinLaunchReferences`). The earlier run rehearsed none of that code.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, with the Timelock, the registry owners, the gas per step, the collection
  figures, the acquirer rotation under `acquirerRotation`, the pins and converts under
  `referencePools`, and the validator's reads under `validation`.

## Result

Green, exit 0. `DeployMainnet` from `0x000888695d3e361434f67D9dbd110f1A443822b9` at nonce 0 with all
six registry addresses empty; the Timelock; both phases of `MigrateOwnership`; all six registries
owned by the Timelock; none of the 77 swept contracts still owned by the deployer; the tithe on
through the Timelock; one ERC-1155 minted and withdrawn; one ERC-404 bought out and graduated into a
hooked pool, with the liquidity module left holding 0 ETH and 0 coin (A-C5); every launch Uni and
ZAMM vault and both factory defaults rotated to a second acquirer, and the CULT Uni vault converting
0.05 ETH twice through it.

## The reference pools (step 9)

| target | pinned by the deploy | window | Uni vault convert |
| --- | --- | ---: | --- |
| CULT | `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | 1800s | converted: 0.0254 ETH swapped, 397,227.37 CULT bought |
| MS2 | none | | reverted `NoReferencePool()` |
| SPX6900 | `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | 1800s | converted: 0.025 ETH swapped, 139.489 SPX bought, the vault's first LP |
| MOG | `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | 1800s | converted: 0.025 ETH swapped, 535,811,695.50 MOG bought, the vault's first LP |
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

The deployer's total is 148 transactions and 96,537,544 gas: 2.90 ETH at 30 gwei. The runbook's 4.3 ETH
funding covers the 30 gwei case. The per-step figures are in `rehearsal.json` under `gas`.
