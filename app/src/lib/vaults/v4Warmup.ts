/**
 * The sweep schedule for a vault priced by a V4 reference (registry reference kind 2).
 *
 * A hookless V4 pool keeps no price history, so the reference reads a time-weighted price from
 * `V4PriceCheckpoint`, which knows only what callers have recorded. Every `convertAndAddLiquidity`
 * records the pool first; a convert that finds the history too short or too old keeps that record,
 * emits `ReferenceWarming`, returns 0 and converts nothing. A record weighs nothing in its own block,
 * so warming a cold reference takes several sweeps in separate blocks: from cold, three sweeps five
 * minutes apart, then a fourth a window (30 minutes for MS2) after the first, which converts.
 *
 * This mirrors the checkpoint's read rule over the records it has written (its `Checkpointed` events),
 * so the page can say which sweep is next and when. It is a plan, not the gate: the contract decides
 * at send time, and the page asks it directly (`consult`) whether a read works now.
 *
 * The rule, from `V4PriceCheckpoint.consult(poolId, window)` at time `at`:
 *   - the read starts at the newest record at or before `at - window` (none: no history yet);
 *   - that record must be at most `MAX_RECORD_WEIGHT` seconds older than `at - window` (else stale);
 *   - each record from there on weighs the seconds until the next record, capped at
 *     `MAX_RECORD_WEIGHT`, and the newest weighs the seconds until `at`;
 *   - the read works when that weight is at least half the window.
 */

/** `V4PriceCheckpoint.MAX_RECORD_WEIGHT`: the most seconds one record counts for. */
export const MAX_RECORD_WEIGHT = 300
/** `V4PriceCheckpoint.MIN_RECORD_SPACING`: a record within this many seconds of the last is a no-op. */
export const MIN_RECORD_SPACING = 60

export type WarmupReason = 'ready' | 'no-history' | 'stale' | 'thin'

/** Whether a read over `window` works at `at`, given record timestamps (any order), and if not, why. */
export function readAt(records: readonly number[], window: number, at: number): WarmupReason {
  const kept = records.filter((t) => t <= at).sort((a, b) => a - b)
  const start = at - window
  let anchor = -1
  for (let i = 0; i < kept.length; i++) if (kept[i]! <= start) anchor = i
  if (anchor < 0) return 'no-history'
  if (kept[anchor]! + MAX_RECORD_WEIGHT < start) return 'stale'
  let weight = 0
  for (let i = anchor; i < kept.length; i++) {
    const until = i + 1 < kept.length ? kept[i + 1]! : at
    weight += Math.min(until - kept[i]!, MAX_RECORD_WEIGHT)
  }
  return weight * 2 >= window ? 'ready' : 'thin'
}

export interface SweepStep {
  /** Unix seconds: the step is due at or after this time. */
  at: number
  /** True for the sweep that converts; false for one that only records and returns 0. */
  converts: boolean
}

export interface WarmupPlan {
  /** The sweeps still to send, in order; the last one converts. Empty only if no plan was found. */
  steps: SweepStep[]
  /** Unix seconds after which the converting sweep stops working if nobody records again. */
  readyUntil: number | undefined
}

/** The first second in `[from, to]` at which a read works, scanning second by second. */
function firstReady(records: readonly number[], window: number, from: number, to: number) {
  for (let t = from; t <= to; t++) if (readAt(records, window, t) === 'ready') return t
  return undefined
}

/**
 * The fewest sweeps from `now` that end in a convert, given the records already written.
 *
 * Greedy, and the greedy choice is the optimum: if the records already standing make a read work at
 * some time, no further record can make it work sooner (a fresh record cannot become the read's
 * starting point until a window has passed). Otherwise one more warming sweep is needed, and spacing
 * it `MAX_RECORD_WEIGHT` after the last record gives that record its full weight.
 */
export function planSweeps(records: readonly number[], window: number, now: number): WarmupPlan {
  const marks = records.filter((t) => t <= now).sort((a, b) => a - b)
  const steps: SweepStep[] = []
  let from = now
  // From cold a half-hour window needs three marks; the cap only guards a malformed window.
  for (let k = 0; k < 16; k++) {
    const ready = firstReady(marks, window, from, from + window + MAX_RECORD_WEIGHT)
    if (ready !== undefined) {
      steps.push({ at: ready, converts: true })
      let until = ready
      while (until < ready + window && readAt(marks, window, until + 1) === 'ready') until++
      return { steps, readyUntil: until }
    }
    const last = marks[marks.length - 1]
    const at = last === undefined ? from : Math.max(from, last + MAX_RECORD_WEIGHT)
    steps.push({ at, converts: false })
    marks.push(at)
    // The next step lands in a later block than this one.
    from = at + 1
  }
  return { steps: [], readyUntil: undefined }
}

function icsTime(unix: number): string {
  return new Date(unix * 1000)
    .toISOString()
    .replace(/[-:]/g, '')
    .replace(/\.\d{3}/, '')
}

/**
 * An iCalendar file with one event per step and an alarm at its time, so a sweeper can put the
 * schedule in the calendar they already watch rather than keep a tab open for half an hour.
 */
export function warmupCalendar(plan: WarmupPlan, vaultName: string, vaultUrl: string, now: number) {
  const events = plan.steps.map((step, i) => {
    const what = step.converts ? 'sweep that converts' : 'warming sweep'
    return [
      'BEGIN:VEVENT',
      `UID:${step.at}-${i}-${vaultUrl.replace(/[^A-Za-z0-9]/g, '')}@sweep`,
      `DTSTAMP:${icsTime(now)}`,
      `DTSTART:${icsTime(step.at)}`,
      `DTEND:${icsTime(step.at + 5 * 60)}`,
      `SUMMARY:${vaultName}: ${what} (${i + 1} of ${plan.steps.length})`,
      `DESCRIPTION:Send the sweep on ${vaultUrl}`,
      'BEGIN:VALARM',
      'ACTION:DISPLAY',
      `DESCRIPTION:${vaultName}: ${what}`,
      'TRIGGER:PT0M',
      'END:VALARM',
      'END:VEVENT',
    ].join('\r\n')
  })
  return [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//ms2fun//sweep//EN',
    ...events,
    'END:VCALENDAR',
  ]
    .join('\r\n')
    .concat('\r\n')
}

/** The plan as plain lines for a team chat, in the reader's local clock. */
export function warmupText(plan: WarmupPlan, vaultName: string, vaultUrl: string) {
  const clock = (unix: number) =>
    new Date(unix * 1000).toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit' })
  const lines = plan.steps.map(
    (step, i) =>
      `${i + 1}. at ${clock(step.at)}: ${step.converts ? 'sweep, which converts' : 'warming sweep (records the price, converts nothing)'}`,
  )
  return [`Sweep plan for ${vaultName} (${vaultUrl}):`, ...lines, 'Anyone can send any step.'].join(
    '\n',
  )
}
