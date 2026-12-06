import { describe, expect, it } from 'vitest'
import type { PoolOutcome } from './keeper'
import {
  DEFAULT_BURST_MINUTES,
  MAX_BURST_MINUTES,
  POLL_MS,
  Warmer,
  type RunTick,
  type WarmerStorage,
} from './warmer'

/** An in-memory storage with the same shape a Durable Object's `state.storage` has. */
function fakeStorage(): WarmerStorage {
  const kv = new Map<string, unknown>()
  let alarm: number | null = null
  return {
    async get<T>(key: string) {
      return kv.get(key) as T | undefined
    },
    async put(key: string, value: unknown) {
      kv.set(key, value)
    },
    async delete(key: string) {
      return kv.delete(key)
    },
    async getAlarm() {
      return alarm
    },
    async setAlarm(at: number) {
      alarm = at
    },
    async deleteAlarm() {
      alarm = null
    },
    // test-only escape hatch
    _alarm: () => alarm,
  } as WarmerStorage & { _alarm: () => number | null }
}

/** A clock and a counted, successful `tick()` stand-in, so a test can run an alarm without a chain. */
function harness(startAt = 1_700_000_000_000) {
  let now = startAt
  let calls = 0
  const runTick: RunTick = async () => {
    calls++
    return [{ pool: '0xpool' as never, outcome: 'recorded', age: null, tx: '0xtx' as never }] as PoolOutcome[]
  }
  const storage = fakeStorage()
  const warmer = new Warmer({ storage }, {}, { buildRunTick: () => runTick, now: () => now })
  return {
    warmer,
    storage: storage as WarmerStorage & { _alarm: () => number | null },
    advance: (ms: number) => (now += ms),
    calls: () => calls,
  }
}

function post(path: string, body?: unknown) {
  return new Request(`http://do${path}`, { method: 'POST', body: body === undefined ? undefined : JSON.stringify(body) })
}
function get(path: string) {
  return new Request(`http://do${path}`)
}

/** `Response.json()` types as `unknown`; the tests below only read bodies this test built. */
function json(res: Response): Promise<any> {
  return res.json() as Promise<any>
}

describe('Warmer.fetch /start', () => {
  it('arms an alarm for now and reports the burst’s end', async () => {
    const h = harness()
    const res = await h.warmer.fetch(post('/start', { minutes: 30 }))
    expect(await json(res)).toEqual({ active: true, activeUntil: 1_700_000_000_000 + 30 * 60_000 })
    expect(h.storage._alarm()).toBe(1_700_000_000_000)
  })

  it('defaults the burst length, and clamps an excessive one', async () => {
    const h = harness()
    const def = await json(await h.warmer.fetch(post('/start', {})))
    expect(def).toEqual({ active: true, activeUntil: h.storage._alarm()! + DEFAULT_BURST_MINUTES * 60_000 })

    const h2 = harness()
    const big = await json(await h2.warmer.fetch(post('/start', { minutes: 10 ** 9 })))
    expect(big).toMatchObject({ activeUntil: h2.storage._alarm()! + MAX_BURST_MINUTES * 60_000 })
  })

  it('extends rather than shortens an already-active burst', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 60 }))
    const longer = h.storage._alarm()! + 60 * 60_000
    const res = await h.warmer.fetch(post('/start', { minutes: 5 }))
    expect((await json(res)).activeUntil).toBe(longer)
  })

  it('does not reset an alarm already ticking', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 60 }))
    h.advance(90_000)
    await h.warmer.alarm()
    const alarmAfterFirstTick = h.storage._alarm()
    await h.warmer.fetch(post('/start', { minutes: 200 }))
    expect(h.storage._alarm()).toBe(alarmAfterFirstTick)
  })
})

describe('Warmer.fetch /stop and /status', () => {
  it('stops immediately: no alarm, not active', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 60 }))
    await h.warmer.fetch(post('/stop'))
    expect(h.storage._alarm()).toBeNull()
    expect((await json(await h.warmer.fetch(get('/status')))).active).toBe(false)
  })

  it('reports active while the burst stands, and the last run once one happened', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 10 }))
    expect((await json(await h.warmer.fetch(get('/status')))).active).toBe(true)

    await h.warmer.alarm()
    const status = await json(await h.warmer.fetch(get('/status')))
    expect(status.lastRun.outcomes).toMatchObject([{ outcome: 'recorded' }])
  })

  it('404s on anything else', async () => {
    const h = harness()
    expect((await h.warmer.fetch(get('/nope'))).status).toBe(404)
  })
})

describe('Warmer.alarm', () => {
  it('ticks and reschedules at POLL_MS while the burst stands', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 10 }))
    const start = h.storage._alarm()!
    await h.warmer.alarm()
    expect(h.calls()).toBe(1)
    expect(h.storage._alarm()).toBe(start + POLL_MS)
  })

  it('never reschedules past the burst’s own end', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 1 })) // ends before one POLL_MS has passed
    const until = h.storage._alarm()! + 60_000
    await h.warmer.alarm()
    expect(h.storage._alarm()).toBe(until)
  })

  it('stops rescheduling, and clears state, once the burst has passed', async () => {
    const h = harness()
    await h.warmer.fetch(post('/start', { minutes: 1 }))
    h.advance(61_000)
    await h.warmer.alarm()
    expect(h.calls()).toBe(0) // the burst was already over when this alarm fired; no paid tick
    expect(await h.storage.get('activeUntil')).toBeUndefined()
  })

  it('does nothing when no burst was ever started', async () => {
    const h = harness()
    await h.warmer.alarm()
    expect(h.calls()).toBe(0)
  })

  it('still stops on schedule after a tick throws', async () => {
    const storage = fakeStorage()
    let now = 0
    const failingTick: RunTick = async () => {
      throw new Error('execution reverted: PoolNotInitialized()')
    }
    const warmer = new Warmer({ storage }, {}, { buildRunTick: () => failingTick, now: () => now })
    await warmer.fetch(post('/start', { minutes: 1 }))
    await warmer.alarm()
    const status = await json(await warmer.fetch(get('/status')))
    expect(status.lastRun.outcomes).toMatchObject({ error: expect.stringMatching(/PoolNot/) })
    expect((storage as WarmerStorage & { _alarm: () => number | null })._alarm()).not.toBeNull()
  })
})
