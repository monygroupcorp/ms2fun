# Checkpoint keeper

## The issue, plainly

MS2's only liquid market is a Uniswap V4 pool (CULT/MS2, hookless, 1% / 200, id
`0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33`). The V3 pools used for every
other reference in this project keep their own price history automatically — every swap writes an
observation, for free, as part of the pool's own code. V4 does not: a hookless V4 pool exposes only
its current tick and remembers nothing about where it has been. That is a V4 design choice (price
history became opt-in, through a hook, instead of built in), not a bug, but it means MS2's pool keeps
no history on its own.

The vault floors need that history anyway, to resist a swap that moves the pool and converts against it
in the same transaction. So `V4PriceCheckpoint` exists to keep it externally: anyone may call
`record(poolId)` to write the pool's current tick down, and the floors read the time-weighted average
of what has been written over the past hour.

That average fails closed: a read reverts `CheckpointCoverageTooThin` once the records in its hour
weigh less than half of it, and a record cannot be built up in one call — each one only weighs the
seconds it stood, capped at 300, so reaching half an hour of weight from cold takes several calls
spread over real time, not one transaction. So if nothing keeps writing:

- `setV4Reference` refuses to pin MS2 (the pin checks the checkpoint already serves the pool over the
  window), and
- once pinned, every MS2 vault's floor, and with it every convert, reverts until writing resumes.

**Why that costs ETH, and why there's no version of this that's free:** every write is a mainnet
transaction, and mainnet transactions cost gas at whatever the network's base fee is that block, with
no ceiling of its own. Keeping anything freshly written on L1, forever, autonomously, costs recurring
real money — that's true of this and of anything else that polls or writes to mainnet on a timer, not a
property specific to this design. The lever that actually exists is not "make it free" but **how much
it writes and when**, which is what the rest of this document is about.

## Two ways to keep it warm

**On demand, in bounded bursts** (`POST /warm/start`, a Durable Object, `src/warmer.ts`) — what this
template deploys: nothing runs, and nothing costs anything, until something asks. A call to
`/warm/start` (optionally `{"minutes": N}`) arms the same ticking for `N` minutes (120 by default, 1440
at most per call — call it again to extend rather than ask for longer at once) and then it stops on its
own; `/warm/stop` ends it early, `/warm/status` reads whether it's running and what it last did. This
bounds the *total runtime* instead of a rate: one burst, started by whoever is about to convert, costs a
few hundred transactions once — cents to a few dollars at ordinary gas prices — and nothing between
bursts, nothing while MS2 sees no converts, no standing cost ever. See "Before you convert" below for
the two-step shape this gives a convert.

**Always-on, rate-bounded** (`[triggers] crons` in `wrangler.toml`, shipped empty here): a Cloudflare
Worker ticks once a minute, forever, and records a pool once its newest record is `RECORD_AFTER_SECONDS`
old — about every three to four minutes. `MAX_BASE_FEE_WEI` bounds the *rate* it will pay, turning an
open-ended bet on network congestion into a known monthly ceiling (records/month, about 12,300 at the
default cadence, times the cap — roughly 1.2 ETH a month at a 2 gwei cap, 3.1 ETH at 5 gwei) — but it
still runs every month, cap or no cap, whether or not MS2 sees a single convert that month, which is a
standing cost this deployment does not carry. The code stays in `scheduled()` for a deployment that
decides it needs converts available at any moment rather than after a known lead time; MS2 does not.

Both can run at once, or either alone: `record()` is a no-op inside its own one-minute spacing, so a
cron tick and a burst tick never conflict.

## Before you convert

MS2's floor reads a kind-2 reference, which fails `CheckpointCoverageTooThin` until the checkpoint has
been written often enough, recently enough, to cover the window. With no standing keeper, that coverage
exists only right after a burst — so converting is two transactions, not one, with the second waiting on
the first:

1. `POST /warm/start` (once; extend with another call if the convert is delayed) and watch `/warm/status`
   until `lastRun` is recent and the gap since has stayed inside `RECORD_AFTER_SECONDS`.
2. Wait out the window (`MS2_REFERENCE_WINDOW` in `PinLaunchReferences.s.sol`) before calling
   `convertAndAddLiquidity` — a record written inside the convert's own transaction cannot help its own
   read (see "Vault converts do not record" below), so the wait is real, not a formality.

Skipping step 1, or converting before the window has filled, reverts the convert rather than pricing it
wrong — the floor fails closed.

