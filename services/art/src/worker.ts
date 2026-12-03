/**
 * The art delivery service: a read-through cache in front of the public IPFS gateway roster.
 *
 * ── What it is, and the thing it deliberately is not ──────────────────────────────────────────
 * A visitor's first, cold-cache view of a collection grid asks a public gateway for every card.
 * Public gateways meter by client IP, so the grid that decides whether a stranger stays is the one
 * most likely to go grey. This serves those bytes from infrastructure we control instead.
 *
 * The read path is a CACHE AND NOT CUSTODY. It stores what it has served, it evicts on the cache
 * bucket's own lifecycle rule, and it claims no permanence: a collection whose own pin dies
 * degrades visibly rather than being hosted by us forever. Nothing on that path pins, re-pins, or
 * promises to hold anything — pinning work that is not ours is an unbounded bill, a moderation
 * surface, and a promise we would have to keep.
 *
 * ── The one exception: art uploaded through the site ──────────────────────────────────────────
 * A creator may upload art through the launch wizard instead of setting up IPFS first. That art is
 * HOSTED: held in a separate bucket with no eviction rule, addressed by the IPFS CIDs it was built
 * under, for a limited time and with no permanence claim. Unlaunched uploads expire after a week; a
 * launched collection's art stays hosted, and its creator is encouraged to move it to IPFS once the
 * collection graduates — the collection page builds the move for them. The CID is what makes the
 * move cheap. The code is in `hosted/`, and every read route here asks it first and falls through
 * to the cache and roster when the CID is not hosted.
 *
 * ── Why the app is not required to know about it ──────────────────────────────────────────────
 * The app addresses this service only when `VITE_ART_SERVICE` names one, and it reports failures
 * against the same health tracking it uses for gateways (`ART_SERVICE_KEY`), so a service that is
 * down, throttled or switched off cools and is skipped — and the roster underneath it carries on
 * exactly as it did before this existed. Unset is a supported state, not a degraded one. That is
 * what keeps a fork able to run with its own service or with none at all.
 *
 * ── The requests this answers ─────────────────────────────────────────────────────────────────
 *   GET /art/<ipfs-path>?w=<width>    the image, at one of the rungs the app snaps to
 *   GET /meta/<ipfs-path>             the collection's metadata JSON, verbatim
 *   GET /ipfs/<cid>/<file>            gateway-shaped: hosted bytes first, else cache and roster
 *   GET /car/<cid>                    the CAR a hosted root arrived in, to move it to IPFS
 *   GET /hosting/<instance>           whether a launched collection has graduated or moved to IPFS
 *   POST /warm/<ipfs-path>            cache a new collection's first grid at every width
 *   /upload/...                       sign-in, upload, bind — see `hosted/routes.ts`
 *
 * BOTH, because one without the other does not achieve the thing. A card cannot render art until it
 * has read the JSON that names the art's CID, so a grid served art from here and metadata from a
 * public gateway still spends one third-party request per card, still on the viewer's own metered
 * IP, and still before anything appears. The JSON is the FIRST request of the two and the art
 * service was answering only the second.
 *
 * `<ipfs-path>` is `<cid>` or `<cid>/<file>`. Both shapes are fixed by `artServiceUrl()` and
 * `metaServiceUrl()` in app/src/lib/metadata/uri.ts; this file answers them and does not get to
 * invent its own.
 */

import { sniffImage } from '../../../app/src/lib/art/hostingLimits'
import { IPFS_GATEWAYS, type IpfsGateway } from '../../../app/src/lib/metadata/gateways'
import type { RootIndex } from './hosted/car'
import type { HostingEnv } from './hosted/config'
import {
  handleHostingStatus,
  handleUpload,
  readHosted,
  serveCar,
  serveHostedFile,
} from './hosted/routes'
import { loadIndex, readHostedFile } from './hosted/store'
import {
  isFaultStatus,
  isKnownMissing,
  loadStanding,
  NEGATIVE_TTL_MS,
  rememberMissing,
  saveStanding,
  walkRoster,
  type Attempt,
} from './roster'

export { HostingLedger } from './hosted/ledgerObject'

