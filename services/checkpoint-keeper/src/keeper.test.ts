import { describe, expect, it } from 'vitest'
import {
  DEFAULT_RECORD_AFTER,
  MAX_RECORD_WEIGHT,
  MIN_RECORD_SPACING,
  RUN_LAG,
  decide,
  health,
  parseConfig,
  tick,
  type Chain,
  type Hex,
  type KeeperConfig,
} from './keeper'

const MS2_POOL = '0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33' as Hex
const OTHER_POOL = `0x${'11'.repeat(32)}` as Hex

/**
 * A chain with 12-second blocks and the checkpoint's own rules: a record lands in the next block, and a
 * record inside `MIN_RECORD_SPACING` of the last is a no-op. `wall` is the worker's moment; the chain's
 * clock is the latest block at or before it.
 */
class SimChain implements Chain {
  wall = 0
  records = new Map<Hex, number[]>()
  sent = 0
  failing = new Set<Hex>()
  balanceWei = 10n ** 18n
  baseFeeWei = 0n

  /** Blocks a record waits before it lands: one, or two on a crowded block. */
  inclusion = () => 1

  constructor(private readonly blockOffset = 0) {}

  private block(at: number) {
    return Math.floor((at - this.blockOffset) / 12) * 12 + this.blockOffset
  }
  async now() {
    return this.block(this.wall)
  }
  async baseFee() {
    return this.baseFeeWei
  }
  async latest(pool: Hex) {
    const list = this.records.get(pool) ?? []
    return { timestamp: list.at(-1) ?? 0, count: list.length }
  }
  async record(pool: Hex) {
    if (this.failing.has(pool)) throw new Error('execution reverted: PoolNotInitialized()')
    this.sent++
    const at = this.block(this.wall) + 12 * this.inclusion()
    const list = this.records.get(pool) ?? []
    const last = list.at(-1)
    if (last === undefined || at >= last + MIN_RECORD_SPACING) list.push(at)
    this.records.set(pool, list)
    return `0x${this.sent.toString(16).padStart(64, '0')}` as Hex
  }
  async balance() {
    return this.balanceWei
  }
}

const cfg = (over: Partial<KeeperConfig> = {}): KeeperConfig => ({
  pools: [MS2_POOL],
  recordAfter: DEFAULT_RECORD_AFTER,
  minBalanceWei: 0n,
  ...over,
})

function maxGap(times: number[]) {
  let gap = 0
  for (let i = 1; i < times.length; i++) gap = Math.max(gap, times[i] - times[i - 1])
  return gap
}

describe('decide', () => {
  it('records a pool the checkpoint has never seen', () => {
    expect(decide({ timestamp: 0, count: 0 }, 1_000, 150)).toEqual({ record: true, age: null })
  })

  it('waits until the newest record is recordAfter old, then records', () => {
    expect(decide({ timestamp: 1_000, count: 3 }, 1_149, 150)).toEqual({ record: false, age: 149 })
    expect(decide({ timestamp: 1_000, count: 3 }, 1_150, 150)).toEqual({ record: true, age: 150 })
  })
})

describe('parseConfig', () => {
  it('reads the pools and defaults the cadence', () => {
    const c = parseConfig({ POOL_IDS: ` ${MS2_POOL.toUpperCase().replace('0X', '0x')} , ${OTHER_POOL}` })
    expect(c.pools).toEqual([MS2_POOL, OTHER_POOL])
    expect(c.recordAfter).toBe(150)
    expect(c.minBalanceWei).toBe(0n)
    expect(c.maxBaseFeeWei).toBeUndefined()
  })

  it('reads a base fee cap when set, and refuses a non-positive one', () => {
    expect(parseConfig({ POOL_IDS: MS2_POOL, MAX_BASE_FEE_WEI: '5000000000' }).maxBaseFeeWei).toBe(5_000_000_000n)
    expect(() => parseConfig({ POOL_IDS: MS2_POOL, MAX_BASE_FEE_WEI: '0' })).toThrow(/positive/)
    expect(() => parseConfig({ POOL_IDS: MS2_POOL, MAX_BASE_FEE_WEI: '-1' })).toThrow(/positive/)
  })

  it('refuses no pool, a malformed pool, and a cadence that can let a record pass 300s', () => {
    expect(() => parseConfig({})).toThrow(/no pool/)
    expect(() => parseConfig({ POOL_IDS: '0x1234' })).toThrow(/32-byte/)
    expect(() => parseConfig({ POOL_IDS: MS2_POOL, RECORD_AFTER_SECONDS: '59' })).toThrow(/60 to 204/)
    expect(() => parseConfig({ POOL_IDS: MS2_POOL, RECORD_AFTER_SECONDS: '205' })).toThrow(/60 to 204/)
    expect(parseConfig({ POOL_IDS: MS2_POOL, RECORD_AFTER_SECONDS: '204' }).recordAfter).toBe(204)
  })
})

