/**
 * Resolve a metadata/image pointer (`ipfs://`, `ar://`, `http(s)://`, `data:`) to a fetchable URL,
 * and fetch+parse a metadata JSON document — split out, DEPENDENCY-FREE OF BROWSER GLOBALS ON
 * PURPOSE, same reasoning as `lib/metadata/gateways.ts`'s split from `uri.ts` (and this repeats
 * that file's own warning: nothing reachable from here may import anything that needs a browser
 * global to TYPECHECK, not only at runtime). `uri.ts`'s `fetchJson` reaches `../storage/keys` for
 * gateway-health and custom-gateway state, and that module references `window`/`localStorage` —
 * guarded at runtime (SSR-safe), but TypeScript still needs those names to resolve at compile time,
 * which needs the `"dom"` lib. The Cloudflare Pages Function this serves
 * (`functions/[[path]].ts`) types against `@cloudflare/workers-types` instead, never `"dom"`: the
 * two declare incompatible globals (`fetch`, `Request`, `Response` chief among them), so nothing
 * reachable from here may need `"dom"`.
 *
 * A card-render request is also a COLD, ONE-SHOT invocation with no health memory worth keeping
 * between requests, so the policy here is simpler than `uri.ts`'s on purpose: every `ipfs://`
 * gateway in roster order, first response that is not a gateway error page wins, no ranking or
 * cooldown bookkeeping to carry.
 *
 * Every attempt carries its own short timeout (`GATEWAY_FETCH_TIMEOUT_MS`), via `AbortController`
 * rather than relying on a caller-supplied `fetch` having one of its own: a request's own CPU/wall
 * budget is the expensive resource here (`functions/[[path]].ts` runs this once per cache-miss
 * pageview), and a single slow or hung gateway must not be able to consume a large slice of it —
 * roster order already means "try the next one on failure", and a hang is a failure.
 */
import { gatewayUrl, IPFS_GATEWAYS, type IpfsGateway } from '../metadata/gateways'
import { parseCollection, type CollectionMetadata } from '../metadata/schemas'
import { isDocumentResponse, MAX_RESPONSE_BYTES, readCappedText } from '../metadata/untrusted'

/** How long one gateway candidate gets to answer before this moves on to the next. Short on
 * purpose: this is not the only candidate, and a gateway roster is useless if a single hung one
 * can eat the whole request. */
export const GATEWAY_FETCH_TIMEOUT_MS = 5_000

/** `fetchImpl(url)` with a hard deadline: abort and let the caller's `catch` move on to the next
 * candidate rather than wait out whatever the gateway (or a caller-supplied `fetch` with no
 * timeout of its own) feels like taking. */
async function fetchWithTimeout(
  fetchImpl: typeof fetch,
  url: string,
  timeoutMs: number,
): Promise<Response> {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)
  try {
    return await fetchImpl(url, { signal: controller.signal })
  } finally {
    clearTimeout(timer)
  }
}

/** `ipfs://<cid>/<path>` and `ipfs://ipfs/<cid>/<path>` both mean `<cid>/<path>` — mirrors the
 * private helper of the same name in `uri.ts`; not imported, for the reason in the file doc above. */
function ipfsPath(uri: string): string {
  return uri
    .trim()
    .slice('ipfs://'.length)
    .replace(/^ipfs\//, '')
}

function ipfsUrls(path: string, gateways: readonly IpfsGateway[] = IPFS_GATEWAYS): string[] {
  const urls: string[] = []
  for (const gateway of gateways) {
    const url = gatewayUrl(gateway, path)
    if (url) urls.push(url)
  }
  return urls
}

/** Every fetchable URL this pointer could resolve to, in try-order. Empty for an unresolvable one. */
export function metadataUrlCandidates(uri: string): string[] {
  const trimmed = uri.trim()
  if (trimmed.startsWith('ipfs://')) return ipfsUrls(ipfsPath(trimmed))
  if (trimmed.startsWith('ar://')) return [`https://arweave.net/${trimmed.slice('ar://'.length)}`]
  if (/^(https?:\/\/|data:)/.test(trimmed)) return [trimmed]
  return []
}

/** The first candidate — what an `<img>`/`og:image` tag can point at directly. `null` for an
 * unresolvable pointer (callers fall back to no image rather than a broken one). */
export function resolveMetadataImageUrl(uri: string | undefined): string | null {
  if (!uri) return null
  return metadataUrlCandidates(uri)[0] ?? null
}

/**
 * The text a `data:` URI carries, decoded in place — or `null` for a URI that is not one, or that
 * does not decode. A collection's metadata may be the JSON itself, URL-encoded into the pointer
 * (the mainnet showcase collection is stored that way), rather than a file somewhere to fetch.
 * A browser's `fetch` answers a `data:` URL from its own bytes, but the Workers runtime that runs
 * `functions/[[path]].ts` refuses to fetch anything that is not http(s), so decoding here is the
 * only way that card ever carries its art. Payloads over `maxBytes` are refused like an oversized
 * response, for the same reason `readCappedText` caps one.
 */
export function decodeDataUri(uri: string, maxBytes: number = MAX_RESPONSE_BYTES): string | null {
  const match = /^data:([^,]*),([\s\S]*)$/.exec(uri.trim())
  if (!match) return null
  const [, header = '', payload = ''] = match
  if (payload.length > maxBytes) return null
  try {
    if (/;base64$/i.test(header)) {
      const bytes = Uint8Array.from(atob(payload), (c) => c.charCodeAt(0))
      return new TextDecoder().decode(bytes)
    }
    return decodeURIComponent(payload)
  } catch {
    return null
  }
}

/**
 * Fetch and parse a metadata JSON pointer, trying each candidate URL in order and stopping at the
 * first that answers with something other than a gateway's own HTML challenge/error page. `null`
 * when every candidate failed, or the pointer had none. A `data:` pointer is decoded in place and
 * never fetched (see `decodeDataUri`).
 */
export async function fetchDropMetadata(
  uri: string | undefined,
  fetchImpl: typeof fetch = fetch,
  timeoutMs: number = GATEWAY_FETCH_TIMEOUT_MS,
): Promise<CollectionMetadata | null> {
  if (!uri) return null
  if (uri.trim().startsWith('data:')) {
    const text = decodeDataUri(uri)
    if (text === null) return null
    try {
      return parseCollection(JSON.parse(text))
    } catch {
      return null
    }
  }
  for (const url of metadataUrlCandidates(uri)) {
    try {
      const res = await fetchWithTimeout(fetchImpl, url, timeoutMs)
      if (!res.ok || isDocumentResponse(res)) continue
      const text = await readCappedText(res, MAX_RESPONSE_BYTES)
      return parseCollection(JSON.parse(text))
    } catch {
      // This candidate failed outright (network error, size cap, bad JSON, or the timeout above
      // firing) — try the next one.
    }
  }
  return null
}