export interface Env extends HostingEnv {
  /** Where served bytes are cached. Eviction is the bucket's lifecycle rule, not this worker's job. */
  ART_CACHE: R2Bucket
  /**
   * Comma-separated width rungs this deployment will serve, mirroring `ART_WIDTHS` in the app.
   * Read from configuration rather than hardcoded so a deployment cannot be made to mint an
   * unbounded number of variants by a caller that invents its own widths.
   */
  ART_WIDTHS?: string
  /**
   * CIDs this deployment will not redistribute, comma- or whitespace-separated.
   *
   * THE SCOPE IS OUR OWN DOMAIN AND NOTHING WIDER. An entry here stops this service serving the
   * object and drops whatever it had cached; it does not remove the object from IPFS, which is not
   * ours to remove, and it does not touch the public roster the app falls back to. A denied CID
   * therefore still reaches a viewer through a gateway — what changes is that it no longer reaches
   * them through us. Saying more than that in a takedown reply would be a promise nobody can keep.
   *
   * A path under a denied CID is denied too: a takedown is about the work, not one file of it.
   */
  ART_DENYLIST?: string
  /**
   * A gateway on an account WE control, tried before the public roster. A base URL
   * (`https://<name>.mypinata.cloud`, with or without a trailing `/ipfs/`).
   *
   * The public roster meters by client IP, and the client here is a Cloudflare datacentre rather
   * than a visitor: measured 2026-09-29, `ipfs.io` and `dweb.link` answer a plain request 429, and
   * the roster as shipped returned this worker nothing at all while the same CID came back
   * `200 image/png` to a laptop. Every card 502'd. A dedicated gateway answers an origin server
   * because its quota belongs to the account that pins the art, not to whoever is asking.
   *
   * SET AT DEPLOY TIME AND NAMED NOWHERE IN THIS REPOSITORY (`wrangler deploy --var
   * ART_GATEWAY_LEAD:...`), for the same reason no account identifier is: a fork stands up its own
   * or runs without one. Unset is supported and is exactly today's behaviour, the public roster
   * alone. It LEADS the roster, it does not replace it: a dedicated gateway that is down, over
   * quota or misconfigured falls through to the public entries like any other operator.
   */
  ART_GATEWAY_LEAD?: string
}

/** Mirrors `ART_WIDTHS` in app/src/lib/metadata/uri.ts. Kept in sync by the test in this package. */
const DEFAULT_WIDTHS = [320, 640, 1024] as const

/**
 * The largest object worth caching. Art above this is proxied but not stored: a grid card never
 * needs it, and one multi-hundred-megabyte upload should not be able to fill the bucket.
 */
const MAX_CACHEABLE_BYTES = 32 * 1024 * 1024

/**
 * Cap on a metadata document, far below the art cap on purpose.
 *
 * A collection's JSON is a name, a description and some pointers — kilobytes. Anything at this size
 * is not metadata, and refusing it here is what stops one pathological document being read into
 * memory and stored under a key the app will ask for on every card.
 */
const MAX_META_BYTES = 512 * 1024

/**
 * A CID with an optional path after it, and nothing that could climb out of it.
 *
 * `.` and `..` segments are refused outright rather than normalised, because normalising invites
 * the question of which layer normalised first — this worker, the runtime, or the gateway — and the
 * three do not have to agree.
 */
const IPFS_PATH = /^[A-Za-z0-9]{46,}(?:\/[A-Za-z0-9._~+-]+)*$/

/**
 * The roster this deployment asks, lead gateway first.
 *
 * Returns `IPFS_GATEWAYS` unchanged when no lead is configured, so an unset deployment behaves
 * exactly as it did before this existed — the same promise `ART_WIDTHS` and `ART_DENYLIST` make.
 */
function rosterOf(env: Env): readonly IpfsGateway[] {
  const lead = leadGateway(env.ART_GATEWAY_LEAD)
  return lead === null ? IPFS_GATEWAYS : [lead, ...IPFS_GATEWAYS]
}

/**
 * Turns the configured value into a path-form gateway, or null when it names none.
 *
 * `https://x.mypinata.cloud` and `https://x.mypinata.cloud/ipfs/` mean the same deployment, so both
 * are accepted and normalised to the second — an operator should not have to remember which half of
 * the URL this variable wants.
 *
 * Anything that is not an https origin is IGNORED rather than prepended as a broken entry. A
 * malformed lead left in the list would be a guaranteed timeout at the head of every single fetch,
 * which is worse than not having one.
 */
