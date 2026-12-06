# Checkpoint keeper

Keeps MS2's price reference alive. MS2 is priced through the hookless CULT/MS2 1% / 200 Uniswap V4 pool
(id `0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33`). A hookless V4 pool keeps no
price history, so `V4PriceCheckpoint` keeps one: anyone may call `record(poolId)` to write the pool's
current tick down, and the vault floors read the time-weighted average of those records over an hour.

The average fails closed. A read reverts `CheckpointCoverageTooThin` once the records in its hour weigh
less than half of it, and each record weighs at most 300 seconds however long it stood. So if nothing
records the pool:

- `setV4Reference` refuses to pin MS2 (the pin checks that the checkpoint already serves the pool over
  the window), and
- once pinned, every MS2 vault's floor, and with it every convert, reverts until records resume.

This service is that something: a Cloudflare Worker whose cron trigger runs once a minute and records
each pool whose newest record is `RECORD_AFTER_SECONDS` old.

```
scheduled (every minute)   record each pool whose newest record is RECORD_AFTER_SECONDS old
GET /health                200 while every pool's newest record is at most 300s old and the keeper's
                           balance is at or above MIN_BALANCE_WEI; 503 otherwise, with the reason
```

## The three decisions

**Cadence: record once the newest record is 150 seconds old, checked every minute.** The 300-second
weight cap is the bound that matters for the price: while every record stands at most 300 seconds, one
sandwiched record is at most a twelfth of the hour's average. Checking every minute and recording at
150 puts a record on chain every three to four minutes. The tests sweep every alignment of the cron
against the block clock, with runs up to 15 seconds late and some records waiting a second block: the
widest gap is 228 seconds, and 264 when a run in between is missed. Running the keeper against a
deployed checkpoint on a mainnet fork kept the widest gap at 241 seconds through 150 records, and the
hour read at full weight. The config refuses a cadence above 204 seconds, past which a run on time can
land a record more than 300 seconds after the last.

Missing the 300-second bound for a while does not stop the vaults: reads fail only below half the hour,
so the keeper can be down for about half an hour before converts revert. `/health` alarms at 300
seconds, well before that.

**Who pays: the operator, from a keeper account that holds gas money and nothing else.** `record` is
permissionless, so the account needs no role and its key unlocks nothing but its own balance. Measured
on the mainnet fork, a record costs 74,341 gas the first time, about 60,500 while the checkpoint's ring of
144 records is filling (the first six hours), and 43,308 once it is full. At a record every three
minutes that is about 21 million gas a day: 0.021 ETH a day, or about 0.62 ETH a month, per gwei of base
fee. `MIN_BALANCE_WEI` (0.1 ETH by default) turns `/health` red before the account runs dry.

**Vault converts do not record.** A record written inside a convert weighs nothing to that convert's
own read (a record carries no weight in its own block), so it cannot help the convert it rides in.
Converts are also far rarer than every five minutes, so they cannot carry coverage either. Adding the
call would cost every convert of both vault families gas and bytecode for no liveness. Anyone else who
wants to record may: a call inside the checkpoint's one-minute spacing is a no-op, never a revert, so a
second keeper, or any contract, never conflicts with this one.

## Starting it before MS2 is pinned

MS2's pin refuses until the checkpoint has an hour of records of the pool, and the Timelock executes the
pin batch 24 hours after the Safe proposes it. So:

1. Deploy the core (it deploys `V4PriceCheckpoint`) and set `CHECKPOINT` to its address.
2. Fund the keeper account and deploy this worker. Its first run records the pool.
3. Watch `/health` go green, and stay green, for at least an hour.
4. Only then let the Timelock execute `PinLaunchReferences`' batch. Proposing earlier is fine; the
   24-hour delay covers the hour.
5. Keep it running for as long as any token is priced through a kind-2 reference. Point an uptime check
   at `/health`.

## Deploying

```
pnpm install
wrangler secret put RPC_URL
wrangler secret put KEEPER_PRIVATE_KEY
wrangler deploy --var CHECKPOINT:<the deploy's V4PriceCheckpoint>
```

The cadence and the pools are `[vars]` in `wrangler.toml`. Everything that names an account, a key or a
host stays out of this repository.

A pending record from a run whose transaction has not landed is replaced by the next run at the same
nonce with a doubled tip, rather than queued behind it. The fee cap is twice the base fee plus the tip;
what is paid is the base fee plus the tip, so the headroom costs nothing.

## Tests

`pnpm test` runs the decision, the per-pool isolation, the health report and the cadence sweep.
`src/fork.test.ts` runs the real chain code against a checkpoint deployed on a mainnet fork; its header
says how, and it is skipped unless `KEEPER_FORK_RPC` and `KEEPER_FORK_CHECKPOINT` are set.
