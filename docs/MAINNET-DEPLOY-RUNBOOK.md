# Mainnet deployment — runbook

The mainnet sequence is the Sepolia sequence (`docs/SEPOLIA-DEPLOY-RUNBOOK.md`) with the mainnet
script substituted and the mainnet-only steps added. Where a step below says "as Sepolia §N", that
section is the instruction and this page records only what differs. Nothing here is signed before
the fork rehearsal in §3 passes on the exact commit that will be broadcast.

Written 2026-10-19; §0, §2 and §4 brought current on 2026-12-05. The first launch date, Tuesday
2026-11-17, was not taken (§1).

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
- ~~Two deploy-time choices remain open in `DeployMainnet`: the alignment-target roster and the
  tithe pair.~~ Both settled. The roster is five communities (TAC joins after launch, through the
  Timelock). The tithe ships LIVE at 1% (`hookFeeBips = 100`, `lpFeeRate = 3000`), decided
  2026-11-10; it is switched on by a governed call after the handover (§4.6), not by the deploy.

Read again on 2026-12-05 at mainnet block 26,565,241:

- The deployer has nonce 0 and a balance of **0 ETH**.
- The Safe answers `getOwners()` = `[0x1821BD18CBdD267CE4e389f893dDFe7BEB333aB6]`,
  `getThreshold()` = 1, `nonce()` = 0.
- CreateX has code. The §4.1 salt loop prints `0x` for all twelve addresses: the six proxies and the
  six registries are unspent.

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
| ~~tithe rate~~ settled 2026-11-10: live at 1% | `DeployMainnet._mainnetConfig`, switched on in §4.6 |
| ~~the first curated alignment target~~ settled: five communities | `DeployMainnet` targets array |
| pinning account on a paid plan | the project owner's pinning account |
| the launch date | this section |
| who funds the deployer (the funding transfer links that wallet to the deployer on every explorer) | §4.1 |
| which names serve the mainnet site (`release:point` moves noesis.gwei and noesis.wei together, off Sepolia) | §4.7 |

## 2. Code required before the rehearsal

On one branch, reviewed under the contracts review gate:

1. ~~`DeployMainnet` reads the six salts from `SepoliaSalts.sol` and asserts `SepoliaSalts.DEPLOYER`
   in `run()` as `DeploySepolia` does.~~ Done.
2. ~~`cfg.safe` is the real Safe.~~ Done: `test_theGovernanceSafeIsWired` in
   `test/script/MainnetConfigCompleteness.t.sol` pins it to the deployed address.
3. ~~A post-deploy assertion that every registry's `owner()` is the Timelock.~~ Done:
   `MigrateOwnership.s.sol --sig "verify()"` (§4.5), and the rehearsal sweeps every contract the
   deploy created.
4. ~~The roster entry for the first target.~~ Done: five targets in `DeployMainnet`.
5. ~~`PRE-MAINNET-CHECKLIST` entries 1 and 2 struck.~~ Done 2026-11-06. Entries 3 (A-C5) and 4 (the
   handover) are discharged by the rehearsal and by §4.5 respectively.

## 3. Fork rehearsal (the gate)

As Sepolia §4, against an anvil fork of mainnet, from the vanity deployer address, with
`DeployMainnet` itself and not `DeployAnvil`:

- deploy, then Timelock, then `MigrateOwnership` phase 1 and 2, then the owner assertion;
- one ERC-1155 collection created, one mint, one creator withdraw;
- one ERC-404 collection bought to graduation, so the liquidity module's residual (A-C5) is
  measured and checklist entry 3 can be struck;
- the acquirer rotated (§6): a second `RouteAcquirer` deployed, every launch Uni and ZAMM vault and
  both factory defaults moved onto it through the Safe and the Timelock, and the CULT Uni vault
  converting 0.05 ETH twice through it;
- every launch target's reference pin read back off the registry against the pools `DeployMainnet`
  names (§7), and every launch Uni vault taking 0.05 ETH and converting once: CULT's, SPX6900's and
  MOG's and ZAMM's must buy and add liquidity, and ZAMM's ZAMM vault too, since it reads the same
  checkpoint; MS2's must revert `NoReferencePool()`;