export function leadGateway(raw: string | undefined): IpfsGateway | null {
  const trimmed = raw?.trim().replace(/\/+$/, '')
  if (!trimmed || !/^https:\/\//.test(trimmed)) return null
  const base = trimmed.endsWith('/ipfs') ? `${trimmed}/` : `${trimmed}/ipfs/`
  return { operator: 'lead', form: 'path', base }
}

function widthsOf(env: Env): readonly number[] {
  const raw = env.ART_WIDTHS?.trim()
  if (!raw) return DEFAULT_WIDTHS
  const parsed = raw
    .split(',')
    .map((part) => Number.parseInt(part.trim(), 10))
    .filter((n) => Number.isInteger(n) && n > 0 && n <= 8192)
  return parsed.length > 0 ? parsed : DEFAULT_WIDTHS
}

/**
 * The CIDs this deployment refuses, as a set.
 *
 * Parsed per request rather than cached in module scope: an isolate can live for a long time, and a
 * takedown that only takes effect after a redeploy or an eviction is not a takedown. Splitting a
 * short string is cheaper than the R2 read it precedes.
 */
function denylistOf(env: Env): ReadonlySet<string> {
  const raw = env.ART_DENYLIST?.trim()
  if (!raw) return new Set()
  return new Set(
    raw
      .split(/[\s,]+/)
      .map((entry) => entry.trim())
      .filter((entry) => entry.length > 0)
      // Only the CID is matched, so an operator who pastes a full path or an ipfs:// URL by mistake
      // still denies the right work rather than nothing at all.
      .map((entry) => entry.replace(/^ipfs:\/\//, '').replace(/^ipfs\//, '').split('/')[0]!),
  )
}

/** The CID part of a request path — the unit a takedown names. */
function cidOf(path: string): string {
  return path.split('/')[0]!
}

/** The part of a request path after the CID; '' for a bare CID. */
function fileOf(path: string): string {
  return path.split('/').slice(1).join('/')
}

function isSafePath(path: string): boolean {
  if (!IPFS_PATH.test(path)) return false
  return !path.split('/').some((seg) => seg === '.' || seg === '..')
}

/** The bucket key for one variant. The width is part of the key, so rungs never collide. */
function cacheKey(path: string, width: number): string {
  return `${path}@w${width}`
}

/** The bucket key for a metadata document. Prefixed so it can never collide with a width key. */
function metaKey(path: string): string {
  return `meta/${path}`
}

/** The bucket key for an original fetched through `/ipfs/`. Prefixed apart from both of the above. */
function ipfsKey(path: string): string {
  return `ipfs/${path}`
}

/**
 * Whether an upstream answer is plausibly the JSON document that was asked for.
 *
 * A public gateway that cannot serve a CID often answers 200 with an HTML error page, and a
 * gateway-supplied HTML document stored under a metadata key and then served from our own origin is
 * the shape of a much worse bug than a cache miss. The app has the same guard; this one exists so a
 * bad answer is never STORED, which the app cannot undo.
 */
function looksLikeJson(contentType: string, body: string): boolean {
  if (/^\s*text\/html\b/i.test(contentType)) return false
  const head = body.trimStart().slice(0, 1)
  return head === '{' || head === '['
}

/** The response for a metadata document: JSON, never interpreted, cacheable by content address. */
function servedJson(body: string, cacheStatus: CacheStatus): Response {
  return new Response(body, {
    headers: {
      // Served as JSON whatever the gateway called it — gateways label IPFS JSON as octet-stream,
      // text/plain and worse, and the body has already been checked to parse as JSON.
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'public, max-age=31536000, immutable',
      'x-art-cache': cacheStatus,
      'access-control-allow-origin': '*',
      'x-content-type-options': 'nosniff',
      'content-security-policy': "default-src 'none'; sandbox",
    },
  })
}

/** Where an answer came from: the cache, the roster just now, or hosted storage. */
type CacheStatus = 'hit' | 'miss' | 'hosted'

function served(body: BodyInit, contentType: string, cacheStatus: CacheStatus): Response {
  return new Response(body, {
    headers: {
      'content-type': contentType,
      // Addressed by CID, so the bytes for a given key never change. The bucket may evict them;
      // that is a miss next time and not a different answer.
      'cache-control': 'public, max-age=31536000, immutable',
      'x-art-cache': cacheStatus,
      'access-control-allow-origin': '*',
      // The service returns other people's art. It is never HTML we want interpreted.
      'x-content-type-options': 'nosniff',
      'content-security-policy': "default-src 'none'; sandbox",
    },
  })
}

/**
 * Walk the roster with this request's standing loaded, and write the standing back if the walk
 * changed it. Every roster walk in this file goes through here, so each one both uses and adds to
 * what the service knows about its operators.
 */
async function walk<T>(
  path: string,
  env: Env,
  ctx: ExecutionContext,
  attempt: (url: string, signal: AbortSignal) => Promise<Attempt<T>>,
): Promise<T | null> {
  await loadStanding(env.ART_CACHE)
  return walkRoster(path, rosterOf(env), attempt, () =>
    ctx.waitUntil(saveStanding(env.ART_CACHE).catch(() => undefined)),
  )
}

/** A non-answer from a gateway, classed as a fault or a miss, with its body released. */
function refused<T>(res: Response): Attempt<T> {
  void res.body?.cancel().catch(() => undefined)
  return isFaultStatus(res.status) ? { kind: 'fault' } : { kind: 'miss' }
}

/**
 * The answer when no operator could serve a path: 502, so the app cools this service the way it
 * cools a gateway and falls back to asking the roster itself — the fallback is the point, not a
 * last resort.
 *
 * The path is remembered for `NEGATIVE_TTL_MS`, and a request for it inside that window gets the
 * same 502 at once, marked `x-art-cache: negative`, instead of walking a roster that has just said
 * no. A grid asks for each card at several widths and from several viewers at once; without this,
 * one CID nobody holds would cost a full roster walk per ask. Brief on purpose: a fresh upload can
 * take a minute to reach the gateways, and it must not be refused for longer than that.
 */
function noGatewayAnswered(key: string, remembered: boolean): Response {
  if (!remembered) rememberMissing(key)
  return new Response('no gateway answered', {
    status: 502,
    headers: {
      'x-art-cache': remembered ? 'negative' : 'miss',
      'retry-after': String(Math.ceil(NEGATIVE_TTL_MS / 1000)),
    },
  })
}

/**
 * Ask the roster for the bytes, hedged: see `roster.ts` for the order, the hedge and what is
 * remembered.
 *
 * A plain fetch, with no `cf.image`. Cloudflare's resizer caps the subrequest it makes at about
 * 6.5 s whatever the signal says (measured 2026-09-29: the same roster walk took 6.7 s with it and
 * 28.9 s without), so with it the gateway timeout never governed and a gateway that accepts and
 * never answers ended the walk instead of handing it to the next operator. The width is applied
 * afterwards, to bytes already in hand — see `rungOf`.
 */
function fetchFromRoster(path: string, env: Env, ctx: ExecutionContext): Promise<Response | null> {
  return walk(path, env, ctx, async (url, signal) => {
    const res = await fetch(url, { signal })
    if (res.ok && res.body !== null) return { kind: 'answer', value: res }
    return refused(res)
  })
}

/**
 * Ask the roster for a metadata document, walked the same way as the art path.
 *
 * Returns the body as text rather than a stream: it has to be read to be checked, it is small by
 * definition, and having it in hand is what lets the same bytes go to the visitor and the bucket
 * without a tee.
 */
function fetchMetaFromRoster(
  path: string,
  env: Env,
  ctx: ExecutionContext,
): Promise<string | null> {
  return walk(path, env, ctx, async (url, signal): Promise<Attempt<string>> => {
    const res = await fetch(url, { signal })
    if (!res.ok) return refused(res)
    const length = Number.parseInt(res.headers.get('content-length') ?? '', 10)
    if (Number.isInteger(length) && length > MAX_META_BYTES) return refused(res)
    const body = await res.text()
    // Re-checked after reading, because a gateway need not send content-length at all and this is
    // the only bound that always holds.
    if (body.length > MAX_META_BYTES) return { kind: 'miss' }
    if (!looksLikeJson(res.headers.get('content-type') ?? '', body)) return { kind: 'miss' }
    // Parsed and not merely sniffed: an answer this cannot parse is one the app could not use, and
    // storing it would serve the same unusable bytes from our origin until it was evicted.
    try {
      JSON.parse(body)
    } catch {
      return { kind: 'miss' }
    }
    return { kind: 'answer', value: body }
  })
}

/** 410 for a denied CID, with every key this deployment could be holding for it dropped. */
function gone(env: Env, ctx: ExecutionContext, path: string, widths: readonly number[]): Response {
  ctx.waitUntil(
    Promise.all([
      ...widths.map((w) => env.ART_CACHE.delete(cacheKey(path, w))),
      env.ART_CACHE.delete(metaKey(path)),
      env.ART_CACHE.delete(ipfsKey(path)),
    ]).then(
      () => undefined,
      () => undefined,
    ),
  )
  return new Response('gone', {
    status: 410,
    headers: {
      'content-type': 'text/plain',
      // Never cached at the edge: the next request must re-read the denylist, so removing an entry
      // takes effect immediately and a stale 410 cannot outlive the decision.
      'cache-control': 'no-store',
      'access-control-allow-origin': '*',
    },
  })
}

/**
 * The metadata half of the service: a read-through cache for a collection's JSON.
 *
 * No width, no resize, no variants — one document, one key. Everything else is the art path's
 * reasoning applied to a different content type: the denylist first so a denied work costs nothing,
 * at most two gateways in flight so one answer does not spend every operator's budget, and 502
 * when the roster is silent so the app cools this service and falls back to asking the roster
 * itself.
 */
async function serveMeta(
  path: string,
  env: Env,
  ctx: ExecutionContext,
  widths: readonly number[],
): Promise<Response> {
  if (denylistOf(env).has(cidOf(path))) return gone(env, ctx, path, widths)

  // Hosted first: those bytes are already ours and verified, so there is nothing to cache.
  const hosted = await readHosted(env, cidOf(path), fileOf(path))
  if (hosted !== null && hosted.type.startsWith('application/json')) {
    return servedJson(new TextDecoder().decode(hosted.bytes), 'hosted')
  }

  const key = metaKey(path)
  const hit = await env.ART_CACHE.get(key)
  if (hit !== null) return servedJson(await hit.text(), 'hit')

  const missing = `meta:${path}`
  if (isKnownMissing(missing)) return noGatewayAnswered(missing, true)
  const body = await fetchMetaFromRoster(path, env, ctx)
  if (body === null) return noGatewayAnswered(missing, false)

  ctx.waitUntil(
    env.ART_CACHE.put(key, body, {
      httpMetadata: { contentType: 'application/json; charset=utf-8' },
    }).catch(() => {
      // A failed write is a miss next time. It is not a reason to fail this request.
    }),
  )
  return servedJson(body, 'miss')
}

/**
 * Every response leaves here readable cross-origin, the failures included.
 *
 * The success helpers already set this header. The refusals did not, and a refusal a browser
 * cannot READ is worse than the refusal itself: the app asks this service for art, the 502 comes
 * back without the header, and the browser replaces a perfectly clear "no gateway answered" with
 * an opaque network error. The app's health tracking then cannot tell a service that is refusing
 * from one that is unreachable, and the console fills with CORS errors that name no cause.
 *
 * Applied at the edge of the handler rather than per response, so no refusal added later can
 * forget it.
 */
function readableCrossOrigin(response: Response): Response {
  if (response.headers.has('access-control-allow-origin')) return response
  const headers = new Headers(response.headers)
  headers.set('access-control-allow-origin', '*')
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  })
}

/**
 * The answer to a CORS preflight. Only the upload routes need one — a PUT with a bearer token is
 * not a simple request — but answering it everywhere costs nothing and cannot be forgotten.
 */
function preflight(): Response {
  return new Response(null, {
    status: 204,
    headers: {
      'access-control-allow-origin': '*',
      'access-control-allow-methods': 'GET, HEAD, POST, PUT, DELETE, OPTIONS',
      'access-control-allow-headers': 'authorization, content-type',
      'access-control-max-age': '86400',
    },
  })
}

/** A HEAD answers with the headers a GET would have, and no body. */
function headOnly(request: Request, response: Response): Response {
  if (request.method !== 'HEAD' || response.body === null) return response
  return new Response(null, {
    status: response.status,
    statusText: response.statusText,
    headers: response.headers,
  })
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    return readableCrossOrigin(headOnly(request, await handle(request, env, ctx)))
  },
}

