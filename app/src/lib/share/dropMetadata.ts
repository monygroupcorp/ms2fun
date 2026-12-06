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
 */
import { gatewayUrl, IPFS_GATEWAYS, type IpfsGateway } from '../metadata/gateways'
import { parseCollection, type CollectionMetadata } from '../metadata/schemas'
import { isDocumentResponse, MAX_RESPONSE_BYTES, readCappedText } from '../metadata/untrusted'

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
 * Fetch and parse a metadata JSON pointer, trying each candidate URL in order and stopping at the
 * first that answers with something other than a gateway's own HTML challenge/error page. `null`
 * when every candidate failed, or the pointer had none.
 */
export async function fetchDropMetadata(
  uri: string | undefined,
  fetchImpl: typeof fetch = fetch,
): Promise<CollectionMetadata | null> {
  if (!uri) return null
  for (const url of metadataUrlCandidates(uri)) {
    try {
      const res = await fetchImpl(url)
      if (!res.ok || isDocumentResponse(res)) continue
      const text = await readCappedText(res, MAX_RESPONSE_BYTES)
      return parseCollection(JSON.parse(text))
    } catch {
      // This candidate failed outright (network error, size cap, bad JSON) — try the next one.
    }
  }
  return null
}