- `ValidateMainnet` (§4.6.1) read green over what the run leaves, then red on four forks each altered
  in one place it checks (a registry proxy, a preset rung, an owner, one vault's acquirer), each
  reverted before the next;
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

Runs on record: `fork-rehearsal-2026-11-13/` (a37800a3), `fork-rehearsal-2026-11-17/` (f5fcfa65),
`fork-rehearsal-2026-12-05/` (7fe66262, whose `contracts/` is `main` at daff0a51),
`fork-rehearsal-2026-12-05-acquirer-rotation/` (fecbdb17),
`fork-rehearsal-2026-12-06-reference-pools/` (7859faf7), `fork-rehearsal-2026-12-06-validator/`
(60cef6c1), `fork-rehearsal-2026-12-07-reference-pools-validator/` (adc33bd6),
`fork-rehearsal-2026-12-07/` (15d54c31), `fork-rehearsal-2026-12-07-zamm-reference/` (6e5928a3),
`fork-rehearsal-2026-12-09/` (6e8f3bda), `fork-rehearsal-2026-12-12/` (a24a3fee) and
`fork-rehearsal-2026-12-15/` (815e1d90), all passing. The 12-06 pair ran side by side, one adding the
deploy's reference pins (§7) and a convert on every launch Uni vault, the other `ValidateMainnet`
(§4.6.1); adc33bd6 was the first run with both. 15d54c31 added the graduated-pool LP fee routing, the
zRouter funding fixes and the on-demand V4 reference mark, but still left ZAMM unpinned and reverting;
6e5928a3 was the first with ZAMM pinned by the deploy, on a tree cut before those landed. The 12-09 run
had both together, and is the first record where ZAMM's ZAMM vault converts off the deploy's checkpoint.
a24a3fee was the launch gate: the deploy's ZAMM kind-1 pin and the cold-reference handling in the
vaults, on `main`; the launch was broadcast from `main` after it. The 12-15 run is the first since the
launch: it reads ZAMM's pin back as the checkpoint of the exact pool `DeployMainnet` names and
converts ZAMM's ZAMM vault off it, on the launched tree.

Since the launch, the head of mainnet is no longer launch day (the deployer's nonce is spent and the
registry addresses hold code), so the rehearsal forks the block before the launch's deploy block,
which it reads from `contracts/deployments/mainnet-launch.json`; `--fork-block` names another. The
live record at `contracts/deployments/mainnet.json` is held aside for the deploy step and put back.

**Reference pools.** The acquirer-rotation run found that `DeployMainnet` pinned no reference pool, so every Uni and
ZAMM vault's convert reverted `NoReferencePool()` until the Timelock pinned one; the run pinned
CULT's by hand. `DeployMainnet` now pins CULT's, SPX6900's and MOG's V3 pools and ZAMM's ZAMM pool as it registers
each target, and the 2026-12-06 and 2026-12-07 runs read every pin back and convert each launch Uni
vault (step 9). ZAMM has no V3 pool; the deploy pins its ZAMM V0 pool through a checkpoint as a kind-1
reference. The `zamm-reference` run of 2026-12-07 is the first with ZAMM pinned, and converts its ZAMM
vault too, as do the 2026-12-09 and 2026-12-15 runs; `fork-rehearsal-2026-12-12/` reads the pin back
as well. MS2 has no pool the deploy can pin and launches unpinned; §7 says what its vaults can and
cannot do.

## 4. Launch day

Sepolia §3 to §7 is the sequence; this section is that sequence with every mainnet value filled in,
so it can be run top to bottom. Everything before §4.2 is read-only. Every broadcast signs from the
`noesis-deployer` keystore (Sepolia §1.5); no key goes in the environment.

Set once, in the shell every step below runs in:

```sh
cd <repo root>
export MAINNET_RPC_URL=<an archive mainnet RPC>     # Sepolia §3.3: archive, or the deploy fails partway
export ETHERSCAN_API_KEY=<key>                       # for --verify; or drop --verify and verify after
DEPLOYER=$(sed -n 's/.*constant DEPLOYER = \(0x[0-9a-fA-F]\{40\}\);.*/\1/p' contracts/script/SepoliaSalts.sol)
SAFE=0xBCE7DF8d399F145745C660DecB9ef50CA723d262
```

### 4.1 Preflight

1. **The tree.** HEAD is the commit the §3 rehearsal passed on, CI is green on it, and
   `git status --porcelain` is empty.
2. **The salts are unspent.** Run the loop in Sepolia §3.2 with `RPC=$MAINNET_RPC_URL`. All twelve
   code fields read `0x`, and the six addresses are the ones `SepoliaSalts.sol` documents.
3. **The keystore is the deployer.** `cast wallet address --account noesis-deployer` prints `$DEPLOYER`.
4. **The deployer is funded and the price is sane.**

   ```sh
   cast nonce   "$DEPLOYER" --rpc-url "$MAINNET_RPC_URL"            # must be 0
   cast balance "$DEPLOYER" --rpc-url "$MAINNET_RPC_URL" --ether
   cast gas-price --rpc-url "$MAINNET_RPC_URL"
   ```

   The deploy is about 92.5M gas (§3). Fund for a 30 gwei spike with margin, about 4.3 ETH, and do
   not broadcast into a spike. The funding transfer is the one public link between the deployer and
   another wallet; decide which wallet sends it before the day (§1).
5. **The reference pools still hold.** `DeployMainnet` pins the three pools §7 names, and the
   registry's probe runs inside the deploy, so a pool that has stopped answering a 30-minute TWAP
   fails the deploy's simulation before anything is sent. What the probe does not check is depth or
   price. For each of the three, read `liquidity()` and the 30-minute TWAP and compare it with the
   token's deep venue, as §7 did. A pool that has drained, or whose TWAP sits more than 5% from the
   deep price, would fail every convert's price floor. Change `DeployMainnet` and re-run §3 rather
   than broadcast it.

### 4.2 Broadcast

```sh
cast block-number --rpc-url "$MAINNET_RPC_URL"     # write it down: the log-scan floor for §4.3
cd contracts
forge script script/DeployMainnet.s.sol \
  --rpc-url "$MAINNET_RPC_URL" \
  --account noesis-deployer --sender "$DEPLOYER" \
  --broadcast --slow --verify
cd ..
```

No `--code-size-limit` flag: mainnet enforces EIP-170 regardless, and the diet gate in CI is what
proves the contracts fit (Sepolia §3.1). `run()` refuses any sender but `$DEPLOYER` in simulation, so
a wrong keystore fails before anything is sent. The run writes `contracts/deployments/mainnet.json`.
There is no showcase seed on mainnet (Sepolia §5.2 does not apply).

### 4.3 Address record and bindings

```sh
cd app
pnpm exec tsx scripts/dev-chain/sepolia-config.ts --chain mainnet --deploy-block <block from 4.2>
cd ../contracts && forge build --skip "*/test/**" "*/script/**" "src/vaults/zamm/**"
cd ../app && pnpm wagmi:generate
git diff --exit-code src/generated/contracts.ts      # must be clean; a diff is a stop (Sepolia §5.4)
cd ..
```

The first command writes `app/src/config/mainnet-deployment.json` and refuses any address without
code on chain 1. Commit it with `contracts/deployments/mainnet.json` in one commit naming the block,
and let CI go green on that commit before §4.7 builds from it.

### 4.4 Timelock

```sh
cd contracts
export SAFE_ADDRESS=$SAFE            # do NOT set TIMELOCK_MIN_DELAY: unset is the 24h mainnet delay
forge script script/DeployTimelock.s.sol --rpc-url "$MAINNET_RPC_URL" \
  --account noesis-deployer --sender "$DEPLOYER" --broadcast
export TIMELOCK_ADDRESS=<the address it printed>
```

### 4.5 Hand ownership to the Timelock

`MigrateOwnership` reads every address from the environment. This exports them from the record
§4.2 wrote, mapped exactly as the rehearsal maps them; `ZROUTER` stays unset because mainnet reuses
the canonical router, which the deployer does not own.

```sh
eval "$(jq -r '
  def nz: select(. != null and . != "0x0000000000000000000000000000000000000000");
  .contracts as $c | .factories as $f | [
    ["PROTOCOL_TREASURY",$c.ProtocolTreasury], ["FEATURED_QUEUE_MANAGER",$c.FeaturedQueueManager],
    ["QUERY_AGGREGATOR",$c.QueryAggregator], ["GLOBAL_MESSAGE_REGISTRY",$c.GlobalMessageRegistry],
    ["COMPONENT_REGISTRY",$c.ComponentRegistry], ["ALIGNMENT_REGISTRY",$c.AlignmentRegistry],
    ["MASTER_REGISTRY",$c.MasterRegistry], ["TARGET_REQUEST_REGISTRY",$c.AlignmentTargetRequestRegistry],
    ["LAUNCH_MANAGER",$c.LaunchManager], ["CURVE_PARAMS_COMPUTER",$c.CurveParamsComputer],
    ["ERC404_FACTORY",$f.ERC404], ["DEPLOY_BOND_ESCROW",$c.DeployBondEscrow],
    ["ERC1155_FACTORY",$f.ERC1155], ["ERC721_FACTORY",$f.ERC721],
    ["DYNAMIC_PRICING_MODULE",$c.DynamicPricingModule], ["MODULE_MERKLE_GATING",$c.ModuleMerkleGating],
    ["MODULE_UNIV4_DEPLOYER",$c.ModuleUniV4Deployer], ["MODULE_ZAMM_DEPLOYER",$c.ModuleZAMMDeployer],
    ["ERC404_STAKING_MODULE",$c.ERC404StakingModule], ["METADATA_RESOLVER_ROUTER",$c.MetadataResolverRouter],
    ["METADATA_OVERLAY_MODULE",$c.MetadataOverlayModule], ["TOKEN_TIER_BAND_RESOLVER",$c.TokenTierBandResolver],
    ["UNI_VAULT_FACTORY",$f.UNI], ["AAVE_VAULT_FACTORY",$f.AAVE], ["ZAMM_VAULT_FACTORY",$f.ZAMM],
    ["UNI_TITHE_HOOK_FACTORY",$c.UniTitheHookFactory]
  ][] | select(.[1] | nz) | "export \(.[0])=\(.[1])"' deployments/mainnet.json)"
```

Then the two phases (Sepolia §5.5 explains the roles and the clock):

```sh
# Phase 1, from the Timelock. Print the batch, propose it through the Safe (app.safe.global,
# Ethereum, the Safe above), wait out the 24h delay, execute it. Each request is valid for 48h.
forge script script/MigrateOwnership.s.sol --sig "printRequestBatch()" --rpc-url "$MAINNET_RPC_URL"

# Phase 2, from the deployer, inside the 48h window. Asserts the result before it lands.
forge script script/MigrateOwnership.s.sol --rpc-url "$MAINNET_RPC_URL" \
  --account noesis-deployer --sender "$DEPLOYER" --broadcast

# Read it back against the chain, not the simulation (Sepolia §6.6).
forge script script/MigrateOwnership.s.sol --sig "verify()" --rpc-url "$MAINNET_RPC_URL"
```

### 4.6 Switch the tithe on

A second governed call, possible only once the Timelock owns `ModuleUniV4Deployer`, so it is a
second 24h proposal after §4.5. **Every Uni-V4 collection that graduates before it executes keeps no
alignment hook, for good** (Sepolia §5.6). The first collection is an ERC-1155 open edition, which
does not graduate, so it can open before this lands; no ERC-404 should be launched until it has.

```sh
forge script script/EnableAlignmentTithe.s.sol --sig "printEnableBatch()" --rpc-url "$MAINNET_RPC_URL"
# propose that one call through the Safe, wait 24h, execute it, then:
forge script script/EnableAlignmentTithe.s.sol --sig "verify()" --rpc-url "$MAINNET_RPC_URL"
```

### 4.6.1 Read the deploy back

`script/ValidateMainnet.s.sol` is the mainnet counterpart of `ValidateSepolia`. It writes nothing
and reads the live chain against what this repo says the deploy is: the six registry proxies at the
addresses the salt set derives for the deployer, each with an implementation; the LaunchManager
carrying the `LaunchPresets` ladder; the Timelock at the 24h delay with the Safe as its only admin,
proposer and canceller, every contract in the record that answers `owner()` owned by the Timelock (a
vault by its factory), and the emergency revoker, PROTOCOL_ROLE and the stamped hook owner moved to
it; and the 15 roster vaults registered and bound to their targets, with every Uni and ZAMM vault on
its factories' default acquirer, built with the canonical zRouter and zQuoter and the roster's known
venues. It names the vaults that have no reference pool pinned yet (§3, open) without failing on them.

```sh
TIMELOCK_ADDRESS=$TIMELOCK forge script script/ValidateMainnet.s.sol --rpc-url "$MAINNET_RPC_URL"
cd ..
```

**Expected result.** Exit 0 and `MAINNET DEPLOY VALIDATED`. Run it again after any governed change
to these (a preset, an owner, an acquirer rotation, §6), and before the app is published (§4.7).

### 4.7 Publish the app

From the commit that carries the §4.3 record, with CI green on it. `app/scripts/ipfs-dist/RUNBOOK.md`
has the detail; Sepolia §7.1.1 and §7.1.2 cover the art service and the upload worker, which for a
mainnet bundle that offers uploads needs `UPLOAD_CHAIN_ID=1`, a mainnet `UPLOAD_RPC_URL` and the
mainnet `UPLOAD_REGISTRY`.

```sh
cd app
export VITE_ART_SERVICE=https://<art-service-origin>
export PINATA_JWT=<jwt>                    # this shell only
pnpm release:mainnet                       # preflight --probe, build:ipfs, record, pin; prints the CID
curl -sI "https://ipfs.io/ipfs/<cid>/"     # an independent gateway retrieves it, before the chain is touched

export NOESIS_NAMES_ACCOUNT=<keystore account that owns noesis.gwei and noesis.wei>
pnpm release:point <cid>                   # simulates against mainnet; signs nothing
pnpm release:point <cid> --broadcast       # one transaction per name; reads both records back
pnpm release:verify <cid> mainnet          # both names serve the CID; the bundle is chain 1
```

Then load `https://noesis.gwei.domains/`, check the footer names the commit, and walk one deep link
(`#/collections`).

## 5. After launch

- The first collection is created from the live site by its creator, and one mint from a second
  wallet is observed. Set 2026-10-19: a timed open edition on the ERC-1155 rail, 0.01 ETH a piece,
  a 72-hour window, open supply, created and withdrawn by the project owner's wallet.
- The announcement is posted by the account it is published under.
- What is irreversible (Sepolia §8) is unchanged here, with one addition for mainnet: from the
  handover on, the Safe's signer set is the protocol's root of trust.

## 6. Rotating the acquirer

Every Uni and ZAMM vault buys its token through one `RouteAcquirer`, which it reaches through an
address its factory owner can change. The acquirer is stateless and ownerless, and what it routes
through (the zRouter, the zQuoter and the known-venue table) is fixed when it is built. A defect in
how a vault buys its token is therefore repaired by deploying a corrected acquirer and moving the
vaults onto it in one governed batch, not by deploying new vaults. A vault checks every buy itself,
against its minimum out and the exact ETH it spent, so a bad acquirer can fail a convert but cannot
take the vault's funds.

`script/RotateAcquirer.s.sol` carries the procedure; the §3 rehearsal runs it end to end on the fork
(step 8). Build the fix into `RouteAcquirer` or into `DeployMainnet`'s config first (the router,
the quoter, or a token's `knownVenue`), on a reviewed commit, with a fork test showing the failing
token bought.

```sh
cd contracts
export DEPLOY_RECORD=deployments/mainnet.json

# 1. Deploy the new acquirer. Any key can: the contract has no owner.
forge script script/RotateAcquirer.s.sol --sig "deployAcquirer()" --rpc-url "$MAINNET_RPC_URL" \
  --account noesis-deployer --sender "$DEPLOYER" --broadcast
export NEW_ACQUIRER=<the address it printed>

# 2. Print the batch: setDefaultAcquirer on both vault factories, then setVaultAcquirer for every
#    Uni and ZAMM vault in the record, each through its own factory. With TIMELOCK_ADDRESS set it
#    also prints the propose() calldata the Safe sends to the Timelock.
TIMELOCK_ADDRESS=$TIMELOCK forge script script/RotateAcquirer.s.sol --sig "printRotationBatch()" \
  --rpc-url "$MAINNET_RPC_URL"

# 3. Propose it through the Safe, wait out the 24h delay, execute it (§4.5's path).

# 4. Read it back: both factory defaults and every vault in the record hold the new acquirer.
forge script script/RotateAcquirer.s.sol --sig "verify()" --rpc-url "$MAINNET_RPC_URL"

# 5. And the whole deploy (§4.6.1), which checks the new acquirer is built the way DeployMainnet
#    builds one.
TIMELOCK_ADDRESS=$TIMELOCK forge script script/ValidateMainnet.s.sol --rpc-url "$MAINNET_RPC_URL"
```

The batch is built from the record's vault list. A vault the Timelock deployed after launch is not
in the record: add its `setVaultAcquirer` call to the batch, or add the vault to the record first.
Vaults deployed after the batch executes take the new default and need nothing. The Aave
endowment vaults buy nothing and have no acquirer.

Until the batch executes, the vaults keep buying through the old acquirer. A convert that fails
there reverts and leaves the contributions pending, so nothing is lost while the proposal waits; the
converts go through once it lands.

## 7. Reference pools

A Uni or ZAMM vault prices every swap it makes against the reference pool the alignment registry
holds for its `(target, token)`: the buy in a convert, and the sale of the token fees its position
earns. The floor is the pool's 30-minute TWAP less the vault's 5% deviation, so a sandwich cannot move
it within a transaction. Without a pinned pool the vault reverts `NoReferencePool()` rather than swap
unguarded. The registry accepts three kinds: a Uniswap V3 pool the canonical factory deployed for
exactly `{token, WETH}` and that answers `observe` over the window (kind 0); a ZAMM pool against ETH,
named by the `ZAMMReferenceCheckpoint` the registry's checkpoint factory deployed for it (kind 1); and a
hookless V4 pool against another target's token (kind 2, below). It checks origin, not depth. Depth is
the pinning owner's judgement.

`DeployMainnet` pins these as it registers each target (`AlignmentTargetConfig.referencePool`, over
`twapSeconds`, 1800s). They were measured on mainnet at block 26,572,060:

| target | V3 pool | WETH in it | 30-min TWAP against the deep venue |
| --- | --- | ---: | --- |
| CULT | 1%, `0xC4ce8E63921b8B6cBdB8fCB6Bd64cC701Fb926f2` | ~1,105 | it is the deep venue |
| SPX6900 | 0.3%, `0x7C706586679Af2BA6D1A9fC2DA9C6aF59883fdD3` | ~29 | 0.15% under the V2 pair (~2,451 WETH) |
| MOG | 1%, `0x7832310Cd0de39c4cE0A635F34d9a4B5b47fd434` | ~1.2 | 0.8% under the V2 pair (~1,164 WETH) |
| MS2 | none usable | | |
| ZAMM | none; pinned to its ZAMM V0 1% pool as kind 1 (below) | | |

MOG's pool is thin. It is the deepest V3 tier MOG has (its 0.05% pool holds under 0.001 WETH and sits
3.8% off), and arbitrage against the V2 pair holds it to the market. Lowering the floor means holding
the pool off the market for most of 30 minutes and paying arbitrage the whole time, and it pays only
on the MOG converts that land in that window. Pin a deeper MOG pool (§7, pinning one later) if one
appears.

