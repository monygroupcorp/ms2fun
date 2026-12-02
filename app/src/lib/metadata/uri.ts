/**
 * URI resolution for the backend-free metadata model (ADR-0004): every metadata pointer is an
 * on-chain URI; the content lives on IPFS / Arweave / inline data-URI. This resolves a pointer to a
 * fetchable URL and fetches+parses JSON.
 *
 * For ipfs:// the gateways are tried ONE AT A TIME, in health order, and rotation happens only on
 * failure. Public gateways meter by client IP, so asking all of them for the same bytes spends the
 * viewer's own quota once per gateway for every item they browse; a grid of a thousand items is the
 * difference between a thousand requests and several thousand. The gateway that answers becomes
 * last-known-good, so the next item starts there and costs one request.
 *
 * Pure TS (no React/wagmi) so NOEMA can reuse it; the deps are the pure, SSR-safe custom-gateway
 * store (W-A3/A4) and the gateway-health module that owns the ordering.
 */
import { parseGatewayShapedUri } from '../art/hostingLimits'
import { customGatewayStore } from '../storage/keys'
import { normaliseArtServiceBase } from './artServiceBase'
import {
  attemptTimeoutMs,
  classifyStatus,
  gatewayKey,
  isCooling,
  nextAvailableAt,
  noteFault,
  noteOutcome,
  noteRosterFault,
  noteRosterRecovered,
  orderGateways,
  parseRetryAfter,
  THROTTLE_BASE_MS,
  type AttemptOutcome,
} from './gatewayHealth'
import { isDocumentResponse, readCappedText } from './untrusted'
import { gatewayUrl, IPFS_GATEWAYS, type IpfsGateway } from './gateways'

// Re-exported so nothing that already imports these from './uri' has to move. `gateways.ts` is the
// dependency-free half, shared with the art service, which cannot import this file.
export { gatewayUrl, IPFS_GATEWAYS, isSubdomainSafeCid } from './gateways'
export type { GatewayForm, IpfsGateway } from './gateways'

/**
 * Copy shown beside the custom-gateway input: a gateway a user pastes sees every CID they browse.
 * For someone running their own node that is the point; for someone pasting a URL a stranger
 * recommended it is a surveillance channel they did not know they opened, so it is stated plainly
 * at the input rather than in a tooltip.
 */
export const CUSTOM_GATEWAY_PRIVACY_NOTICE =
  'A custom gateway sees every piece of art and metadata you load, along with your IP address. ' +
  'Only use a gateway you run or trust.'
/**
 * Per-gateway request timeout — a hung gateway is aborted and the next one is tried.
 *
 * Measured against a live public gateway serving real seed content: 6.2-7.6 s wall, against the
 * previous 8 s cap — close enough that a routine response classified as a timeout `fault` rather
 * than a slow success. Raised to give a genuinely-serving-but-slow gateway room to finish instead
 * of being penalised for it.
 */
const GATEWAY_TIMEOUT_MS = 12_000

/**
 * A gateway-shaped link (`https://<host>/ipfs/<cid>/<path>`) read as the content address it is.
 *
 * Hosted art is published under this shape, and so is a lot of art that was never hosted by us: a
 * creator pastes the link their pinning service showed them. Either way the CID is the real
 * identity and the host is only one place to get it. Read as an opaque URL, the pointer dies with
 * that host; read as `ipfs://<cid>/<path>`, it falls back to the roster like any other.
 *
 * The host is kept, as `lead`: it is the place the creator chose, and for hosted art the only place
 * the bytes exist until they move to IPFS. It is tried ahead of the public roster, health-tracked
 * like a gateway, so a host that has gone quiet cools and is skipped.
 */
