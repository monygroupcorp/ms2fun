# Mainnet deployment — runbook

The mainnet sequence is the Sepolia sequence (`docs/SEPOLIA-DEPLOY-RUNBOOK.md`) with the mainnet
script substituted and the mainnet-only steps added. Where a step below says "as Sepolia §N", that
section is the instruction and this page records only what differs. Nothing here is signed before
the fork rehearsal in §3 passes on the exact commit that will be broadcast.

Written 2026-10-19. The first launch date, Tuesday 2026-11-17, was not taken (§1).

## 0. Starting state

Read on 2026-10-19 against `main` at 8a3f798b and live chain state, with later reads dated inline:

- Sepolia is deployed (2026-09-28) from the salt set in `script/SepoliaSalts.sol`; the site is a
  pinned bundle behind a `.gwei` name and answers.
- The deployer `0x000888695d3e361434f67D9dbd110f1A443822b9` has nonce 0 on mainnet. Nothing has
  touched the CREATE3 addresses there.
- `script/DeployMainnet.s.sol` reads its six salts from `SepoliaSalts.sol` and refuses any sender
  but `SepoliaSalts.DEPLOYER`. The Sepolia set is reusable on mainnet because CreateX's guarded salt
  carries no chain id and the collision proxy is per chain. Read 2026-10-30: CreateX is on mainnet
  and all six derived addresses are empty there.
- Read 2026-11-10: `cfg.safe` is the 1-of-1 Safe at `0xBCE7DF8d399F145745C660DecB9ef50CA723d262`,
  owned solely by `0x1821BD18CBdD267CE4e389f893dDFe7BEB333aB6` (the project owner), wired into
  `DeployMainnet._mainnetConfig()`.
- The two-phase ownership handover (`script/MigrateOwnership.s.sol`) had not been executed on any
  chain: `MasterRegistry.owner()` on Sepolia was still the deployer. On mainnet `DeployMainnet`
  passes the real Safe as `cfg.safe`, so `DeployCore` constructs no `MockSafe`; governance itself is
  installed by `DeployTimelock` and the handover (Sepolia §5.5, §9). Nothing yet asserts the
  registries' owner after the handover (`contracts/docs/PRE-MAINNET-CHECKLIST.md`, entry 4).
- Two deploy-time choices remain open in `DeployMainnet`: the alignment-target roster and the
  tithe pair `hookFeeBips` / `lpFeeRate`. The tithe switch ships OFF either way.

## 1. Launch schedule and open decisions

**Status, read 2026-11-17: the 11-17 window was not taken, and no replacement date is set.** The
schedule below is kept as the order of work; its dates are a record until a new launch day is set.

The target was **Tuesday 2026-11-17**, set on 2026-10-19. Mainnet follows two conditions: one tester
outside the project has completed an end-to-end run on Sepolia, and the testnet announcement has been
posted, so the launch reaches an existing audience. The chain work does not wait for either.

| when | what |
| --- | --- |
| week of 10-20 | the four decisions in the table below; the code in §2 on one branch |
| 10-23 | Sepolia ownership handover executed and asserted (the first time on any chain) |
| ~~10-24~~ 11-10 | the Safe created on mainnet, its address committed |
| by 11-06 | one outside tester's end-to-end run observed; the testnet announcement posted |
| 11-09 | fork rehearsal on the merge commit (§3); deployer funded |
| 11-16 | freeze; rehearsal re-run on the exact broadcast commit |
| **11-17, 06:00 to 09:00 UTC** | launch day (§4) |
| 11-18 | first collection created and bought once; announcement for mainnet |

Decisions that gate the date:

| decision | where it lands |
| --- | --- |
| ~~Safe signers and threshold~~ settled: 1-of-1, the project owner as sole signer | address in `DeployMainnet._mainnetConfig` |
| tithe rate, or "OFF at launch, rate decided before the first enable" | `DeployMainnet._mainnetConfig` |
| the first curated alignment target | `DeployMainnet` targets array |
| pinning account on a paid plan | the project owner's pinning account |

