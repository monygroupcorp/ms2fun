# Mainnet fork rehearsal — 2026-12-03 (solc 0.8.38 / Prague)

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by `pnpm chain:rehearse:mainnet`
on the `solc-0838-prague` branch, which compiles the contracts with solc 0.8.38 targeting the Prague EVM
instead of 0.8.28 / Cancun. It was run against an anvil fork of mainnet at block 26,438,208, the same
block as the 2026-11-17 rehearsal (`../fork-rehearsal-2026-11-17/`), so the two can be read side by side.
It records that run and nothing more. None of it describes mainnet.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, with the Timelock, the registry owners, the gas per step and the
  collection figures.

## Result

Green, exit 0. `DeployMainnet` ran from `0x000888695d3e361434f67D9dbd110f1A443822b9` at nonce 0 with all
six registry addresses empty. The Timelock's delay read back as 86,400s. Phase 1 of `MigrateOwnership`
was proposed by the Safe and executed by the Timelock after the delay; phase 2 and `verify()` followed.
All six registries are owned by the Timelock, and none of the 75 contracts the deploy created (less the
6 UUPS implementations) is still owned by the deployer. The liquidity module's residual (A-C5) read 0.

## The six CREATE3 registries

Identical to the 2026-11-17 rehearsal. A CREATE3 address depends on the deployer and the salt, not on
the bytecode, so a compiler change must leave them where they were; this confirms it does.

| registry | address |
| --- | --- |
| MasterRegistry | `0x0000000000666868b0a9eC07fa495Da351718BcE` |
| ProtocolTreasury | `0x00000000004C604d01a8A75106e62365B0CA6D18` |
| FeaturedQueueManager | `0x0000000000D63383941E33A38082FF446712B259` |
| GlobalMessageRegistry | `0x000000000016f898e9A381d0638c215Df95D3259` |
| AlignmentRegistry | `0x00000000005d8eB87DAb4fF3D6AA9b7c6381FEA3` |
| ComponentRegistry | `0x0000000000A0022A42827319bE7F3CD40b5fEF9c` |

## Gas

| step | 2026-11-17 | this run | change |
| --- | ---: | ---: | ---: |
| `DeployMainnet` | 91,331,334 | 91,435,777 | +104,443 |
| deployer total | 93,362,511 | 93,466,873 | +104,362 |
| whole run | 104,940,408 | 104,264,077 | -676,331 |

The deployer's cost at 30 gwei is 2.804 ETH, against 2.801 ETH on 2026-11-17. These figures are not the
compiler's effect alone: contract changes merged to `main` between the two runs are in this build too,
and the collection steps vary from run to run (see the 2026-11-17 record).
