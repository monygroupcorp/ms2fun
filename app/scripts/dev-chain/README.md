# dev-chain

Local anvil mainnet-fork dev loop for the new platform contracts (registries, factories,
modules). This is the viem replacement for the retired ethers-v5 loop now in
`legacy/scripts/local-chain/`.

> Scope: the **new platform** only. The EXEC404 / Cult Executives fossil is already deployed
> elsewhere and is read directly at its mainnet address on the fork — it is not deployed here.

## Usage

```bash
# 1. Start the fork (reads MAINNET_RPC_URL from repo-root .env; never prints it).
pnpm chain:fork            # leave running in its own terminal

# 2. In another terminal: deploy + write src/config/local-deployment.json.
pnpm chain:deploy
```

### Running this channel on another port

`ANVIL_PORT` moves the whole mainnet channel. Export it once and `chain:fork`, `chain:deploy`,
`chain:check`, `chain:stop`, the dev server's `/__rpc/mainnet` proxy, the local chain's declared
rpc — the one a wallet is asked to add — and the `@fork` e2e suite's injected wallet
(`e2e/fixtures/anvilWallet.ts`) all follow it; no file is edited to run a second channel:

```bash
ANVIL_PORT=8600 pnpm chain:fork     # terminal 1
ANVIL_PORT=8600 pnpm chain:deploy   # terminal 2
ANVIL_PORT=8600 pnpm dev            # the proxy target is read at dev-server startup
ANVIL_PORT=8600 pnpm test:e2e       # same export, or the wallet signs on a different fork
```

Unset, every path is the `:8545` loop exactly as documented above. A value that is not a port
number is refused up front rather than passed to anvil. Each port keeps its OWN ownership record —
`:8545` uses `/.anvil.pid` as it always has, any other port uses `.cache/anvil-<port>.pid` — so two
channels cannot overwrite each other's and orphan a fork.

> `:8546` already belongs to the **Sepolia** channel (`SEPOLIA-CHANNEL.md`), which is a different
> fork at a different chain id. Pointing the mainnet channel there while that one runs is refused
> by the port guard; pick another port.

## Mainnet fork rehearsal

```bash
pnpm chain:rehearse:mainnet [--port 8547] [--fork-block <n>] [--no-tithe] [--name <suffix>] [--overwrite] [--keep-fork]
```

This is the gate in `docs/MAINNET-DEPLOY-RUNBOOK.md` §3, and it is not the dev loop above.
It starts its own fork on `:8547` (chain id 1, mainnet's code-size limit) and runs the launch-day
scripts in launch-day order: `DeployMainnet` from the vanity deployer, `DeployTimelock`,
`MigrateOwnership` phase 1 executed by the Timelock (proposed by the Safe, delay crossed) and phase 2
by the deployer, then `verify()`. Then it sweeps every contract the deploy created for one still owned
by the deployer, switches the tithe on through the same governed path, and runs
`ForkRehearsalCollections`: one ERC-1155 created, minted and withdrawn, and one ERC-404 bought out and
graduated with the liquidity module's residual measured. Last it rotates the acquirer (runbook §6):
`RotateAcquirer` deploys a second `RouteAcquirer`, the Safe and the Timelock move every Uni and ZAMM
vault and both factory defaults onto it, and the CULT Uni vault converts 0.05 ETH twice through it.
Then `ValidateMainnet`, the read-only check of the live deploy (runbook §4.6.1), must read green, and
must read red on four forks each altered in one place it checks, each reverted before the next.
The record is written to `contracts/deployments/fork-rehearsal-<date>/` (`-<suffix>` appended under
`--name`), and the fork is stopped.

What it fakes is stated in the script's header. Nothing is signed: the deployer, the Safe and the
collection wallets are impersonated. The 24h Timelock delay and the bonding open time are warped.
`contracts/deployments/mainnet.json` is the live record's path, so the run refuses to start while it
exists and moves what `DeployMainnet` writes there into the record directory.

## Notes

- **Addresses are non-deterministic.** `DeployAnvil.s.sol` derives CreateX salts from
  `block.timestamp`, so every deploy yields fresh addresses. `chain:deploy` rewrites
  `src/config/local-deployment.json` each time — never trust the committed snapshot.
- The committed `local-deployment.json` is a zero-address placeholder so typecheck/build pass
  without a live fork. To stop the regenerated file from showing as dirty in git:
  `git update-index --skip-worktree app/src/config/local-deployment.json`.
- **Seeding is intentionally not ported.** Task-zero ports only the deploy bridge. The demo
  collection world (the old `scenarios/*`) is rebuilt in Phase 3 on the typed viem domain layer
  - the real create flows.
- **Port-ownership guard needs one of `lsof`, `ss`, or `fuser`.** `fork.sh` and `stop.sh` probe
  the channel's port before starting or stopping the fork, so they never touch a process this repo
  did not start. `ss` ships with `iproute2` and is present on most Linux boxes; `lsof` and `fuser` also
  work if installed. With none of the three available, both scripts refuse to start or stop
  rather than guess at the port's state.
- **The app reaches this fork same-origin, through the dev server.** `pnpm dev`/`pnpm preview`
  proxy `/__rpc/mainnet` to `http://localhost:8545` — or to `ANVIL_PORT` where it is set
  (`vite.config.ts`); the app's own transport
  uses that path, never a plain loopback URL, so it clears the page's CSP and Chrome's Local
  Network Access gate. A **wallet** adding this network manually still needs the absolute RPC —
  the wallet is a separate app, not the page, so neither the CSP nor the proxy applies to it. That
  URL is the chain's declared rpc (`src/lib/chains.ts`), and it follows `ANVIL_PORT` through the
  same resolver the proxy uses, so a wallet added while the channel runs on `:8600` is told
  `:8600`. Vite inlines the value at startup, so a changed `ANVIL_PORT` needs a dev-server
  restart — the same restart the proxy target already needs.