async function handle(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  if (request.method === 'OPTIONS') return preflight()

  const url = new URL(request.url)
  if (url.pathname.startsWith('/warm/')) return handleWarm(request, url, env, ctx)
  if (url.pathname.startsWith('/upload/')) {
    return handleUpload(request, env, (cid) => denylistOf(env).has(cid), undefined, (images) =>
      ctx.waitUntil(warmHosted(env, images).catch(() => undefined)),
    )
  }

  if (request.method !== 'GET' && request.method !== 'HEAD') {
    return new Response('method not allowed', { status: 405 })
  }

  if (url.pathname.startsWith('/hosting/')) {
    return handleHostingStatus(env, url.pathname.slice('/hosting/'.length))
  }

  const ART = '/art/'
  const META = '/meta/'
  const IPFS = '/ipfs/'
  const CAR = '/car/'
  const prefix = [META, IPFS, CAR].find((p) => url.pathname.startsWith(p)) ?? ART
  if (!url.pathname.startsWith(prefix)) return new Response('not found', { status: 404 })

  const path = decodeURIComponent(url.pathname.slice(prefix.length))
  if (!isSafePath(path)) return new Response('bad request', { status: 400 })

  const widths = widthsOf(env)

  if (prefix === META) return serveMeta(path, env, ctx, widths)
  if (prefix === IPFS) return serveIpfs(path, env, ctx, widths, request.method)
  if (prefix === CAR) {
    if (path.includes('/')) return new Response('bad request', { status: 400 })
    if (denylistOf(env).has(path)) return gone(env, ctx, path, widths)
    return serveCar(env, path, request.method)
  }

  // BEFORE the bucket read and before any gateway is asked, so a denied object costs nothing and
  // cannot be re-cached by the request that asks for it — the difference between a takedown and a
  // pause. Every rung goes and so does the metadata, because a takedown is about the work and not
  // about one representation of it.
  if (denylistOf(env).has(cidOf(path))) return gone(env, ctx, path, widths)

  const wanted = Number.parseInt(url.searchParams.get('w') ?? '', 10)
  // An unknown width is refused rather than snapped. Snapping here would let any caller mint a
  // new bucket object per width it invents, which is an unbounded bill dressed as a convenience.
  if (!widths.includes(wanted)) return new Response('unsupported width', { status: 400 })

  const key = cacheKey(path, wanted)

  const hit = await env.ART_CACHE.get(key)
  if (hit !== null) {
    const type = hit.httpMetadata?.contentType ?? 'application/octet-stream'
    return served(hit.body, type, 'hit')
  }

  // Hosted art is served from our own storage before any gateway is asked: until it has moved to
  // IPFS, the roster has no copy to give.
  const hosted = await readHosted(env, cidOf(path), fileOf(path))
  if (hosted !== null) {
    if (!hosted.type.startsWith('image/')) return new Response('not an image', { status: 404 })
    const resized = await resize(env, hosted.bytes, hosted.type, wanted)
    if (resized === null) return served(hosted.bytes, hosted.type, 'hosted')
    ctx.waitUntil(
      env.ART_CACHE.put(key, resized.bytes, {
        httpMetadata: { contentType: resized.type },
      }).catch(() => undefined),
    )
    return served(resized.bytes, resized.type, 'miss')
  }

  // Keyed by path and not by width: an object no gateway holds is missing at every rung.
  const missing = `art:${path}`
  if (isKnownMissing(missing)) return noGatewayAnswered(missing, true)
  const upstream = await fetchFromRoster(path, env, ctx)
  if (upstream === null) return noGatewayAnswered(missing, false)

  const type = upstream.headers.get('content-type') ?? 'application/octet-stream'
  const length = Number.parseInt(upstream.headers.get('content-length') ?? '', 10)

  if (Number.isInteger(length) && length > MAX_CACHEABLE_BYTES) {
    return served(upstream.body!, type, 'miss')
  }

  if (env.IMAGES !== undefined) {
    const bytes = new Uint8Array(await upstream.arrayBuffer())
    if (bytes.byteLength > MAX_CACHEABLE_BYTES) return served(bytes, type, 'miss')
    const rung = await rungOf(env, bytes, type, wanted)
    ctx.waitUntil(
      env.ART_CACHE.put(key, rung.bytes, { httpMetadata: { contentType: rung.type } }).catch(
        () => undefined,
      ),
    )
    return served(rung.bytes, rung.type, 'miss')
  }

  // Tee: one copy to the visitor now, one to the bucket after the response is on its way, so a
  // slow write never delays the render this service exists to speed up.
  const [toClient, toCache] = upstream.body!.tee()
  ctx.waitUntil(
    env.ART_CACHE.put(key, toCache, { httpMetadata: { contentType: type } }).catch(() => {
      // A failed write is a miss next time. It is not a reason to fail this request.
    }),
  )
  return served(toClient, type, 'miss')
}