Neither ZAMM's market nor MS2's is a V3 pool:

- **ZAMM** trades on the original ZAMM deployment's 1% pool, keyed through the Coins ledger (~3.2 ETH
  at block 26,572,060). A ZAMM pool keeps V2-style price accumulators (`price0CumulativeLast`,
  `price1CumulativeLast`), which give a TWAP as manipulation-resistant as V3's once a checkpoint at
  least a window old is recorded. **The deploy pins it**: it creates that pool's
  `ZAMMReferenceCheckpoint` from ZAMM's known venue and pins it as a kind-1 reference over 30 minutes. A vault's convert pokes
  the checkpoint, so no keeper is needed; the floor reads once the checkpoint is a window old, which the
  24h Timelock handover alone guarantees before launch. To re-pin it later, to the same pool or another
  ZAMM pool if ZAMM's market moves, use `PinZammReference.s.sol`: `createCheckpoint()` when the batch is
  proposed, so the Timelock delay warms a new checkpoint before the pin lands, then `printPinBatch()`
  for the Safe and `verify()` after execution. `ZAMM_REFERENCE_ZAMM`, `ZAMM_REFERENCE_FEE_OR_HOOK` and
  `ZAMM_REFERENCE_BY_ERC20` name a pool other than the deploy's.
- **MS2** is not pinned by the deploy. Its canonical market is the V4 CULT/MS2 1% / 200 pool, which has no hook (pool id
  `0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33`); its ETH price is that pool's
  price times CULT's. V4 core keeps no price history, so the registry prices it as a V4 reference
  (kind 2): the pool's time-weighted price from `V4PriceCheckpoint`, which averages what callers have
  recorded of the pool, times CULT's V3 TWAP. `PinLaunchReferences.s.sol` pins it, over 30 minutes,
  through the Timelock. MS2's only V3 pool against WETH (1%, `0xdC7e9E9808BB28aa4cbef08Fe604C4AB4CfE0402`)
  holds no liquidity and sits at the minimum tick. **Never pin that one**: it prices MS2 at nothing.

