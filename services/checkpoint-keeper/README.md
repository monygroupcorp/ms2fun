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
scheduled (every minute)   record each pool whose newest record is RECORD_AFTER_SECONDS old, unless
                           mainnet's base fee is over MAX_BASE_FEE_WEI
GET /health                200 while every pool's newest record is at most 300s old and the keeper's
                           balance is at or above MIN_BALANCE_WEI; 503 otherwise, with the reason.
                           Reports the live base fee next to MAX_BASE_FEE_WEI, so a stale pool during
                           a fee spike reads differently from a keeper that is simply broken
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

**Who pays, with the spend capped: the operator, from a keeper account that holds gas money and
nothing else.** `record` is permissionless, so the account needs no role and its key unlocks nothing
but its own balance. Measured on the mainnet fork, a record costs 74,341 gas the first time, about
60,500 while the checkpoint's ring of 144 records is filling (the first six hours), and 43,308 once it
is full — about 21 million gas a day at a record every three minutes.

That gas cost tracks mainnet's base fee, which carries no ceiling of its own: left uncapped, a
congested month can cost many times a quiet one, for a service that exists only to keep one price
fresh — an open-ended bet on network conditions, not a budget. `MAX_BASE_FEE_WEI` bounds it instead: a
run due to record skips the call, rather than pay above the cap, while mainnet's base fee is over it.
The checkpoint already tolerates a gap by design — a read fails closed rather than report a bad price,
and a convert reverting while the keeper waits out a spike is that design working, not a loss — so a
cap trades a little availability during the rare spike for a known monthly ceiling: records/month
(about 12,300 at the default cadence) times the cap. At a 2 gwei cap that ceiling is about 1.2 ETH a
month; at 5 gwei about 3.1 ETH. `/health` reports the live base fee next to the cap, so a pool stale
because of a fee spike reads as exactly that rather than as a broken keeper. `MIN_BALANCE_WEI` (0.1 ETH
by default) turns `/health` red before the account runs dry regardless of the cap.

Left unset, `MAX_BASE_FEE_WEI` imposes no cap and spend tracks the base fee exactly as before this
existed — the right cap is a budget call for whoever funds the account, not a number this template can
pick for every mainnet condition, so it ships off.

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
nonce with a doubled tip, rather than queued behind it. This is a different cap from
`MAX_BASE_FEE_WEI`: each transaction's own `maxFeePerGas` (twice the base fee plus the tip) is headroom
against a few blocks of rising fees before it lands, and costs nothing because what is actually paid is
the base fee plus the tip; `MAX_BASE_FEE_WEI` is the budget decision above whether to send the
transaction at all.

## Tests

`pnpm test` runs the decision, the per-pool isolation, the fee cap, the health report and the cadence
sweep. `src/fork.test.ts` runs the real chain code — recording, and the fee cap against a real base fee
— against a checkpoint deployed on a mainnet fork; its header says how, and it is skipped unless
`KEEPER_FORK_RPC` and `KEEPER_FORK_CHECKPOINT` are set.