/**
 * A hosted image at one width rung, through the Images binding, or null when it cannot be made.
 *
 * Null is not a failure the viewer sees: the caller serves the original instead, which is exactly
 * what a deployment without the binding does for every hosted image. GIFs are left alone, because a
 * resize would keep one frame of an animation and that is a different piece of art.
 */
async function resize(
  env: Env,
  bytes: Uint8Array,
  type: string,
  width: number,
): Promise<{ bytes: ArrayBuffer; type: string } | null> {
  if (env.IMAGES === undefined || type === 'image/gif') return null
  try {
    const source = new Response(bytes).body!
    const result = await env.IMAGES.input(source)
      .transform({ width, fit: 'scale-down' })
      .output({ format: 'image/webp' })
    const response = result.response()
    return { bytes: await response.arrayBuffer(), type: 'image/webp' }
  } catch {
    return null
  }
}

/**
 * An original from the roster at one width rung, or the original itself when it cannot be resized.
 *
 * The format is read from the bytes and not from the gateway's label: a GIF called
 * `application/octet-stream` must still be left alone, and something that is not a raster image at
 * all (an SVG, a video) is passed through rather than handed to a transformer that would refuse it.
 */
async function rungOf(
  env: Env,
  bytes: Uint8Array,
  type: string,
  width: number,
): Promise<{ bytes: ArrayBuffer | Uint8Array; type: string }> {
  const sniffed = sniffImage(bytes.subarray(0, 16))
  if (sniffed === null) return { bytes, type }
  const resized = await resize(env, bytes, SNIFFED_TYPES[sniffed], width)
  return resized ?? { bytes, type: SNIFFED_TYPES[sniffed] }
}

