/**
 * How the service walks the gateway roster: which operator it asks first, when it stops waiting for
 * one and asks the next, and what it remembers about each between requests.
 *
 * ── The failure this exists for ───────────────────────────────────────────────────────────────
 * A gateway that refuses is cheap: the answer comes back and the walk moves on. A gateway that
 * ACCEPTS the connection and never answers is the expensive one. Walked strictly one at a time, it
 * costs every request the whole timeout before the next operator is even asked, and a worker that
 * forgets what it learned costs every cold isolate that same timeout again.
 *
 * Three things answer it:
 *   - STANDING. Each operator's recent faults are remembered, in this isolate and in the cache
 *     bucket, so a fresh isolate starts from what the last one learned. A cooling operator is moved
 *     to the back of the roster rather than dropped, so a roster that is cooling everywhere is still
 *     walked in full.
 *   - HEDGING. When the operator being asked has not answered within `HEDGE_MS`, the next one is
 *     asked as well, and whichever answers first is used. At most two are ever in flight: public
 *     gateways meter by client IP, and asking every operator at once would spend each one's budget
 *     to receive a single answer.
 *   - A NEGATIVE CACHE, for a CID no operator could serve, so a grid asking for it again a moment
 *     later is answered at once instead of walking a roster that has just said no.
 */

import { gatewayUrl, type IpfsGateway } from '../../../app/src/lib/metadata/gateways'

/** How long one gateway gets before it is counted as silent. */
export const GATEWAY_TIMEOUT_MS = 12_000

/**
 * How long the walk waits on one gateway before asking the next one too. Well above what a healthy
 * operator takes for one card, and well below the timeout, so a silent one stops costing the visitor
 * long before it is given up on.
 */
export const HEDGE_MS = 2_500

/** How long an operator cools after its first fault. Doubles with each fault in a row. */
const COOL_BASE_MS = 30_000

/** The longest an operator cools, however many faults it has run up. */
const COOL_MAX_MS = 10 * 60_000

/** How often an isolate re-reads the shared standing, so what other isolates learned reaches it. */
const STANDING_REFRESH_MS = 30_000

/** The bucket key the shared standing lives under. Cannot collide with a CID, which has no `/`. */
export const STANDING_KEY = 'health/gateways'

/** How long a path no gateway could serve is answered at once with a refusal. */
export const NEGATIVE_TTL_MS = 60_000

/** The most paths the negative cache holds, so a caller inventing CIDs cannot grow it unbounded. */
const NEGATIVE_MAX = 2_000

/** One operator's recent record. Absent means healthy. */
interface Standing {
  faults: number
  coolUntil: number
}

/** What one attempt at one gateway came to. */
export type Attempt<T> =
  /** A usable answer: the walk ends here. */
  | { kind: 'answer'; value: T }
  /** The gateway answered, but not with this object (a 404, a body that is not what was asked). */
  | { kind: 'miss' }
  /** The gateway is unwell: a timeout, a refused connection, a 5xx, a 429. */
  | { kind: 'fault' }

/** The one bucket operation the standing needs, so a test can hand in a stand-in. */
interface StandingStore {
  get(key: string): Promise<{ text(): Promise<string> } | null>
  put(key: string, value: string): Promise<unknown>
}

/**
 * Module scope on purpose: an isolate serves many requests, and what one of them learned about an
 * operator is exactly what the next one needs. The bucket carries it past the isolate's lifetime.
 */
const standings = new Map<string, Standing>()
let standingReadAt = Number.NEGATIVE_INFINITY
const negatives = new Map<string, number>()

/** Forget everything this isolate has learned. For tests, which share one module instance. */
export function forgetRoster(): void {
  standings.clear()
  negatives.clear()
  standingReadAt = Number.NEGATIVE_INFINITY
}

/**
 * Bring this isolate's standing up to date with the shared copy, at most once per refresh interval.
 *
 * Merged rather than replaced: for each operator the LATER cooling wins, so neither a stale shared
 * copy nor a fresh isolate can clear a fault the other has just seen.
 */
export async function loadStanding(store: StandingStore, now = Date.now()): Promise<void> {
  if (now - standingReadAt < STANDING_REFRESH_MS) return
  standingReadAt = now
  try {
    const object = await store.get(STANDING_KEY)
    if (object === null) return
    const shared = JSON.parse(await object.text()) as Record<string, Standing>
    for (const [operator, s] of Object.entries(shared)) {
      if (typeof s?.coolUntil !== 'number' || typeof s.faults !== 'number') continue
      const mine = standings.get(operator)
      if (mine === undefined || s.coolUntil > mine.coolUntil) standings.set(operator, s)
    }
  } catch {
    // An unreadable shared copy is the same as none: this isolate learns for itself.
  }
}

/** Write this isolate's standing back for the others. Only called when something changed. */
export async function saveStanding(store: StandingStore, now = Date.now()): Promise<void> {
  const live: Record<string, Standing> = {}
  for (const [operator, s] of standings) if (s.coolUntil > now) live[operator] = s
  await store.put(STANDING_KEY, JSON.stringify(live))
}

/** Whether an operator is cooling right now. */
export function isCooling(operator: string, now = Date.now()): boolean {
  return (standings.get(operator)?.coolUntil ?? 0) > now
}

