# Mainnet fork rehearsal — 2026-12-06, with the post-launch validator

The record of the §3 rehearsal in `docs/MAINNET-DEPLOY-RUNBOOK.md`, run by
`pnpm chain:rehearse:mainnet --name validator` on commit 60cef6c1 with a clean working tree, against an
anvil fork of mainnet at block 26,573,003. It records that run and nothing more. None of it describes
mainnet.

This run replaces `../fork-rehearsal-2026-12-05-acquirer-rotation/` as the launch gate. Steps 1 to 8
are that run's, unchanged; it adds step 9, `ValidateMainnet` (runbook §4.6.1), the read-only check the
live deploy is read back with after launch.

- `mainnet.json`: the deploy record `DeployMainnet` wrote, moved here from the live record's path and
  stamped `forkRehearsal`.
- `rehearsal.json`: the run, with the Timelock, the registry owners, the gas per step, the collection
  figures, the acquirer rotation and, under `validation`, the validator's reads.

## Result

Green, exit 0. Steps 1 to 8 as in the 2026-12-05 acquirer-rotation run: all six registries owned by
the Timelock, none of the 76 swept contracts still owned by the deployer, the tithe on, both
collections exercised, all 10 Uni and ZAMM vaults and both factory defaults rotated to a second
acquirer, and the CULT Uni vault converting twice through it.

## The validator

Run over the state steps 1 to 8 leave, `ValidateMainnet` reads green: the six registries at their
salt-derived addresses, the preset ladder, the Timelock at 86,400s with the Safe as sole admin,
proposer and canceller, 26 record entries owned by the Timelock, and all 15 roster vaults on the
rotated acquirer. It names the eight Uni and ZAMM vaults of the four targets with no reference pool
pinned (all but CULT), as the 2026-12-05 run's open item says, without failing on them.

It was then run on four forks, each altered in one place and reverted before the next:

| altered | the validator said |
| --- | --- |
| MasterRegistry's implementation slot cleared | `MasterRegistry: the proxy points at no implementation with code` |
| NICHE set to HYPE's rung (1,000 units per NFT) | `preset 0: unitPerNFT is not the shipped rung` |
| CurveParamsComputer handed to an outside address | `CurveParamsComputer: owned by 0x9470…5064, not the Timelock` |
| the ZAMM-target Uni vault set back to the deploy's first acquirer | `UniswapV4LP vault 0x0Ea7…6112: left on another acquirer` |

After the last revert it read green again. The alterations were made as the Timelock by impersonation
and are not a procedure.

## Gas

The deployer's total is 144 transactions and 94,078,592 gas, 14,933 above the acquirer-rotation run,
all of it in `DeployMainnet`: 0.094 ETH at 1 gwei, 2.82 ETH at 30 gwei. The runbook's 4.3 ETH funding
covers the 30 gwei case.
