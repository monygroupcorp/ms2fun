/**
 * The checkpoint kept warm on demand, instead of forever: a Durable Object that ticks the keeper every
 * `POLL_MS` for a bounded burst, then stops and costs nothing more until something asks again.
 *
 * This exists because "always on" is a choice, not the only way to keep the pool recordable, and it is
 * the one that keeps spending mainnet gas whether anyone is about to use MS2's vaults or not. The
 * checkpoint's hour of history cannot be built in one call — a record only weighs the seconds it stood,
 * so reaching coverage from cold takes several calls spread over real time — but nothing requires
 * spreading them out every minute, every day, forever. Something that wants an MS2 convert to work soon
 * calls `POST /warm/start` with the lead time it needs (`BURST_WARMUP_MINUTES` below is how long cold
 * history takes to reach coverage); this object ticks on its own alarm until that time passes, then
 * stops rescheduling. A second `/start` while active extends it rather than starting over.
 *
 * Paired with `MAX_BASE_FEE_WEI`, both levers answer the same question — how much this is allowed to
 * cost — from opposite ends: a cron trigger plus a fee cap bounds the rate forever; this bounds the
 * total runtime per activation and otherwise spends nothing. A deployment can run the cron, run this,
 * both, or neither; see README.md "Two ways to keep it warm".
 *
 * `fetch` and `alarm` are the shape Cloudflare's runtime calls on a Durable Object directly; `deps`
 * lets a test replace the chain and the clock without touching that shape.
 */

import type { Env } from './env'
import { viemChain } from './chain'
import { parseConfig, tick, type PoolOutcome } from './keeper'

const ACTIVE_UNTIL_KEY = 'activeUntil'
const LAST_RUN_KEY = 'lastRun'

/** How often this ticks while a burst is active. The cron trigger runs at the same cadence. */
export const POLL_MS = 60_000
/** A request with no `minutes` gets this much warmth: comfortably past the hour the MS2 reference
 *  averages over, so coverage is already full by the time someone converts. */
export const DEFAULT_BURST_MINUTES = 120
/** The longest a single `/start` can ask for; call it again to extend rather than ask for more at once.
 *  Bounds a typo's cost without bounding how long warmth can be kept up by renewing it. */
export const MAX_BURST_MINUTES = 24 * 60

export interface WarmerStorage {
  get<T>(key: string): Promise<T | undefined>
  put(key: string, value: unknown): Promise<void>
  delete(key: string): Promise<boolean>
  getAlarm(): Promise<number | null>
  setAlarm(at: number): Promise<void>
  deleteAlarm(): Promise<void>
}

export type RunTick = () => Promise<PoolOutcome[]>

export interface WarmerDeps {
  /** Builds the one tick this object runs on each alarm, from its own env. Real chain by default. */
  buildRunTick?: (env: Env) => RunTick
  /** Wall clock, in epoch milliseconds. `Date.now` by default; a test moves it without waiting. */
  now?: () => number
}

const defaultBuildRunTick = (env: Env): RunTick => () => tick(parseConfig(env), viemChain(env))

function clampMinutes(input: unknown): number {
  const minutes = Number(input)
  if (!Number.isFinite(minutes) || minutes <= 0) return DEFAULT_BURST_MINUTES
  return Math.min(minutes, MAX_BURST_MINUTES)
}

/**
 * One singleton instance keeps every pool this deployment warms; the pools themselves come from
 * `POOL_IDS`, same as the cron. Cloudflare constructs this with exactly `(state, env)`; `deps` is for
 * tests, never the runtime.
 */
export class Warmer {
  private readonly runTick: RunTick
  private readonly now: () => number

  constructor(
    private readonly state: { storage: WarmerStorage },
    env: Env,
    deps: WarmerDeps = {},
  ) {
    this.runTick = (deps.buildRunTick ?? defaultBuildRunTick)(env)
    this.now = deps.now ?? Date.now
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url)

    if (request.method === 'POST' && url.pathname === '/start') {
      const body = await request.json<{ minutes?: unknown }>().catch(() => ({}) as { minutes?: unknown })
      const minutes = clampMinutes(body?.minutes)
      const now = this.now()
      const requested = now + minutes * 60_000
      const current = (await this.state.storage.get<number>(ACTIVE_UNTIL_KEY)) ?? 0
      const activeUntil = Math.max(current, requested)
      await this.state.storage.put(ACTIVE_UNTIL_KEY, activeUntil)
      if ((await this.state.storage.getAlarm()) === null) await this.state.storage.setAlarm(now)
      return Response.json({ active: true, activeUntil })
    }

    if (request.method === 'POST' && url.pathname === '/stop') {
      await this.state.storage.delete(ACTIVE_UNTIL_KEY)
      await this.state.storage.deleteAlarm()
      return Response.json({ active: false })
    }

    if (request.method === 'GET' && url.pathname === '/status') {
      const activeUntil = (await this.state.storage.get<number>(ACTIVE_UNTIL_KEY)) ?? null
      const lastRun = (await this.state.storage.get(LAST_RUN_KEY)) ?? null
      return Response.json({ active: activeUntil !== null && activeUntil > this.now(), activeUntil, lastRun })
    }

    return new Response('not found', { status: 404 })
  }

  async alarm(): Promise<void> {
    const activeUntil = await this.state.storage.get<number>(ACTIVE_UNTIL_KEY)
    const now = this.now()
    if (activeUntil === undefined || activeUntil <= now) {
      // The burst is over (or was stopped): clear up and do not reschedule. No further cost until the
      // next /start.
      await this.state.storage.delete(ACTIVE_UNTIL_KEY)
      return
    }

    let outcomes: PoolOutcome[] | { error: string }
    try {
      outcomes = await this.runTick()
    } catch (err) {
      outcomes = { error: err instanceof Error ? err.message : String(err) }
    }
    await this.state.storage.put(LAST_RUN_KEY, { at: now, outcomes })
    // Still bounded by activeUntil even if this tick ran long: never wait past the burst's own end.
    await this.state.storage.setAlarm(Math.min(now + POLL_MS, activeUntil))
  }
}