/** How many of a new upload's images are resized ahead of the first visitor: one grid's worth. */
const WARM_PIECES = 24

/**
 * Resize the first grid of a fresh upload into every rung, so the creator's own first look at their
 * collection is not the request that pays for every resize. Bounded on purpose — warming ten
 * thousand pieces would spend a transformation budget on art nobody may scroll to.
 */
async function warmHosted(env: Env, images: RootIndex): Promise<void> {
  if (env.IMAGES === undefined || env.ART_HOSTED === undefined) return
  const index = await loadIndex(env.ART_HOSTED, images.root)
  if (index === null) return
  const names = Object.keys(index.files)
    .sort((a, b) => Number.parseInt(a, 10) - Number.parseInt(b, 10))
    .slice(0, WARM_PIECES)
  for (const name of names) {
    const file = index.files[name]!
    const bytes = await readHostedFile(env.ART_HOSTED, index, file)
    if (bytes === null) return
    for (const width of widthsOf(env)) {
      const resized = await resize(env, bytes, file.type, width)
      if (resized === null) break
      await env.ART_CACHE.put(cacheKey(`${images.root}/${name}`, width), resized.bytes, {
        httpMetadata: { contentType: resized.type },
      })
    }
  }
}

/** How many of a new collection's pieces are warmed when it is created: the first grid's worth. */
const WARM_GRID = 24

/** How many pieces are warmed at once. Each holds at most two gateways in flight. */
const WARM_CONCURRENCY = 4

/** How long a base, once warmed, is not warmed again by this isolate. */
const WARM_REPEAT_MS = 10 * 60_000

const warmedAt = new Map<string, number>()

