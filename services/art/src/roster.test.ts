/**
 * The roster walk, on fake time: the properties are all about WHEN something is asked, and a real
 * clock would make each of these tests cost the timeout it is proving the walk does not pay.
 */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import type { IpfsGateway } from '../../../app/src/lib/metadata/gateways'
import {
  forgetRoster,
  GATEWAY_TIMEOUT_MS,
  HEDGE_MS,
  isCooling,
  isKnownMissing,
  loadStanding,
  NEGATIVE_TTL_MS,
  ordered,
  rememberMissing,
  saveStanding,
  STANDING_KEY,
  walkRoster,
  type Attempt,
} from './roster'

const CID = 'bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi'

const gw = (operator: string): IpfsGateway => ({
  operator,
  form: 'path',
  base: `https://${operator}.example/ipfs/`,
})
const ROSTER = [gw('silent'), gw('quick'), gw('third')]

/** The operator a gateway URL belongs to. */
const operatorOf = (url: string) => new URL(url).hostname.split('.')[0]!

/** An attempt that never settles until its signal fires — a gateway that accepts and never answers. */
function hang(signal: AbortSignal): Promise<Attempt<string>> {
  return new Promise((_, reject) => signal.addEventListener('abort', () => reject(new Error('x'))))
}

/** A bucket stand-in holding one string per key. */
function store() {
  const objects = new Map<string, string>()
  return {
    objects,
    async get(key: string) {
      const body = objects.get(key)
      return body === undefined ? null : { text: async () => body }
    },
    async put(key: string, value: string) {
      objects.set(key, value)
    },
  }
}

beforeEach(() => {
  forgetRoster()
  vi.useFakeTimers()
})
afterEach(() => {
  vi.useRealTimers()
})

describe('the hedge', () => {
  it('asks the next gateway once the first has been silent for the hedge interval', async () => {
    const asked: [string, number][] = []
    const started = Date.now()
    const result = walkRoster(
      CID,
      ROSTER,
      async (url, signal) => {
        asked.push([operatorOf(url), Date.now() - started])
        if (operatorOf(url) === 'silent') return hang(signal)
        return { kind: 'answer', value: operatorOf(url) }
      },
      () => {},
    )

    await vi.advanceTimersByTimeAsync(HEDGE_MS)
    expect(await result).toBe('quick')
    // The second attempt STARTED while the first was still out — before it gave up, not after.
    expect(asked).toEqual([
      ['silent', 0],
      ['quick', HEDGE_MS],
    ])
    expect(HEDGE_MS).toBeLessThan(GATEWAY_TIMEOUT_MS)
  })

  it('does not hedge a gateway that answers inside the interval', async () => {
    const asked: string[] = []
    const result = walkRoster(
      CID,
      ROSTER,
      async (url) => {
        asked.push(operatorOf(url))
        return { kind: 'answer', value: 'ok' }
      },
      () => {},
    )
    await vi.advanceTimersByTimeAsync(HEDGE_MS * 4)
    expect(await result).toBe('ok')
    expect(asked).toEqual(['silent'])
  })

  it('never has more than two gateways in flight', async () => {
    let inFlight = 0
    let most = 0
    const result = walkRoster(
      CID,
      ROSTER,
      async (_url, signal) => {
        inFlight++
        most = Math.max(most, inFlight)
        return hang(signal).finally(() => inFlight--)
      },
      () => {},
    )
    await vi.advanceTimersByTimeAsync(GATEWAY_TIMEOUT_MS * 4)
    expect(await result).toBeNull()
    expect(most).toBe(2)
  })

  it('aborts the gateway it outran, so it does not go on spending that budget', async () => {
    let silentAborted = false
    const result = walkRoster(
      CID,
      ROSTER,
      async (url, signal) => {
        if (operatorOf(url) !== 'silent') return { kind: 'answer', value: 'ok' }
        signal.addEventListener('abort', () => (silentAborted = true))
        return hang(signal)
      },
      () => {},
    )
    await vi.advanceTimersByTimeAsync(HEDGE_MS)
    await result
    expect(silentAborted).toBe(true)
  })

  it('moves on at once when a gateway refuses, without waiting for the hedge', async () => {
    const asked: [string, number][] = []
    const started = Date.now()
    const result = walkRoster(
      CID,
      ROSTER,
      async (url) => {
        asked.push([operatorOf(url), Date.now() - started])
        return operatorOf(url) === 'silent' ? { kind: 'fault' } : { kind: 'answer', value: 'ok' }
      },
      () => {},
    )
    await vi.advanceTimersByTimeAsync(0)
    expect(await result).toBe('ok')
    expect(asked).toEqual([
      ['silent', 0],
      ['quick', 0],
    ])
  })
})