```
scheduled (every minute)   record each pool whose newest record is RECORD_AFTER_SECONDS old, unless
                           mainnet's base fee is over MAX_BASE_FEE_WEI
POST /warm/start           {"minutes": N}: tick every ~60s for N minutes (120 default, 1440 max), then
                           stop on its own; extends rather than restarts if already running
POST /warm/stop            stop early
GET  /warm/status          {active, activeUntil, lastRun}
GET  /health               200 while every pool's newest record is at most 300s old and the keeper's
                           balance is at or above MIN_BALANCE_WEI; 503 otherwise, with the reason.
                           Reports the live base fee next to MAX_BASE_FEE_WEI, so a stale pool during
                           a fee spike reads differently from a keeper that is simply broken
```

## The cadence

Record once the newest record is 150 seconds old, checked every minute (both modes share this logic).
The 300-second weight cap is the bound that matters for the price: while every record stands at most
300 seconds, one sandwiched record is at most a twelfth of the hour's average — the margin
`PinLaunchReferences.s.sol` is written against. Checking every minute and recording at 150 puts a
record on chain every three to four minutes. The tests sweep every alignment of the cron against the
block clock, with runs up to 15 seconds late and some records waiting a second block: the widest gap is
228 seconds, and 264 when a run in between is missed. Running the keeper against a deployed checkpoint
on a mainnet fork kept the widest gap at 241 seconds through 150 records, and the hour read at full
weight. The config refuses a cadence above 204 seconds, past which a run on time can land a record more
than 300 seconds after the last.

Missing the 300-second bound for a while does not stop the vaults outright: reads fail only below half
the hour, so either mode can be down for about half an hour before converts revert. `/health` alarms at
300 seconds, well before that.

## Who pays

The operator, from a keeper account that holds gas money and nothing else, in either mode. `record` is
permissionless, so the account needs no role and its key unlocks nothing but its own balance. Measured
on the mainnet fork, a record costs 74,341 gas the first time, about 60,500 while the checkpoint's ring
of 144 records is filling (the first six hours), and 43,308 once it is full. `MIN_BALANCE_WEI` (0.1 ETH
by default) turns `/health` red before the account runs dry.

## Vault converts do not record

A record written inside a convert weighs nothing to that convert's own read (a record carries no weight
in its own block), so it cannot help the convert it rides in. Converts are also far rarer than every
five minutes, so they cannot carry coverage either. Adding the call would cost every convert of both
vault families gas and bytecode for no liveness. Anyone else who wants to record may: a call inside the
checkpoint's one-minute spacing is a no-op, never a revert, so a second keeper, this service's own two
modes, or any other contract, never conflict.

## Starting it before MS2 is pinned

MS2's pin refuses until the checkpoint has an hour of records of the pool, and the Timelock executes the
pin batch 24 hours after the Safe proposes it.

1. Deploy the core (it deploys `V4PriceCheckpoint`) and set `CHECKPOINT` to its address.
2. Fund the keeper account and deploy this worker.
3. Get an hour of coverage: call `POST /warm/start` once (120 minutes comfortably covers it).
4. Watch `/health` go green, and stay green, for at least an hour.
5. Only then let the Timelock execute `PinLaunchReferences`' batch. Proposing earlier is fine; the
   24-hour delay covers the hour.
6. After that, coverage is on demand: see "Before you convert" above. Point an uptime check at
   `/health` so a burst that stopped early, or a keeper account running low, shows up before a convert
   does.

## Deploying

```
pnpm install
wrangler secret put RPC_URL
wrangler secret put KEEPER_PRIVATE_KEY
wrangler deploy --var CHECKPOINT:<the deploy's V4PriceCheckpoint>
```

The cadence, the pools, and the base-fee cap are `[vars]` in `wrangler.toml`; the Durable Object
binding for on-demand bursts is declared there too and needs no extra setup. `[triggers] crons` ships
empty, the on-demand-only mode MS2 runs; give it `["* * * * *"]` to also run the always-on cron.
Everything that names an account, a key or a host stays out of this repository.

A pending record from a run whose transaction has not landed is replaced by the next run at the same
nonce with a doubled tip, rather than queued behind it. This is a different cap from
`MAX_BASE_FEE_WEI`: each transaction's own `maxFeePerGas` (twice the base fee plus the tip) is headroom
against a few blocks of rising fees before it lands, and costs nothing because what is actually paid is
the base fee plus the tip; `MAX_BASE_FEE_WEI` is the budget decision above whether to send the
transaction at all.

## Tests

`pnpm test` runs the decision, the per-pool isolation, the fee cap, the health report, the cadence
sweep, and the Durable Object's start/stop/extend/alarm behavior against a fake storage. `src/fork.test.ts`
runs the real chain code — recording, and the fee cap against a real base fee — against a checkpoint
deployed on a mainnet fork; its header says how, and it is skipped unless `KEEPER_FORK_RPC` and
`KEEPER_FORK_CHECKPOINT` are set.