/**
 * `POST /warm/<base>`: put a new collection's first grid into the cache at every rung, so the
 * creator's first look at it — and the first stranger's — is served from the bucket rather than
 * waiting on the roster card by card.
 *
 * `<base>` is the collection's per-token base with `ipfs://` and the trailing slash taken off, so
 * piece `n`'s metadata is `<base>/<n>`, the same composition the contract uses. Pieces are read
 * from 1 and warming stops at the first one that does not resolve, which for a small collection is
 * the end of its supply.
 *
 * Answers 202 at once and does the work in `waitUntil`: the caller is a page that is about to
 * navigate away, and nothing it could do with the result would change what it does next. That
 * also means the work is bounded by `waitUntil`'s own limit, which is why the grid is small and
 * warmed a few pieces at a time rather than one by one.
 *
 * NO MORE OPEN THAN `/art/` ALREADY IS. Anyone may ask for any CID there; this asks for at most one
 * grid of them, applies the same denylist, the same caps and the same negative cache, and a base
 * this isolate has just warmed is not warmed again.
 */
function handleWarm(request: Request, url: URL, env: Env, ctx: ExecutionContext): Response {
  if (request.method !== 'POST') return new Response('method not allowed', { status: 405 })
  const base = decodeURIComponent(url.pathname.slice('/warm/'.length)).replace(/\/+$/, '')
  if (!isSafePath(base)) return new Response('bad request', { status: 400 })
  if (denylistOf(env).has(cidOf(base))) return gone(env, ctx, base, widthsOf(env))

  const now = Date.now()
  if ((warmedAt.get(base) ?? 0) > now - WARM_REPEAT_MS) {
    return new Response('already warmed', { status: 202 })
  }
  warmedAt.set(base, now)
  if (warmedAt.size > 1_000) warmedAt.delete(warmedAt.keys().next().value!)

  ctx.waitUntil(warmGrid(base, env, ctx).catch(() => undefined))
  return new Response('warming', { status: 202 })
}

/** Warm pieces 1..WARM_GRID of a base, a few at a time, stopping at the first that does not exist. */
async function warmGrid(base: string, env: Env, ctx: ExecutionContext): Promise<void> {
  let next = 1
  let ended = false
  const worker = async () => {
    while (!ended && next <= WARM_GRID) {
      const piece = next++
      if (!(await warmPiece(`${base}/${piece}`, env, ctx))) ended = true
    }
  }
  await Promise.all(Array.from({ length: WARM_CONCURRENCY }, worker))
}

/**
 * Warm one piece: its metadata, then its image at every rung not already cached. Returns false
 * when the piece's metadata could not be read, which the grid takes as the end of the collection.
 *
 * The image is fetched ONCE and every rung is cut from those bytes, rather than asking the roster
 * once per width.
 */
async function warmPiece(metaPath: string, env: Env, ctx: ExecutionContext): Promise<boolean> {
  const document = await warmMeta(metaPath, env, ctx)
  if (document === null) return false

  let image: unknown
  try {
    image = (JSON.parse(document) as { image?: unknown }).image
  } catch {
    return true
  }
  const path = imagePathOf(image)
  if (path === null || denylistOf(env).has(cidOf(path))) return true

  const widths = widthsOf(env)
  const cold: number[] = []
  for (const width of widths) {
    if ((await env.ART_CACHE.head(cacheKey(path, width))) === null) cold.push(width)
  }
  if (cold.length === 0) return true

  const original = await warmOriginal(path, env, ctx)
  if (original === null) return true
  for (const width of cold) {
    const rung = await rungOf(env, original.bytes, original.type, width)
    await env.ART_CACHE.put(cacheKey(path, width), rung.bytes, {
      httpMetadata: { contentType: rung.type },
    })
  }
  return true
}

/** A piece's metadata document from hosted storage, the cache, or the roster — storing a miss. */
async function warmMeta(path: string, env: Env, ctx: ExecutionContext): Promise<string | null> {
  const hosted = await readHosted(env, cidOf(path), fileOf(path))
  if (hosted !== null) return new TextDecoder().decode(hosted.bytes)
  const hit = await env.ART_CACHE.get(metaKey(path))
  if (hit !== null) return hit.text()
  const missing = `meta:${path}`
  if (isKnownMissing(missing)) return null
  const body = await fetchMetaFromRoster(path, env, ctx)
  if (body === null) {
    rememberMissing(missing)
    return null
  }
  await env.ART_CACHE.put(metaKey(path), body, {
    httpMetadata: { contentType: 'application/json; charset=utf-8' },
  })
  return body
}

/** A piece's original image bytes from hosted storage or the roster, or null. */
async function warmOriginal(
  path: string,
  env: Env,
  ctx: ExecutionContext,
): Promise<{ bytes: Uint8Array; type: string } | null> {
  const hosted = await readHosted(env, cidOf(path), fileOf(path))
  if (hosted !== null) return hosted.type.startsWith('image/') ? hosted : null
  const missing = `art:${path}`
  if (isKnownMissing(missing)) return null
  const upstream = await fetchFromRoster(path, env, ctx)
  if (upstream === null) {
    rememberMissing(missing)
    return null
  }
  const bytes = new Uint8Array(await upstream.arrayBuffer())
  if (bytes.byteLength > MAX_CACHEABLE_BYTES) return null
  return { bytes, type: upstream.headers.get('content-type') ?? 'application/octet-stream' }
}