describe('tick', () => {
  it('records a fresh pool, then waits out the cadence', async () => {
    const chain = new SimChain()
    chain.wall = 10_000
    expect((await tick(cfg(), chain))[0]).toMatchObject({ outcome: 'recorded', age: null })
    chain.wall += 60
    expect((await tick(cfg(), chain))[0]).toMatchObject({ outcome: 'waiting' })
    expect(chain.sent).toBe(1)
  })

  it('keeps recording the other pools when one fails', async () => {
    const chain = new SimChain()
    chain.wall = 10_000
    chain.failing.add(MS2_POOL)
    const outcomes = await tick(cfg({ pools: [MS2_POOL, OTHER_POOL] }), chain)
    expect(outcomes[0]).toMatchObject({ pool: MS2_POOL, outcome: 'failed', error: expect.stringMatching(/PoolNot/) })
    expect(outcomes[1]).toMatchObject({ pool: OTHER_POOL, outcome: 'recorded' })
  })

  it('skips a record due, rather than pay above the cap, and tries again once the fee drops', async () => {
    const chain = new SimChain()
    chain.wall = 10_000
    chain.baseFeeWei = 10n
    const outcomes = await tick(cfg({ maxBaseFeeWei: 5n }), chain)
    expect(outcomes[0]).toMatchObject({ outcome: 'feeCapped', baseFeeWei: '10', capWei: '5' })
    expect(chain.sent).toBe(0)

    chain.baseFeeWei = 5n
    expect((await tick(cfg({ maxBaseFeeWei: 5n }), chain))[0]).toMatchObject({ outcome: 'recorded' })
  })

  it('never checks the fee, or skips, for a pool that is not yet due', async () => {
    const chain = new SimChain()
    chain.wall = 10_000
    await tick(cfg(), chain)
    chain.wall += 60
    chain.baseFeeWei = 10n ** 18n
    expect((await tick(cfg({ maxBaseFeeWei: 1n }), chain))[0]).toMatchObject({ outcome: 'waiting' })
  })
})

describe('cadence', () => {
  // Two hours of minute runs at every second of cron phase against every second of the block clock, so a
  // record's age lands just short of the cadence at some run, with late runs and slow inclusion.
  const MINUTES = 120
  const PHASES = Array.from({ length: 60 }, (_, i) => i)
  const OFFSETS = Array.from({ length: 12 }, (_, i) => i)

  async function run(phase: number, blockOffset: number, missed: (m: number) => boolean, recordAfter = 150) {
    const chain = new SimChain(blockOffset)
    for (let minute = 0; minute < MINUTES; minute++) {
      if (missed(minute)) continue
      // A run starts up to 15s late, and every third record waits a second block.
      chain.wall = 1_000_000 + minute * 60 + phase + ((minute * 37 + phase * 11) % 16)
      chain.inclusion = () => (minute % 3 === 0 ? 2 : 1)
      await tick(cfg({ recordAfter }), chain)
    }
    return chain
  }

  async function worstGap(missed: (m: number) => boolean, recordAfter = 150) {
    let worst = 0
    let paidNoOps = 0
    for (const phase of PHASES) {
      for (const offset of OFFSETS) {
        const chain = await run(phase, offset, missed, recordAfter)
        const times = chain.records.get(MS2_POOL)!
        worst = Math.max(worst, maxGap(times))
        paidNoOps += chain.sent - times.length
      }
    }
    return { worst, paidNoOps }
  }

  it('keeps every record well within 300s of the last, and sends no call that writes nothing', async () => {
    const { worst, paidNoOps } = await worstGap(() => false)
    expect(worst).toBeLessThanOrEqual(DEFAULT_RECORD_AFTER + RUN_LAG)
    expect(paidNoOps).toBe(0)
  })

  it('keeps every record within 300s of the last when any one run in a row is missed', async () => {
    expect((await worstGap((m) => m % 7 === 6)).worst).toBeLessThanOrEqual(MAX_RECORD_WEIGHT)
  })

  it('stays inside 300s at the slowest cadence the config accepts', async () => {
    expect((await worstGap(() => false, 204)).worst).toBeLessThanOrEqual(MAX_RECORD_WEIGHT)
  })
})

describe('health', () => {
  it('is ok while every pool is covered and the keeper can pay', async () => {
    const chain = new SimChain()
    chain.wall = 10_000
    await tick(cfg(), chain)
    chain.wall += 300
    chain.baseFeeWei = 7n
    const report = await health(cfg({ minBalanceWei: 10n ** 16n, maxBaseFeeWei: 20n }), chain)
    expect(report.ok).toBe(true)
    expect(report.pools[0]).toMatchObject({ count: 1, covered: true })
    expect(report).toMatchObject({ baseFeeWei: '7', maxBaseFeeWei: '20' })
  })

  it('reports no cap as null', async () => {
    const chain = new SimChain()
    expect((await health(cfg(), chain)).maxBaseFeeWei).toBeNull()
  })

  it('fails when a pool is past 300s, has no record, or the keeper is low', async () => {
    const chain = new SimChain()
    chain.wall = 10_000
    await tick(cfg(), chain)
    chain.wall += 400
    expect((await health(cfg(), chain)).ok).toBe(false)

    const fresh = new SimChain()
    expect((await health(cfg(), fresh)).pools[0]).toMatchObject({ count: 0, age: null, covered: false })

    const poor = new SimChain()
    poor.wall = 10_000
    await tick(cfg(), poor)
    poor.balanceWei = 1n
    const report = await health(cfg({ minBalanceWei: 10n ** 16n }), poor)
    expect(report).toMatchObject({ ok: false, balanceLow: true })
  })
})