## 2. Code required before the rehearsal

On one branch, reviewed under the contracts review gate:

1. ~~`DeployMainnet` reads the six salts from `SepoliaSalts.sol` and asserts `SepoliaSalts.DEPLOYER`
   in `run()` as `DeploySepolia` does.~~ Done.
2. ~~`cfg.safe` is the real Safe.~~ Done: `test_theGovernanceSafeIsWired` in
   `test/script/MainnetConfigCompleteness.t.sol` pins it to the deployed address.
3. A post-deploy assertion (in the verify step or `DeployCore`) that every registry's `owner()` is
   the Timelock, so a skipped handover fails loudly.
4. The roster entry for the first target.
5. `PRE-MAINNET-CHECKLIST` entries 1 and 2 struck with their evidence (the site has published; the
   scheduled deep-invariant job completed on 2026-10-04, 10-11 and 10-18).

## 3. Fork rehearsal (the gate)

As Sepolia §4, against an anvil fork of mainnet, from the vanity deployer address, with
`DeployMainnet` itself and not `DeployAnvil`:

- deploy, then Timelock, then `MigrateOwnership` phase 1 and 2, then the owner assertion;
- one ERC-1155 collection created, one mint, one creator withdraw;
- one ERC-404 collection bought to graduation, so the liquidity module's residual (A-C5) is
  measured and checklist entry 3 can be struck;
- gas totals recorded.

One command runs all of it, starting and stopping its own fork, and writes the record:

```
cd app
pnpm chain:rehearse:mainnet      # MAINNET_RPC_URL from the environment or the repo-root .env
```

**Expected result.** Exit 0. It exits non-zero on any failed step, on any registry whose owner is not
the Timelock, and on any contract the deploy created that is still owned by the deployer after the
handover. What it fakes (the signing, and the waits it warps) is listed in
`app/scripts/dev-chain/README.md`.

**Gas and funding.** Measured 2026-10-19 with `DeployAnvil` on a mainnet fork at block 26,225,916:
104 transactions, 92,541,481 gas. At a 1 gwei effective price that is about 0.09 ETH; at a 30 gwei
spike about 2.8 ETH. Fund the deployer for the spike case with margin (about 4.3 ETH), and do not
broadcast into a spike.

**Record.** Write the run under `contracts/deployments/fork-rehearsal-<date>/`, as the 2026-09-28
Sepolia rehearsal was.

Runs on record: `fork-rehearsal-2026-11-13/` (a37800a3) and `fork-rehearsal-2026-11-17/` (f5fcfa65),
both passing. Neither is the freeze run: the rehearsal is re-run on the exact commit that will be
broadcast.

## 4. Launch day

As Sepolia §3 (preflight: salts unspent on this chain, deployer nonce 0, balance), §5.1 (broadcast
with `--slow --verify`), §5.3 (address record, `deployments/mainnet.json`), §5.4 (bindings),
§5.5 (Timelock and handover, executed the same day), §6 (presets, quoter wiring, families, ownership
moved). Mainnet has no showcase seed (§5.2 does not apply), and the tithe stays off (§5.6 does not
apply until the rate is decided and the first graduation has been observed).

Then §7: `VITE_CHAIN_ID=1`, the art service probed, both targets built from the commit that carries
the address record, the CAR pinned, an independent gateway fetch, the contenthash set, the footer
commit checked, one deep link walked.

## 5. After launch

- The first collection is created from the live site by its creator, and one mint from a second
  wallet is observed. Set 2026-10-19: a timed open edition on the ERC-1155 rail, 0.01 ETH a piece,
  a 72-hour window, open supply, created and withdrawn by the project owner's wallet.
- The announcement is posted by the account it is published under.
- What is irreversible (Sepolia §8) is unchanged here, with one addition for mainnet: from the
  handover on, the Safe's signer set is the protocol's root of trust.