**Sweeping a V4-priced target: the sweep marks it.** Nothing keeps a V4 reference's checkpoint recorded on
a timer; there is no keeper and no standing cost. A read reverts unless the pool was recorded within the
window just before it (`CheckpointHistoryTooShort`, `CheckpointHistoryStale`, `CheckpointCoverageTooThin`).
Records older than the window do not count, so a checkpoint marked last week is as cold as one never marked.

Every `convertAndAddLiquidity` against a V4 reference records the pool first. If the read would fail, the
convert keeps that record, emits `ReferenceWarming`, returns 0 and converts nothing; the pending ETH waits.
A record weighs nothing in its own block, so the sweeper retries in later blocks. From cold:

1. Call `convertAndAddLiquidity` three times, five minutes apart. Each returns 0 and records the pool,
   at about 60,000 to 75,000 gas over a plain revert.
2. Call it again half an hour after the first. It converts.

A vault swept every few minutes stays warm and converts without waiting. `contracts/scripts/v4-reference-status.sh`
(`RPC_URL`, `REGISTRY`, `TOKEN`) reports whether a read works now and, if not, why. It sends nothing.

Fee collection marks the pool too. A Uni vault's `claimFees` and `claimFeesAsDelegate`, and a ZAMM vault's
`harvest`, record the pool before they sell the vault's token-side fees. If the read would fail, they still
collect and pay the ETH side, and leave the token in the vault. The next collect that can read the price
sells it with whatever has arrived since. A claim never reverts because the reference is cold.

