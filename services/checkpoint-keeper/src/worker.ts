/**
 * The checkpoint keeper as a Cloudflare Worker, two ways at once (run either, both, or neither — see
 * README.md "Two ways to keep it warm"):
 *
 *   scheduled (every minute)   record each pool whose newest record is `RECORD_AFTER_SECONDS` old,
 *                              unless mainnet's base fee is over `MAX_BASE_FEE_WEI` — an always-on
 *                              keeper with a bounded rate
 *   /warm/*                    a `Warmer` Durable Object that does the same ticking, but only for a
 *                              bounded burst after `POST /warm/start` — nothing on its own otherwise
 *   GET /health                200 while every pool's newest record is at most 300s old and the
 *                              keeper's balance is at or above `MIN_BALANCE_WEI`; 503 otherwise
 */

import type { Env } from './env'
import { viemChain } from './chain'
import { health, parseConfig, tick } from './keeper'
import { Warmer } from './warmer'

export { Warmer }

export default {
  async scheduled(_controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(
      (async () => {
        const outcomes = await tick(parseConfig(env), viemChain(env))
        for (const o of outcomes) {
          if (o.outcome === 'failed') console.error(JSON.stringify(o))
          else console.log(JSON.stringify(o))
        }
      })(),
    )
  },

  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url)

    if (url.pathname.startsWith('/warm/')) {
      if (!env.WARMER) return new Response('WARMER is not bound', { status: 503 })
      const stub = env.WARMER.get(env.WARMER.idFromName('warmer'))
      const forwarded = new URL(request.url)
      forwarded.pathname = url.pathname.slice('/warm'.length) || '/'
      return stub.fetch(
        new Request(forwarded, { method: request.method, headers: request.headers, body: request.body }),
      )
    }

    if (request.method !== 'GET' || url.pathname !== '/health') return new Response('not found', { status: 404 })
    try {
      const report = await health(parseConfig(env), viemChain(env))
      return Response.json(report, { status: report.ok ? 200 : 503 })
    } catch (err) {
      return Response.json(
        { ok: false, error: err instanceof Error ? err.message : String(err) },
        { status: 503 },
      )
    }
  },
}
