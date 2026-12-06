/**
 * Keeps `V4PriceCheckpoint` records of hookless V4 pools coming, so the time-weighted price a vault
 * floor reads over them stays covered.
 *
 * The checkpoint weighs each record by the seconds it stood, capped at `MAX_RECORD_WEIGHT` (300), and
 * a read fails closed (`CheckpointCoverageTooThin`) once the records in its window weigh less than half
 * of it. A record left standing longer than 300 seconds loses the excess, so a pool kept at full weight
 * needs a record at least every 300 seconds.
 *
 * This runs once a minute. Each run reads the pool's newest record and the chain's clock, and records
 * when the newest record is at least `recordAfter` seconds old. The default, 150, puts a record on
 * chain at most `150 + RUN_LAG` (246) seconds after the last when every run is on time, and leaves
 * room for one run in between to be missed: the simulated sweep in the tests, with runs up to 15
 * seconds late and some records waiting a second block, puts the widest gap at 228 seconds, and at 264
 * with one run missed. Chain time is read, never the worker's clock: a record's age is what the checkpoint sees.
 *
 * `record` is permissionless and a call inside the checkpoint's one-minute spacing is a no-op, so two
 * keepers, or a keeper and anyone else, never conflict; the worst case is a wasted call.
 *
 * A record's gas cost tracks mainnet's base fee with no ceiling of its own, so an unbounded keeper's
 * monthly spend is a bet on how congested mainnet stays. `maxBaseFeeWei`, when set, bounds it instead:
 * a run due to record skips the call, rather than pay above the cap, whenever the chain's base fee is
 * over it. The checkpoint's own coverage floor already tolerates a gap — a read fails closed rather
 * than reporting a bad price — so a capped keeper trades a little availability during a fee spike for a
 * known monthly ceiling, never the other way around.
 */

export const MIN_RECORD_SPACING = 60
export const MAX_RECORD_WEIGHT = 300
/**
 * What a run on time can add to `recordAfter`: a minute of cron granularity, a block of lag in the
 * clock it reads, and two blocks waiting for inclusion.
 */
export const RUN_LAG = 60 + 12 + 2 * 12
export const DEFAULT_RECORD_AFTER = 150

export type Hex = `0x${string}`

export interface KeeperConfig {
  pools: Hex[]
  recordAfter: number
  /** Below this the keeper account is reported low; it still records while it can pay. */
  minBalanceWei: bigint
  /** A run due to record skips instead when the chain's base fee is over this. `undefined`: no cap. */
  maxBaseFeeWei?: bigint
}

/** What the keeper needs from the chain. `viemChain` in `chain.ts` is the real one. */
export interface Chain {
  /** The latest block's timestamp. */
  now(): Promise<number>
  /** The latest block's base fee per gas, in wei. */
  baseFee(): Promise<bigint>
  /** The pool's newest record's timestamp, and how many records the checkpoint holds for it. */
  latest(pool: Hex): Promise<{ timestamp: number; count: number }>
  /** Sends `record(pool)` and returns the transaction hash once it is accepted by the node. */
  record(pool: Hex): Promise<Hex>
  balance(): Promise<bigint>
}

export type Decision = { record: true; age: number | null } | { record: false; age: number }

/** Record when the pool has never been recorded, or its newest record is `recordAfter` seconds old. */
export function decide(newest: { timestamp: number; count: number }, now: number, recordAfter: number): Decision {
  if (newest.count === 0) return { record: true, age: null }
  const age = now - newest.timestamp
  return age >= recordAfter ? { record: true, age } : { record: false, age }
}

/** The four vars `parseConfig` reads. A named shape, not an index signature, so a caller's wider env
 *  (one that also carries a binding, say) can be passed straight through without being spread first. */
export interface KeeperConfigEnv {
  POOL_IDS?: string
  RECORD_AFTER_SECONDS?: string
  MIN_BALANCE_WEI?: string
  MAX_BASE_FEE_WEI?: string
}