The pin works the same way. Setting a V4 reference refuses until the checkpoint can read the window, so run
`PinLaunchReferences.s.sol --sig 'recordMs2Pool()'` three times, five minutes apart, and have the Timelock
execute the batch half an hour after the first. Check it first with `v4-reference-status.sh` by pool
(`CHECKPOINT`, `POOL_ID`, `WINDOW`).

The 30-minute window is a trade. Every sweep from cold waits the window out, so a shorter window halves
the wait. It also halves what it costs to move the floor. On the mainnet fork of
2026-12-07, moving MS2's floor 5% cost about 0.002 ETH in pool fees at 30 minutes and 0.004 ETH at an
hour. The sweeper marks every record itself, so it can make that move on its own convert. The move pays
when the convert swaps more than about twenty times its cost: roughly 0.04 ETH at 30 minutes, 0.08 ETH
at an hour. Those figures assume six records in the window. A sweep from cold reads at the coverage floor,
three records, where one sandwiched record is a third of the price instead of a sixth, so the one-record
move costs less there. `PinLaunchReferences.s.sol` records the reasoning beside the constant.

Until MS2 is pinned, its Uni and ZAMM vaults:

- **can** be chosen by a creator and receive their alignment share: every contribution, a
  graduation's share included, is held as pending ETH, and nothing is lost;
- **cannot** convert: `convertAndAddLiquidity` reverts `NoReferencePool()`, so the pending ETH buys
  no token and adds no liquidity until a pin lands. The first convert after the pin deploys all of it.

The Aave endowment vaults buy nothing and read no reference; they work for all five targets.

**Pinning one later.** The registry is owned by the Timelock, so a pin is one governed call,
`AlignmentRegistryV1.setReferencePool(targetId, token, (pool, 0, 1800))`. The Safe proposes it, and it
executes after the 24h delay (§4.5's path). The probe runs on execution, so a pool that cannot serve
the window reverts the call and pins nothing. A pool earns a pin when it is canonical, pairs the token
with WETH, holds real liquidity at the market price, and has been there for at least the 30-minute
window. If a new pool is opened or seeded at a fair price, wait out the window before proposing: a
TWAP straddling the move blends the old price in. A pool seeded by the platform for its own token is
priced by the party being priced, and says so to anyone who reads the pin. Repinning another target
is the same call with a new pool. A pin that no longer serves its window (cardinality, or a drained
pool) makes that target's converts revert inside the floor until it is repinned.

