/**
 * The checkpoint keeper as a Cloudflare Worker: the cron trigger records, and `GET /health` says
 * whether every pool is covered and the keeper can pay, for an uptime check to alarm on.
 *
 *   scheduled (every minute)   record each pool whose newest record is `RECORD_AFTER_SECONDS` old
 *   GET /health                200 when every pool's newest record is at most 300s old and the
 *                              keeper's balance is at or above `MIN_BALANCE_WEI`; 503 otherwise
 */

import { viemChain, type ChainEnv } from './chain'
import { health, parseConfig, tick } from './keeper'

export interface Env extends ChainEnv {
  POOL_IDS?: string
  RECORD_AFTER_SECONDS?: string
  MIN_BALANCE_WEI?: string
  MAX_BASE_FEE_WEI?: string
}

export default {
  async scheduled(_controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(
      (async () => {
        const outcomes = await tick(parseConfig({ ...env }), viemChain(env))
        for (const o of outcomes) {
          if (o.outcome === 'failed') console.error(JSON.stringify(o))
          else console.log(JSON.stringify(o))
        }
      })(),
    )
  },

  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url)
    if (request.method !== 'GET' || url.pathname !== '/health') return new Response('not found', { status: 404 })
    try {
      const report = await health(parseConfig({ ...env }), viemChain(env))
      return Response.json(report, { status: report.ok ? 200 : 503 })
    } catch (err) {
      return Response.json(
        { ok: false, error: err instanceof Error ? err.message : String(err) },
        { status: 503 },
      )
    }
  },
}