function asIpfs(uri: string): { uri: string; lead: IpfsGateway | null } {
  const trimmed = uri.trim()
  const shaped = parseGatewayShapedUri(trimmed)
  if (shaped === null) return { uri: trimmed, lead: null }
  const base = trimmed.slice(0, trimmed.indexOf('/ipfs/') + '/ipfs/'.length)
  return {
    uri: `ipfs://${shaped.cid}${shaped.path}`,
    lead: { operator: 'origin', form: 'path', base },
  }
}

/** Resolve a metadata URI to a fetchable URL for a given gateway (used for ipfs:// fallback). */
export function resolveUri(uri: string, gatewayIndex = 0): string {
  const trimmed = uri.trim()
  if (trimmed.startsWith('ipfs://')) {
    const urls = ipfsUrls(ipfsPath(trimmed), IPFS_GATEWAYS)
    return urls[gatewayIndex % urls.length] ?? urls[0] ?? trimmed
  }
  if (trimmed.startsWith('ar://')) {
    return `https://arweave.net/${trimmed.slice('ar://'.length)}`
  }
  // data:, http(s):, and already-resolved URLs pass through.
  return trimmed
}

/**
 * EVERY fetchable URL for a pointer, in roster order and ignoring health. For ipfs:// this is every
 * gateway that can address the CID (custom override first, then the public set); ar:/http/data
 * resolve to a single URL. Callers use this to answer "is this pointer addressable at all" —
 * to actually spend a request, use {@link resolveCandidates}, which is health-ordered.
 */
export function resolveUriCandidates(uri: string): string[] {
  const { uri: trimmed, lead } = asIpfs(uri)
  if (trimmed.startsWith('ipfs://')) {
    return ipfsUrls(ipfsPath(trimmed), withLead(getIpfsGateways(), lead))
  }
  return [resolveUri(trimmed)]
}

/** True for pointers we can resolve/fetch; empty/garbage returns false (callers show a fallback). */
export function isResolvableUri(uri: string | undefined | null): uri is string {
  if (!uri) return false
  const t = uri.trim()
  return /^(ipfs:\/\/|ar:\/\/|https?:\/\/|data:)/.test(t)
}

/**
 * True for pointers whose bytes are fixed for all time, so a cached response can never go stale:
 *
 *  - `ipfs://` and `ar://` are content-addressed — the identifier IS a hash of the content, so
 *    different bytes are necessarily a different pointer.
 *  - `data:` carries its bytes inline; there is nothing to re-fetch.
 *
 * `http(s)://` is deliberately excluded: a server may serve different bytes tomorrow under the same
 * URL, so those pointers keep a finite staleTime and a normal revalidation cycle.
 */
export function isImmutableUri(uri: string | undefined | null): uri is string {
  if (!isResolvableUri(uri)) return false
  // A gateway-shaped https link is a CID and a path, so it is as fixed as the ipfs:// form.
  return /^(ipfs:\/\/|ar:\/\/|data:)/.test(asIpfs(uri).uri)
}

/**
 * Stable cache key for a pointer's CONTENT, independent of which gateway serves it: `ipfs://QmX`
 * and `ipfs://ipfs/QmX` are one entry. Non-ipfs pointers key on the trimmed pointer itself.
 */
export function contentKey(uri: string, width?: ArtWidth): string {
  // A gateway-shaped link and its ipfs:// form are the same content, so they share one entry.
  const trimmed = asIpfs(uri).uri
  const base = trimmed.startsWith('ipfs://') ? `ipfs://${ipfsPath(trimmed)}` : trimmed
  // A resized variant is DIFFERENT BYTES under the same CID, so it cannot share the pointer's key.
  // Without this suffix a grid that cached a 320 px thumbnail would serve that thumbnail to the
  // detail view asking the same pointer for full size, and the art would render blurry with
  // nothing in the network tab to explain why.
  return width === undefined ? base : `${base}@${width}`
}