export function parseConfig(env: KeeperConfigEnv): KeeperConfig {
  const pools = (env.POOL_IDS ?? '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean)
  if (pools.length === 0) throw new Error('POOL_IDS names no pool')
  for (const pool of pools) {
    if (!/^0x[0-9a-fA-F]{64}$/.test(pool)) throw new Error(`POOL_IDS: ${pool} is not a 32-byte pool id`)
  }

  const recordAfter = env.RECORD_AFTER_SECONDS ? Number(env.RECORD_AFTER_SECONDS) : DEFAULT_RECORD_AFTER
  // Below the spacing a record is a paid no-op; above this, a run on time can still land past 300s.
  const ceiling = MAX_RECORD_WEIGHT - RUN_LAG
  if (!Number.isInteger(recordAfter) || recordAfter < MIN_RECORD_SPACING || recordAfter > ceiling) {
    throw new Error(`RECORD_AFTER_SECONDS must be a whole number from ${MIN_RECORD_SPACING} to ${ceiling}`)
  }

  const minBalanceWei = env.MIN_BALANCE_WEI ? BigInt(env.MIN_BALANCE_WEI) : 0n

  let maxBaseFeeWei: bigint | undefined
  if (env.MAX_BASE_FEE_WEI) {
    maxBaseFeeWei = BigInt(env.MAX_BASE_FEE_WEI)
    if (maxBaseFeeWei <= 0n) throw new Error('MAX_BASE_FEE_WEI must be a positive integer, or unset for no cap')
  }

  return { pools: pools.map((p) => p.toLowerCase() as Hex), recordAfter, minBalanceWei, maxBaseFeeWei }
}

export type PoolOutcome =
  | { pool: Hex; outcome: 'recorded'; age: number | null; tx: Hex }
  | { pool: Hex; outcome: 'waiting'; age: number }
  | { pool: Hex; outcome: 'feeCapped'; age: number | null; baseFeeWei: string; capWei: string }
  | { pool: Hex; outcome: 'failed'; error: string }

/** One run: every pool is decided and recorded on its own, so one pool's failure leaves the rest kept. */
export async function tick(cfg: KeeperConfig, chain: Chain): Promise<PoolOutcome[]> {
  const now = await chain.now()
  const outcomes: PoolOutcome[] = []
  for (const pool of cfg.pools) {
    try {
      const decision = decide(await chain.latest(pool), now, cfg.recordAfter)
      if (!decision.record) {
        outcomes.push({ pool, outcome: 'waiting', age: decision.age })
        continue
      }
      if (cfg.maxBaseFeeWei !== undefined) {
        const baseFee = await chain.baseFee()
        if (baseFee > cfg.maxBaseFeeWei) {
          outcomes.push({
            pool,
            outcome: 'feeCapped',
            age: decision.age,
            baseFeeWei: baseFee.toString(),
            capWei: cfg.maxBaseFeeWei.toString(),
          })
          continue
        }
      }
      outcomes.push({ pool, outcome: 'recorded', age: decision.age, tx: await chain.record(pool) })
    } catch (err) {
      outcomes.push({ pool, outcome: 'failed', error: err instanceof Error ? err.message : String(err) })
    }
  }
  return outcomes
}

export interface Health {
  ok: boolean
  now: number
  balanceWei: string
  balanceLow: boolean
  baseFeeWei: string
  maxBaseFeeWei: string | null
  pools: { pool: Hex; count: number; age: number | null; covered: boolean }[]
}

/**
 * Whether every pool's newest record is within `MAX_RECORD_WEIGHT` of now, and the keeper can pay.
 * A pool past it is losing weight from the average; an uptime check on this is the alarm. `ok` does not
 * read the base fee against its cap directly — a pool stays covered through a short fee spike, and a
 * sustained one already shows up as `!covered` — but both are reported so a red check can be told apart
 * from a keeper that is simply waiting out an expensive chain.
 */
export async function health(cfg: KeeperConfig, chain: Chain): Promise<Health> {
  const [now, balance, baseFee] = await Promise.all([chain.now(), chain.balance(), chain.baseFee()])
  const pools = await Promise.all(
    cfg.pools.map(async (pool) => {
      const newest = await chain.latest(pool)
      const age = newest.count === 0 ? null : now - newest.timestamp
      return { pool, count: newest.count, age, covered: age !== null && age <= MAX_RECORD_WEIGHT }
    }),
  )
  const balanceLow = balance < cfg.minBalanceWei
  return {
    ok: !balanceLow && pools.every((p) => p.covered),
    now,
    balanceWei: balance.toString(),
    balanceLow,
    baseFeeWei: baseFee.toString(),
    maxBaseFeeWei: cfg.maxBaseFeeWei?.toString() ?? null,
    pools,
  }
}