/**
 * The roster in the order to ask it: healthy operators in their configured order, then cooling ones
 * soonest-to-recover first. Nothing is dropped — a roster where every operator is cooling is still
 * walked, because the alternative is answering 502 without having asked anybody.
 */
export function ordered(gateways: readonly IpfsGateway[], now = Date.now()): IpfsGateway[] {
  const healthy = gateways.filter((g) => !isCooling(g.operator, now))
  const cooling = gateways
    .filter((g) => isCooling(g.operator, now))
    .sort((a, b) => standings.get(a.operator)!.coolUntil - standings.get(b.operator)!.coolUntil)
  return [...healthy, ...cooling]
}

/** Returns true when the operator's standing changed and is worth writing back. */
function recordFault(operator: string, now: number): boolean {
  const faults = (standings.get(operator)?.faults ?? 0) + 1
  const cool = Math.min(COOL_BASE_MS * 2 ** (faults - 1), COOL_MAX_MS)
  standings.set(operator, { faults, coolUntil: now + cool })
  return true
}

/** Returns true when the operator had a record to clear. */
function recordAnswer(operator: string): boolean {
  return standings.delete(operator)
}

/** Whether a path was refused by every operator within the last `NEGATIVE_TTL_MS`. */
export function isKnownMissing(key: string, now = Date.now()): boolean {
  const until = negatives.get(key)
  if (until === undefined) return false
  if (until > now) return true
  negatives.delete(key)
  return false
}

/** Remember that no operator could serve a path, for `NEGATIVE_TTL_MS`. */
export function rememberMissing(key: string, now = Date.now()): void {
  if (negatives.size >= NEGATIVE_MAX) {
    // Oldest first: a Map iterates in insertion order.
    const oldest = negatives.keys().next().value
    if (oldest !== undefined) negatives.delete(oldest)
  }
  negatives.delete(key)
  negatives.set(key, now + NEGATIVE_TTL_MS)
}

/** Whether a gateway's status says it is unwell, as opposed to not holding this object. */
export function isFaultStatus(status: number): boolean {
  return status === 429 || status >= 500
}

/**
 * Walk the roster for one path, hedged, and return the first usable answer or null.
 *
 * `attempt` is given the gateway's URL and a signal that fires on the gateway timeout or when
 * another attempt has won; it decides what counts as an answer. A throw is counted as a fault.
 *
 * `changed` is called once, when the walk has altered any operator's standing, so the caller can
 * write it back with `waitUntil` rather than holding the response for it.
 *
 * An operator still in flight when another answers is aborted, and it is counted as a fault if it
 * had already outlasted the hedge: it was asked, it was given the hedge interval, and something
 * else answered first. Without that, a gateway that never answers would never cool, because the
 * hedge would always rescue the request before its own timeout fired.
 */
export function walkRoster<T>(
  path: string,
  gateways: readonly IpfsGateway[],
  attempt: (url: string, signal: AbortSignal) => Promise<Attempt<T>>,
  changed: () => void,
): Promise<T | null> {
  const queue = ordered(gateways).flatMap((gateway) => {
    const url = gatewayUrl(gateway, path)
    return url === null ? [] : [{ gateway, url }]
  })

  return new Promise((resolve) => {
    const inFlight = new Set<{ operator: string; startedAt: number; abort: () => void }>()
    let next = 0
    let done = false
    let dirty = false
    let hedge: ReturnType<typeof setTimeout> | undefined

    const finish = (value: T | null) => {
      done = true
      if (hedge !== undefined) clearTimeout(hedge)
      const now = Date.now()
      for (const running of inFlight) {
        if (value !== null && now - running.startedAt >= HEDGE_MS) {
          dirty = recordFault(running.operator, now) || dirty
        }
        running.abort()
      }
      inFlight.clear()
      if (dirty) changed()
      resolve(value)
    }

    const launch = () => {
      if (done) return
      if (hedge !== undefined) clearTimeout(hedge)
      if (next >= queue.length) {
        if (inFlight.size === 0) finish(null)
        return
      }
      const { gateway, url } = queue[next++]!
      const controller = new AbortController()
      const timer = setTimeout(() => controller.abort(), GATEWAY_TIMEOUT_MS)
      const running = {
        operator: gateway.operator,
        startedAt: Date.now(),
        abort: () => controller.abort(),
      }
      inFlight.add(running)

      attempt(url, controller.signal)
        .catch((): Attempt<T> => ({ kind: 'fault' }))
        .then((outcome) => {
          // The winner's timer is left running on purpose: its body is still being read, and a
          // gateway that sends headers and then stalls must not hold the request open forever.
          if (outcome.kind !== 'answer') clearTimeout(timer)
          if (done) return
          inFlight.delete(running)
          if (outcome.kind === 'answer') {
            dirty = recordAnswer(gateway.operator) || dirty
            finish(outcome.value)
            return
          }
          if (outcome.kind === 'fault') dirty = recordFault(gateway.operator, Date.now()) || dirty
          launch()
        })

      // Hedge only from a single attempt in flight: a second is the most any one request spends.
      if (inFlight.size < 2) hedge = setTimeout(launch, HEDGE_MS)
    }

    launch()
  })
}