/**
 * The IPFS path a piece's `image` names, or null when it names none this service can address.
 * Accepts `ipfs://` and gateway-shaped URLs, the two forms the wizard writes.
 */
function imagePathOf(image: unknown): string | null {
  if (typeof image !== 'string') return null
  const trimmed = image.trim()
  const native = /^ipfs:\/\/(?:ipfs\/)?(.+)$/.exec(trimmed)
  const shaped = /^https?:\/\/[^/?#\s]+\/ipfs\/([^?#\s]+)$/.exec(trimmed)
  const path = (native?.[1] ?? shaped?.[1] ?? '').replace(/\/+$/, '')
  return isSafePath(path) ? path : null
}

/**
 * `/ipfs/<cid>/<file>`: the gateway-shaped route hosted art is published under.
 *
 * Hosted bytes first. When the CID is not hosted — never was, or has moved to IPFS since — this
 * answers from the cache and the roster like any gateway would, so a link written while the art was
 * hosted keeps working after it has moved. That is the whole reason hosted art is published under a
 * gateway shape rather than a private one.
 *
 * NOT AN OPEN GATEWAY. Only what this service already knows how to serve safely comes back through
 * the roster: a raster image in one of the hosted formats (sniffed, never taken from the upstream
 * label) or a JSON document. Anything else — an HTML page, an SVG, a script — is refused, because
 * this origin would otherwise be lending its name to whatever a CID happens to contain.
 */
async function serveIpfs(
  path: string,
  env: Env,
  ctx: ExecutionContext,
  widths: readonly number[],
  method: string,
): Promise<Response> {
  if (denylistOf(env).has(cidOf(path))) return gone(env, ctx, path, widths)

  const hosted = await serveHostedFile(env, cidOf(path), fileOf(path), method)
  if (hosted !== null) return hosted

  const metaHit = await env.ART_CACHE.get(metaKey(path))
  if (metaHit !== null) return servedJson(await metaHit.text(), 'hit')
  const hit = await env.ART_CACHE.get(ipfsKey(path))
  if (hit !== null) {
    return served(hit.body, hit.httpMetadata?.contentType ?? 'application/octet-stream', 'hit')
  }

  const missing = `ipfs:${path}`
  if (isKnownMissing(missing)) return noGatewayAnswered(missing, true)
  const answer = await fetchOriginalFromRoster(path, env, ctx)
  if (answer === null) return noGatewayAnswered(missing, false)

  if (answer.kind === 'json') {
    ctx.waitUntil(
      env.ART_CACHE.put(metaKey(path), answer.text, {
        httpMetadata: { contentType: 'application/json; charset=utf-8' },
      }).catch(() => undefined),
    )
    return servedJson(answer.text, 'miss')
  }
  ctx.waitUntil(
    env.ART_CACHE.put(ipfsKey(path), answer.bytes, {
      httpMetadata: { contentType: answer.type },
    }).catch(() => undefined),
  )
  return served(answer.bytes, answer.type, 'miss')
}

const SNIFFED_TYPES = {
  png: 'image/png',
  jpeg: 'image/jpeg',
  webp: 'image/webp',
  gif: 'image/gif',
} as const

/**
 * An original from the roster, classified by its bytes: a raster image, a JSON document, or
 * nothing. Walked the same way as every other roster walk here.
 */
type Original = { kind: 'image'; type: string; bytes: ArrayBuffer } | { kind: 'json'; text: string }

function fetchOriginalFromRoster(
  path: string,
  env: Env,
  ctx: ExecutionContext,
): Promise<Original | null> {
  return walk(path, env, ctx, async (url, signal): Promise<Attempt<Original>> => {
    const res = await fetch(url, { signal })
    if (!res.ok) return refused(res)
    const length = Number.parseInt(res.headers.get('content-length') ?? '', 10)
    if (Number.isInteger(length) && length > MAX_CACHEABLE_BYTES) return refused(res)
    const bytes = await res.arrayBuffer()
    if (bytes.byteLength > MAX_CACHEABLE_BYTES) return { kind: 'miss' }
    const sniffed = sniffImage(new Uint8Array(bytes, 0, Math.min(16, bytes.byteLength)))
    if (sniffed !== null) {
      return { kind: 'answer', value: { kind: 'image', type: SNIFFED_TYPES[sniffed], bytes } }
    }
    if (bytes.byteLength > MAX_META_BYTES) return { kind: 'miss' }
    const text = new TextDecoder().decode(bytes)
    if (!looksLikeJson(res.headers.get('content-type') ?? '', text)) return { kind: 'miss' }
    try {
      JSON.parse(text)
    } catch {
      return { kind: 'miss' }
    }
    return { kind: 'answer', value: { kind: 'json', text } }
  })
}
