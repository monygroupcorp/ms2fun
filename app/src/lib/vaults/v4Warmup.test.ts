import { describe, expect, it } from 'vitest'
import { planSweeps, readAt, warmupCalendar, warmupText } from './v4Warmup'

const WINDOW = 1800
const T0 = 1_700_000_000

describe('readAt', () => {
  it('has no history before any record is a window old', () => {
    expect(readAt([], WINDOW, T0)).toBe('no-history')
    expect(readAt([T0, T0 + 300, T0 + 600], WINDOW, T0 + 1799)).toBe('no-history')
  })

  it('reads with three records five minutes apart, a window after the first', () => {
    expect(readAt([T0, T0 + 300, T0 + 600], WINDOW, T0 + 1800)).toBe('ready')
  })

  it('is thin with two records', () => {
    expect(readAt([T0, T0 + 300], WINDOW, T0 + 1800)).toBe('thin')
  })

  it('refuses a read that would start from a record long before the window', () => {
    const lastWeek = T0 - 7 * 24 * 3600
    expect(readAt([lastWeek, T0, T0 + 300, T0 + 600], WINDOW, T0 + 601)).toBe('stale')
  })

  it('gives a record in the read block no weight', () => {
    expect(readAt([T0, T0 + 300, T0 + 1800], WINDOW, T0 + 1800)).toBe('thin')
  })
})

describe('planSweeps', () => {
  it('from cold: three warming sweeps five minutes apart, then a convert a window after the first', () => {
    const plan = planSweeps([], WINDOW, T0)
    expect(plan.steps).toEqual([
      { at: T0, converts: false },
      { at: T0 + 300, converts: false },
      { at: T0 + 600, converts: false },
      { at: T0 + 1800, converts: true },
    ])
    // Three records keep the read open for five minutes; after that the first falls out.
    expect(plan.readyUntil).toBe(T0 + 2099)
  })

  it('picks up where the team left off', () => {
    const plan = planSweeps([T0, T0 + 300], WINDOW, T0 + 420)
    expect(plan.steps).toEqual([
      { at: T0 + 600, converts: false },
      { at: T0 + 1800, converts: true },
    ])
  })

  it('treats a stale history as cold', () => {
    const lastWeek = T0 - 7 * 24 * 3600
    const history = [0, 300, 600, 900, 1200, 1500].map((d) => lastWeek + d)
    expect(planSweeps(history, WINDOW, T0).steps).toHaveLength(4)
  })

  it('converts at once when a read already works', () => {
    const records = [0, 300, 600, 900, 1200, 1500].map((d) => T0 + d)
    const plan = planSweeps(records, WINDOW, T0 + 1800)
    expect(plan.steps).toEqual([{ at: T0 + 1800, converts: true }])
  })
})

describe('warmup reminders', () => {
  const plan = planSweeps([], WINDOW, T0)

  it('writes one calendar event with an alarm per step', () => {
    const ics = warmupCalendar(plan, 'MS2 vault', 'https://example.test/vault/0x1', T0)
    expect(ics.match(/BEGIN:VEVENT/g)).toHaveLength(4)
    expect(ics.match(/BEGIN:VALARM/g)).toHaveLength(4)
    expect(ics).toContain('SUMMARY:MS2 vault: sweep that converts (4 of 4)')
    expect(ics.startsWith('BEGIN:VCALENDAR\r\n')).toBe(true)
  })

  it('writes the plan as lines for a team chat', () => {
    const text = warmupText(plan, 'MS2 vault', 'https://example.test/vault/0x1')
    expect(text.split('\n')).toHaveLength(6)
    expect(text).toContain('4. at ')
    expect(text).toContain('Anyone can send any step.')
  })
})