describe('standing across requests', () => {
  it('cools a gateway that was outrun by the hedge, and asks it last next time', async () => {
    let changed = 0
    const first = walkRoster(
      CID,
      ROSTER,
      async (url, signal) =>
        operatorOf(url) === 'silent' ? hang(signal) : { kind: 'answer', value: 'ok' },
      () => changed++,
    )
    await vi.advanceTimersByTimeAsync(HEDGE_MS)
    await first

    expect(isCooling('silent')).toBe(true)
    expect(changed).toBe(1)
    expect(ordered(ROSTER).map((g) => g.operator)).toEqual(['quick', 'third', 'silent'])

    // The next request goes straight to a healthy operator and pays no hedge at all.
    const asked: string[] = []
    const second = walkRoster(
      CID,
      ROSTER,
      async (url) => {
        asked.push(operatorOf(url))
        return { kind: 'answer', value: 'ok' }
      },
      () => {},
    )
    expect(await second).toBe('ok')
    expect(asked).toEqual(['quick'])
  })

  it('starts a fresh isolate from what the last one learned, instead of re-learning it', async () => {
    const shared = store()
    const first = walkRoster(
      CID,
      ROSTER,
      async (url, signal) =>
        operatorOf(url) === 'silent' ? hang(signal) : { kind: 'answer', value: 'ok' },
      () => void saveStanding(shared),
    )
    await vi.advanceTimersByTimeAsync(HEDGE_MS)
    await first
    expect(shared.objects.has(STANDING_KEY)).toBe(true)

    forgetRoster() // a cold isolate: nothing in memory
    expect(isCooling('silent')).toBe(false)
    await loadStanding(shared)
    expect(isCooling('silent')).toBe(true)
    expect(ordered(ROSTER)[0]!.operator).toBe('quick')
  })

  it('still walks a roster that is cooling everywhere, rather than answering without asking', async () => {
    const all = walkRoster(CID, ROSTER, async () => ({ kind: 'fault' }), () => {})
    await vi.advanceTimersByTimeAsync(0)
    expect(await all).toBeNull()
    expect(ROSTER.every((g) => isCooling(g.operator))).toBe(true)

    const asked: string[] = []
    const again = walkRoster(
      CID,
      ROSTER,
      async (url) => {
        asked.push(operatorOf(url))
        return { kind: 'answer', value: 'ok' }
      },
      () => {},
    )
    expect(await again).toBe('ok')
    expect(asked).toHaveLength(1)
  })

  it('does not cool a gateway that answered but did not hold the object', async () => {
    const result = walkRoster(
      CID,
      ROSTER,
      async (url) =>
        operatorOf(url) === 'silent' ? { kind: 'miss' } : { kind: 'answer', value: 'ok' },
      () => {},
    )
    await vi.advanceTimersByTimeAsync(0)
    await result
    expect(isCooling('silent')).toBe(false)
  })

  it('cools for longer with each fault in a row, and recovers on an answer', async () => {
    const fault = async (url: string): Promise<Attempt<string>> =>
      operatorOf(url) === 'silent' ? { kind: 'fault' } : { kind: 'answer', value: 'ok' }

    await walkRoster(CID, [gw('silent'), gw('quick')], fault, () => {})
    await vi.advanceTimersByTimeAsync(31_000)
    expect(isCooling('silent')).toBe(false)

    await walkRoster(CID, [gw('silent'), gw('quick')], fault, () => {})
    await vi.advanceTimersByTimeAsync(31_000)
    expect(isCooling('silent')).toBe(true) // second fault: 60 s, not 30 s

    await vi.advanceTimersByTimeAsync(30_000)
    await walkRoster(CID, [gw('silent')], async () => ({ kind: 'answer', value: 'ok' }), () => {})
    await walkRoster(CID, [gw('silent'), gw('quick')], fault, () => {})
    await vi.advanceTimersByTimeAsync(31_000)
    expect(isCooling('silent')).toBe(false) // the answer reset the run: back to 30 s
  })
})

describe('the negative cache', () => {
  it('remembers a path no gateway could serve, briefly', () => {
    rememberMissing(`art:${CID}`)
    expect(isKnownMissing(`art:${CID}`)).toBe(true)
    vi.advanceTimersByTime(NEGATIVE_TTL_MS)
    expect(isKnownMissing(`art:${CID}`)).toBe(false)
  })

  it('holds a bounded number of paths, dropping the oldest', () => {
    for (let i = 0; i < 2_001; i++) rememberMissing(`art:${i}`)
    expect(isKnownMissing('art:0')).toBe(false)
    expect(isKnownMissing('art:2000')).toBe(true)
  })
})
