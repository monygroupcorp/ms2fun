import { describe, expect, it } from 'vitest'
import { reverseWindows, scanBackward } from './logScan'
import { FALLBACK_LOG_WINDOW } from './logWindow'

describe('reverseWindows', () => {
  it('splits a range into newest-first windows of width <= size', () => {
    expect(reverseWindows(100n, 0n, 30n)).toEqual([
      { fromBlock: 71n, toBlock: 100n },
      { fromBlock: 41n, toBlock: 70n },
      { fromBlock: 11n, toBlock: 40n },
      { fromBlock: 0n, toBlock: 10n },
    ])
  })

  it('covers the range exactly (no gaps, no overlap, no blocks below floor)', () => {
    const ws = reverseWindows(1000n, 137n, 64n)
    expect(ws[0]!.toBlock).toBe(1000n) // starts at latest
    expect(ws[ws.length - 1]!.fromBlock).toBe(137n) // ends at floor
    for (let i = 0; i < ws.length - 1; i += 1) {
      const cur = ws[i]!
      const next = ws[i + 1]!
      // each window sits directly below the previous one
      expect(cur.fromBlock).toBe(next.toBlock + 1n)
      expect(cur.toBlock - cur.fromBlock + 1n).toBeLessThanOrEqual(64n)
    }
  })

  it('returns a single window when the range fits in one size', () => {
    expect(reverseWindows(100n, 90n, 50n)).toEqual([{ fromBlock: 90n, toBlock: 100n }])
    expect(reverseWindows(10n, 0n, 100n)).toEqual([{ fromBlock: 0n, toBlock: 10n }])
    expect(reverseWindows(100n, 100n, 30n)).toEqual([{ fromBlock: 100n, toBlock: 100n }])
  })

  it('clamps a negative floor to 0', () => {
    expect(reverseWindows(5n, -10n, 100n)).toEqual([{ fromBlock: 0n, toBlock: 5n }])
  })

  it('returns [] when the floor is above latest (nothing to scan)', () => {
    expect(reverseWindows(100n, 101n, 30n)).toEqual([])
  })

  it('throws on a non-positive window size', () => {
    expect(() => reverseWindows(100n, 0n, 0n)).toThrow()
  })
})

describe('scanBackward', () => {
  it('stops at the first window that returns anything when untilFound is set', async () => {
    const seen: bigint[] = []
    const out = await scanBackward(
      async (from) => {
        seen.push(from)
        return from === 41n ? ['hit'] : []
      },
      { latest: 100n, floor: 0n, window: 30n, untilFound: true },
    )
    expect(seen).toEqual([71n, 41n])
    expect(out).toEqual(['hit'])
  })

  it('fetches newest window first and concatenates in window order', async () => {
    const seen: Array<[bigint, bigint]> = []
    const out = await scanBackward(
      async (from, to) => {
        seen.push([from, to])
        return [`${from}-${to}`]
      },
      { latest: 100n, floor: 0n, window: 30n },
    )
    expect(seen[0]).toEqual([71n, 100n]) // newest first
    expect(out).toEqual(['71-100', '41-70', '11-40', '0-10'])
  })

  it('early-stops after maxWindows (feed behaviour — never reaches the floor)', async () => {
    let calls = 0
    const out = await scanBackward(
      async (from, to) => {
        calls += 1
        return [`${from}-${to}`]
      },
      { latest: 1_000_000n, floor: 0n, window: 1000n, maxWindows: 2 },
    )
    expect(calls).toBe(2)
    expect(out).toEqual(['999001-1000000', '998001-999000'])
  })
})

describe('scanBackward throughQuiet', () => {
  it('walks past maxWindows while nothing is found, and stops at the first window that has posts', async () => {
    const seen: bigint[] = []
    const out = await scanBackward(
      async (from) => {
        seen.push(from)
        return from === 11n ? ['old post'] : []
      },
      { latest: 100n, floor: 0n, window: 30n, maxWindows: 1, throughQuiet: true },
    )
    expect(seen).toEqual([71n, 41n, 11n])
    expect(out).toEqual(['old post'])
  })

  it('still stops at maxWindows when the recent windows have posts', async () => {
    let calls = 0
    const out = await scanBackward(
      async (from) => {
        calls += 1
        return [`${from}`]
      },
      { latest: 100n, floor: 0n, window: 30n, maxWindows: 2, throughQuiet: true },
    )
    expect(calls).toBe(2)
    expect(out).toEqual(['71', '41'])
  })

  it('returns [] only once the floor is reached', async () => {
    const seen: bigint[] = []
    const out = await scanBackward(
      async (from) => {
        seen.push(from)
        return []
      },
      { latest: 100n, floor: 0n, window: 30n, maxWindows: 1, throughQuiet: true },
    )
    expect(seen).toEqual([71n, 41n, 11n, 0n])
    expect(out).toEqual([])
  })
})

describe('scanBackward when a wide window is refused', () => {
  it('fetches the refused window again in FALLBACK_LOG_WINDOW pieces, newest first', async () => {
    const asked: Array<[bigint, bigint]> = []
    const logs = await scanBackward(
      async (from, to) => {
        asked.push([from, to])
        if (to - from + 1n > FALLBACK_LOG_WINDOW) throw new Error('range too wide')
        return [`${from}-${to}`]
      },
      { latest: 49_999n, floor: 30_000n, window: 50_000n },
    )
    expect(asked).toEqual([
      [30_000n, 49_999n],
      [40_000n, 49_999n],
      [30_000n, 39_999n],
    ])
    expect(logs).toEqual(['40000-49999', '30000-39999'])
  })

  it('throws when a piece is refused too', async () => {
    await expect(
      scanBackward(
        async () => {
          throw new Error('down')
        },
        { latest: 49_999n, floor: 0n, window: 50_000n },
      ),
    ).rejects.toThrow('down')
  })
})