/** ipfs://CID[/path] (and ipfs://ipfs/CID) → `CID[/path]`. */
function ipfsPath(uri: string): string {
  return uri
    .trim()
    .slice('ipfs://'.length)
    .replace(/^ipfs\//, '')
}

/** Every URL the given gateways can serve this path from, in order; unusable entries drop out. */
function ipfsUrls(path: string, gateways: readonly IpfsGateway[]): string[] {
  const urls: string[] = []
  for (const gateway of gateways) {
    const url = gatewayUrl(gateway, path)
    if (url) urls.push(url)
  }
  return urls
}

/**
 * Normalize a custom gateway base (any form) to end with `/ipfs/`. A user-supplied gateway is
 * treated as path form: an arbitrary host cannot be assumed to serve subdomain requests.
 */
export function normalizeGateway(base: string): string {
  const g = base.trim().replace(/\/+$/, '')
  return g.endsWith('/ipfs') ? `${g}/` : `${g}/ipfs/`
}

/**
 * The ordered gateway list to try for an ipfs:// pointer: a user's custom gateway (if set, via the
 * A3 store) first, then the public set. `customGateway` is injectable for testing; it defaults to
 * the persisted override (SSR-safe — returns null when unavailable).
 */
export function getIpfsGateways(
  customGateway: string | null = customGatewayStore.get(),
): IpfsGateway[] {
  const list = [...IPFS_GATEWAYS]
  if (customGateway && customGateway.trim()) {
    return [{ operator: 'custom', form: 'path', base: normalizeGateway(customGateway) }, ...list]
  }
  return list
}

/**
 * The roster with a pointer's own host placed after the viewer's custom gateway (their explicit
 * choice still comes first) and ahead of the public set.
 */
function withLead(gateways: IpfsGateway[], lead: IpfsGateway | null): IpfsGateway[] {
  if (lead === null) return gateways
  const rest = gateways.filter((g) => g.base !== lead.base)
  const custom = rest.filter((g) => g.operator === 'custom')
  return [...custom, lead, ...rest.filter((g) => g.operator !== 'custom')]
}

/**
 * The health-ordered URLs to try for a pointer, best-first, each tagged with the gateway identity
 * whose health it reports to.
 *
 * For ipfs://: the viewer's custom gateway (if set) first, then every public gateway that can
 * address this CID and is NOT in cooldown, most-recently-good first. A cooling gateway is DROPPED,
 * not appended — asking it anyway is what keeps a rate-limit window from clearing. An empty result
 * for an otherwise-addressable pointer therefore means "every gateway is cooling", which callers
 * must report as throttled rather than as missing content.
 *
 * ar:/http/data resolve to a single URL with no gateway identity — there is nothing to rotate to
 * and no shared bucket to protect.
 */
export function resolveCandidates(uri: string, width?: ArtWidth): UriCandidate[] {
  const { uri: trimmed, lead } = asIpfs(uri)
  if (!trimmed.startsWith('ipfs://')) return [{ url: resolveUri(trimmed), gatewayKey: null }]
  const path = ipfsPath(trimmed)
  const candidates: UriCandidate[] = []
  // The art service first when one is configured and a size was asked for: it answers from an edge
  // cache on our own quota, where a public gateway answers on the viewer's and meters them for it.
  if (width !== undefined) {
    const url = artServiceUrl(path, width)
    if (url) candidates.push({ url, gatewayKey: ART_SERVICE_KEY })
  }
  // Gateways stay underneath, and they serve the ORIGINAL rather than a variant. A viewer whose
  // art service is cold, over budget or gone therefore sees the right art at the wrong size, which
  // is a slower page and not a broken one.
  candidates.push(...rosterCandidates(path, lead))
  return candidates
}

/**
 * The public roster's candidates for a path, health-ordered, cooling entries dropped.
 *
 * A pointer's own host (`lead`, see {@link asIpfs}) is placed OUTSIDE the health ordering: ahead of
 * the public set while it is healthy, last while it is cooling. Ranked among them by latency it
 * would often lose to a fast public gateway, and for hosted art a public gateway has no copy — it
 * would spend its whole timeout looking before the one host that does is asked.
 */
function rosterCandidates(path: string, lead: IpfsGateway | null = null): UriCandidate[] {
  const candidates: UriCandidate[] = []
  const ordered = orderGateways(usableGateways(path))
  const withHost =
    lead === null || gatewayUrl(lead, path) === null
      ? ordered
      : isCooling(gatewayKey(lead))
        ? [...ordered, lead]
        : withLead(ordered, lead)
  for (const gateway of withHost) {
    const url = gatewayUrl(gateway, path)
    if (url) candidates.push({ url, gatewayKey: gatewayKey(gateway) })
  }
  return candidates
}

/**
 * Where to ask for a metadata DOCUMENT: the art service first when one is configured, then the same
 * public roster in the same health order.
 *
 * Separate from {@link resolveCandidates} because the two differ in the one way that matters — a
 * document has no width and no variants — and a shared function with a mode flag would read as
 * though it did. The service reports against {@link ART_SERVICE_KEY} here exactly as it does for
 * art, so one service that is down, over budget or switched off cools once and is skipped by both.
 */
export function resolveMetaCandidates(uri: string): UriCandidate[] {
  const { uri: trimmed, lead } = asIpfs(uri)
  if (!trimmed.startsWith('ipfs://')) return [{ url: resolveUri(trimmed), gatewayKey: null }]
  const path = ipfsPath(trimmed)
  const candidates: UriCandidate[] = []
  const url = metaServiceUrl(path)
  if (url) candidates.push({ url, gatewayKey: ART_SERVICE_KEY })
  candidates.push(...rosterCandidates(path, lead))
  return candidates
}

/**
 * The widths the art service may be asked for, smallest first.
 *
 * A LADDER RATHER THAN A FREE PARAMETER, and the reason is cost: every distinct (image, width) pair
 * is a separate transformation that is paid for once and stored forever. A component passing its
 * own measured pixel width would mint a new variant per viewport, which is an unbounded bill and a
 * cache that never hits. Callers ask for what they need and {@link snapArtWidth} rounds up to a rung.
 *
 *  - 320  — a grid card. What the collection wall actually needs.
 *  - 640  — a card on a dense desktop grid, and a phone at 2x.
 *  - 1024 — the detail view.
 *
 * Above the top rung the original is served untouched, so large art is never upscaled into a
 * variant that is bigger than the thing it came from.
 */
export const ART_WIDTHS = [320, 640, 1024] as const

/** One of {@link ART_WIDTHS}. */
export type ArtWidth = (typeof ART_WIDTHS)[number]

/** Round a wanted width UP to the nearest rung, so a variant is never smaller than asked for. */
export function snapArtWidth(wanted: number): ArtWidth {
  for (const rung of ART_WIDTHS) if (wanted <= rung) return rung
  return ART_WIDTHS[ART_WIDTHS.length - 1]!
}

/**
 * The CSS widths to hand `IpfsImage`'s `width` prop, named by the ROLE the art plays rather than by
 * a rung. A call site says what kind of thing it is rendering; the component multiplies by the
 * device pixel ratio and {@link snapArtWidth} picks the rung, so nothing here has to be exact and
 * no component needs to know the ladder.
 *
 * These are intentionally few. Every distinct rung a caller reaches is an object the cache stores
 * and the bill pays for once, so the vocabulary is three roles and not a measurement per component.
 *
 * Between two roles, pick the LARGER. Over-asking by one rung costs a bigger transfer; under-asking
 * puts visibly soft art on a launchpad whose whole subject is the art.
 */
export const ART_BOX = {
  /** A small chip: an avatar, a target logo, a tile in a dense strip. Boxes up to about 7rem. */
  thumb: 112,
  /** A card on a wall or a gallery grid — the `minmax(190px, 1fr)` shape the collection wall uses. */
  card: 224,
  /** The piece itself, shown to be looked at: a detail view, a hero cover, a profile banner. */
  full: 1024,
} as const

/** Health key for the art service, so it cools down and is skipped exactly like a gateway. */
export const ART_SERVICE_KEY = 'art-service'

/**
 * Base URL of the art delivery service, or null when none is configured.
 *
 * Read from the environment rather than written here on purpose: the hostname belongs to a
 * deployment, and `app/scripts/ipfs-dist/RUNBOOK.md` section 2 keeps deployment identifiers out of
 * this repository. UNSET IS A SUPPORTED STATE and is what every test and local build runs in — the
 * roster then behaves exactly as it did before this existed.
 */
function artServiceBase(): string | null {
  return normaliseArtServiceBase(import.meta.env.VITE_ART_SERVICE)
}

/**
 * Whether a deployment has an art service at all.
 *
 * Callers ask before they let a width reach a cache key. With no service every width resolves to the
 * same original off the same roster, so keying by width there would split one request per CID into
 * one per ROLE — a wall card and a detail view fetching identical bytes twice, which is the opposite
 * of what the art cache is for.
 */
export function artServiceConfigured(): boolean {
  return artServiceBase() !== null
}

/** The art service URL for a path at a width, or null when no service is configured. */
export function artServiceUrl(path: string, width: ArtWidth): string | null {
  const base = artServiceBase()
  return base === null ? null : `${base}/art/${path}?w=${width}`
}

/**
 * The service URL for a metadata document, or null when no service is configured.
 *
 * No width, because there are no variants of a JSON document — one path, one answer. It exists at
 * all because the JSON is the FIRST request a card makes and the one that names the art's CID: a
 * grid that took art from the service and metadata from a public gateway still spent one metered
 * third-party request per card, still before anything appeared on screen.
 */
export function metaServiceUrl(path: string): string | null {
  const base = artServiceBase()
  return base === null ? null : `${base}/meta/${path}`
}

/**
 * The service URL that warms a new collection's first grid, or null when no service is configured
 * or the base is not one the service can warm.
 *
 * The base is the collection's per-token base, which the contract composes as `<base><tokenId>`; the
 * service reads piece `n` at `<path>/<n>`, so only a base that ends in `/` maps onto that, and any
 * other shape is left alone rather than warmed at the wrong paths. `ipfs://` and gateway-shaped
 * bases (hosted uploads are published under the second) both reduce to the same IPFS path.
 */
export function warmServiceUrl(tokenBase: string): string | null {
  const base = artServiceBase()
  if (base === null) return null
  const trimmed = tokenBase.trim()
  if (!trimmed.endsWith('/')) return null
  const native = /^ipfs:\/\/(?:ipfs\/)?([A-Za-z0-9]{46,}(?:\/[^?#\s]*)?)$/.exec(trimmed)
  const shaped = parseGatewayShapedUri(trimmed)
  const path = native?.[1] ?? (shaped === null ? null : `${shaped.cid}${shaped.path}`)
  if (path === null) return null
  return `${base}/warm/${path.replace(/\/+$/, '')}`
}

/** One URL to try, and the gateway whose health an attempt at it reports to (null = not a gateway). */
export interface UriCandidate {
  url: string
  gatewayKey: string | null
}

/** Every gateway that can address this path at all, regardless of health. */
function usableGateways(path: string, lead: IpfsGateway | null = null): IpfsGateway[] {
  return withLead(getIpfsGateways(), lead).filter((gateway) => gatewayUrl(gateway, path) !== null)
}

/**
 * When a pointer is addressable but every gateway for it is cooling, the epoch ms at which the
 * first one can be asked again. 0 when at least one is askable now.
 */
export function retryAtFor(uri: string): number {
  const { uri: trimmed, lead } = asIpfs(uri)
  if (!trimmed.startsWith('ipfs://')) return 0
  return nextAvailableAt(usableGateways(ipfsPath(trimmed), lead))
}

/**
 * The outcome of a metadata fetch, with the REASON preserved.
 *
 * A rate limit, an absent CID and a dead network are three different situations that want three
 * different responses from the UI: wait and retry, fall back to on-chain fields, and try again
 * later respectively. Collapsing them into one empty value makes every one of those indistinguishable
 * by the time a component renders, so the reason is carried instead.
 */
export type MetadataResult<T> =
  /** The document was retrieved and parsed. */
  | { status: 'found'; data: T }
  /** The pointer is unusable, or a gateway answered that the content is not there. */
  | { status: 'not-found' }
  /** Gateways are refusing us. `retryAt` is epoch ms of the earliest retry (0 when unknown). */
  | { status: 'throttled'; retryAt: number }
  /** Nothing answered: network failure, timeouts, or misbehaving gateways. */
  | { status: 'offline' }

const NOT_FOUND: MetadataResult<never> = { status: 'not-found' }
const OFFLINE: MetadataResult<never> = { status: 'offline' }

/**
 * The document, or null for every non-success. For call sites whose behaviour on a miss is already
 * "fall back to on-chain fields" and which do not render a throttle state themselves — the throttle
 * notice is app-level and reads gateway health directly, so those call sites stay one line.
 */
export function jsonOrNull<T>(result: MetadataResult<T>): T | null {
  return result.status === 'found' ? result.data : null
}

/** What one attempt learned: how it ended, the parsed body if it succeeded, and any `Retry-After`. */
interface Attempt<T> {
  outcome: AttemptOutcome
  data?: T
  retryAfterMs: number | null
}

/**
 * Classify a response. Falls back to `ok` when a response exposes no numeric status, so a minimal
 * response object is still read as success/failure rather than as a parse accident.
 */
function classifyResponse(res: Response): AttemptOutcome {
  const status = typeof res.status === 'number' && res.status > 0 ? res.status : res.ok ? 200 : 0
  return classifyStatus(status)
}

function retryAfterOf(res: Response): number | null {
  try {
    return parseRetryAfter(res.headers.get('retry-after'))
  } catch {
    return null
  }
}

/** One gateway attempt with its own timeout-abort, linked to the caller's signal. */
async function fetchOne<T>(
  url: string,
  parentSignal: AbortSignal,
  budgetMs: number = GATEWAY_TIMEOUT_MS,
): Promise<Attempt<T>> {
  const ctrl = new AbortController()
  const onParent = () => ctrl.abort()
  parentSignal.addEventListener('abort', onParent, { once: true })
  const timer = setTimeout(() => ctrl.abort(), budgetMs)
  try {
    const res = await fetch(url, { signal: ctrl.signal })
    const outcome = classifyResponse(res)
    if (outcome !== 'ok') return { outcome, retryAfterMs: retryAfterOf(res) }
    // A gateway can answer 200 with an HTML challenge/error page instead of the CID's bytes.
    // That is this gateway failing, not the content being absent, so it demotes the gateway and
    // rotation continues rather than reporting the content as missing.
    if (isDocumentResponse(res)) return { outcome: 'fault', retryAfterMs: null }
    return { outcome: 'ok', data: JSON.parse(await readCappedText(res)) as T, retryAfterMs: null }
  } catch (err) {
    if (parentSignal.aborted) throw err
    // Network error, timeout, oversized body, or unparseable JSON — this gateway did not deliver.
    return { outcome: 'fault', retryAfterMs: null }
  } finally {
    clearTimeout(timer)
    parentSignal.removeEventListener('abort', onParent)
  }
}

/**
 * Fetch + JSON-parse a metadata URI, returning the reason on failure.
 *
 * ipfs:// walks the health-ordered gateway list one at a time and stops at the first that answers:
 * N items cost N requests, not N x roster. A gateway that refuses is parked (see `gatewayHealth`)
 * so later items skip it entirely instead of re-spending the viewer's quota against a closed door.
 * data:/http/ar resolve once. `signal` lets React Query cancel in-flight work; cancellation
 * propagates exactly as before.
 */
export async function fetchJson<T = unknown>(
  uri: string,
  signal?: AbortSignal,
): Promise<MetadataResult<T>> {
  if (!isResolvableUri(uri)) return NOT_FOUND
  const { uri: trimmed, lead } = asIpfs(uri)

  // Non-ipfs: a single resolve + fetch. No gateway roster, so nothing to rotate or to cool.
  if (!trimmed.startsWith('ipfs://')) {
    try {
      const res = await fetch(resolveUri(trimmed), signal ? { signal } : {})
      const outcome = classifyResponse(res)
      if (outcome === 'missing') return NOT_FOUND
      if (outcome === 'throttled') {
        return {
          status: 'throttled',
          retryAt: Date.now() + (retryAfterOf(res) ?? THROTTLE_BASE_MS),
        }
      }
      if (outcome !== 'ok') return OFFLINE
      if (isDocumentResponse(res)) return OFFLINE
      return { status: 'found', data: JSON.parse(await readCappedText(res)) as T }
    } catch (err) {
      if (signal?.aborted) throw err
      return OFFLINE
    }
  }

  // Already-cancelled callers shouldn't fire any requests.
  if (signal?.aborted) throw new DOMException('Aborted', 'AbortError')

  const path = ipfsPath(trimmed)
  const addressable = usableGateways(path, lead)
  if (addressable.length === 0) return NOT_FOUND
  const candidates = resolveMetaCandidates(uri)
  // Counted apart from the candidate list, which may hold the art service as well. With every
  // gateway cooling, the service is still worth asking — it answers on OUR quota, which is the whole
  // point of it — but a request that only ever reached the service says NOTHING about the roster.
  const rosterCandidateCount = candidates.filter((c) => c.gatewayKey !== ART_SERVICE_KEY).length
  if (candidates.length === 0) {
    // Every gateway that could serve this CID is in cooldown. Firing at them anyway is precisely
    // what keeps the window from clearing, so we report the state instead of spending the request.
    // A real cooldown is a throttle signal, not starvation — clear any fault streak.
    noteRosterRecovered()
    return { status: 'throttled', retryAt: nextAvailableAt(addressable) }
  }

  // Shared "stop" signal: fires when the caller aborts or when we are done.
  const stop = new AbortController()
  const onCallerAbort = () => stop.abort()
  signal?.addEventListener('abort', onCallerAbort, { once: true })

  let sawThrottle = false
  let sawMissing = false
  try {
    for (const candidate of candidates) {
      // A gateway on probation is given a short budget rather than the full one, so an endpoint
      // that accepts and then goes quiet stops costing every load the whole timeout.
      const budget = attemptTimeoutMs(candidate.gatewayKey, GATEWAY_TIMEOUT_MS)
      const started = Date.now()
      const attempt = await fetchOne<T>(candidate.url, stop.signal, budget)
      const elapsed = Date.now() - started
      if (candidate.gatewayKey) {
        if (attempt.outcome === 'fault' && elapsed >= budget * 0.9) {
          noteFault(candidate.gatewayKey, Date.now(), 'silent')
        } else {
          noteOutcome(
            candidate.gatewayKey,
            attempt.outcome,
            attempt.retryAfterMs,
            Date.now(),
            elapsed,
          )
        }
      }
      if (attempt.outcome === 'ok') {
        noteRosterRecovered()
        return { status: 'found', data: attempt.data as T }
      }
      if (attempt.outcome === 'throttled') sawThrottle = true
      else if (attempt.outcome === 'missing') sawMissing = true
    }
    // Every gateway tried faulted — no ok, no throttle, no missing anywhere in the roster. That is
    // the starvation signal `GatewayThrottleNotice` needs; anything else (a throttle or a missing
    // mixed in) means the roster is still answering, so the streak resets instead.
    //
    // ONLY WHEN A GATEWAY WAS ACTUALLY TRIED. With every gateway cooling and only the art service in
    // the list, a service failure would otherwise be filed as roster starvation and could raise a
    // banner telling the viewer that public gateways are slow when none of them was asked. The
    // streak is left exactly as it was: nothing was learned about the roster either way.
    if (rosterCandidateCount === 0) {
      // nothing observed about the roster
    } else if (!sawThrottle && !sawMissing) {
      noteRosterFault()
    } else {
      noteRosterRecovered()
    }
  } catch (err) {
    if (signal?.aborted) throw new DOMException('Aborted', 'AbortError')
    throw err
  } finally {
    stop.abort()
    signal?.removeEventListener('abort', onCallerAbort)
  }

  if (sawThrottle) return { status: 'throttled', retryAt: nextAvailableAt(addressable) }
  if (sawMissing) return NOT_FOUND
  // Some gateways may have been skipped as cooling; if so this is a throttle, not a dead network.
  const retryAt = candidates.length < addressable.length ? nextAvailableAt(addressable) : 0
  return retryAt > 0 ? { status: 'throttled', retryAt } : OFFLINE
}

/**
 * The CID used to prove a pasted gateway actually serves IPFS content: the canonical zero-byte
 * UnixFS file. It is the most widely pinned object on the network and costs nothing to transfer, so
 * a gateway that cannot serve it cannot serve anything. CIDv0 is fine here — a custom gateway is
 * always addressed in path form.
 */
export const GATEWAY_PROBE_CID = 'QmbFMke1KXqnYyBBWxB74N4c5SBnJMVAiMNRcGu6x1AwQH'

/** How long to wait for a pasted gateway to prove itself before calling it unusable. */
const PROBE_TIMEOUT_MS = 10_000

/** Outcome of validating a pasted gateway: the normalized base, or why it was rejected. */
export type GatewayProbeResult = { ok: true; base: string } | { ok: false; reason: string }

/**
 * Validate and probe a viewer-supplied gateway before it is saved.
 *
 * A typo'd gateway that is stored and silently fails is worse than no custom gateway at all: it
 * takes priority over the public set, so every subsequent load starts by failing. The shape is
 * checked first (an https/http URL), then the gateway is asked for a known-good CID and must answer
 * with content rather than a challenge document.
 */
export async function probeGateway(input: string): Promise<GatewayProbeResult> {
  const trimmed = input.trim()
  if (trimmed === '') return { ok: false, reason: 'Enter a gateway URL.' }
  let parsed: URL
  try {
    parsed = new URL(trimmed)
  } catch {
    return {
      ok: false,
      reason: 'That is not a URL. It should look like https://your-gateway.example.',
    }
  }
  if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
    return {
      ok: false,
      reason: 'A gateway URL must start with https:// (or http:// on a local node).',
    }
  }

  const base = normalizeGateway(trimmed)
  const ctrl = new AbortController()
  const timer = setTimeout(() => ctrl.abort(), PROBE_TIMEOUT_MS)
  try {
    const res = await fetch(`${base}${GATEWAY_PROBE_CID}`, { signal: ctrl.signal })
    const outcome = classifyResponse(res)
    if (outcome === 'throttled') {
      return { ok: false, reason: 'That gateway is rate-limiting this browser right now.' }
    }
    if (outcome !== 'ok') {
      return {
        ok: false,
        reason: 'That gateway did not serve a test CID, so it would not serve art.',
      }
    }
    if (isDocumentResponse(res)) {
      return { ok: false, reason: 'That URL answered with a web page instead of IPFS content.' }
    }
    return { ok: true, base }
  } catch {
    return { ok: false, reason: 'Could not reach that gateway. Check the URL and try again.' }
  } finally {
    clearTimeout(timer)
  }
}
