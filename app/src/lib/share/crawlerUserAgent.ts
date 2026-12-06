/**
 * Whether a request's `User-Agent` names a known social-preview scraper or search crawler — the
 * gate `functions/[[path]].ts` checks before it reads the chain or an IPFS gateway at all.
 *
 * The per-drop card exists for exactly one audience: something that is going to read `og:`/
 * `twitter:` tags off the response, never render the SPA, and never wait out a slow one the way a
 * human with a browser tab open implicitly does. Routing every visitor through a chain read plus a
 * gateway fetch to serve that audience a better card means a real browser pays for it too, on
 * every cache-miss pageview (`functions/[[path]].ts`'s own `CACHE_CONTROL` note) — regardless of
 * how tight that path's own timeouts are tuned. Gating on the UA instead means a human visitor
 * never touches the slow path at all: they fall through to `context.next()`, the same static shell
 * this file predates, before any network call happens.
 *
 * Deliberately a substring allowlist, not a UA parser or a bot-detection library: the one job is
 * recognising the scrapers a share card is FOR. `KNOWN_CRAWLER_UA_SUBSTRINGS` names the major
 * social/search ones by their well-known UA tokens; `GENERIC_CRAWLER_UA_PATTERN` catches anything
 * else that is honest about being automated. Spoofing either is possible — this is a latency
 * optimization for an honest crawler, not an access control — but the IPFS/RPC timeouts added
 * alongside this file in `dropMetadata.ts`/`functions/[[path]].ts` still bound the worst case for
 * whoever reaches the slow path, spoofed UA or not.
 */
const KNOWN_CRAWLER_UA_SUBSTRINGS = [
  'twitterbot',
  'facebookexternalhit',
  'slackbot',
  'discordbot',
  'linkedinbot',
  'whatsapp',
  'telegrambot',
  'googlebot',
  'bingbot',
] as const

/** Catches anything else that names itself as automated — a generic fallback for the crawler
 * roster above, not a replacement for it (e.g. `facebookexternalhit`, `whatsapp` match neither
 * word). */
const GENERIC_CRAWLER_UA_PATTERN = /bot|crawler|spider/i

/** `true` for a known or self-declared crawler UA, `false` for an ordinary browser or a missing
 * header (no `User-Agent` is not evidence of a crawler — fail toward the fast path). */
export function isCrawlerUserAgent(userAgent: string | null | undefined): boolean {
  if (!userAgent) return false
  const lower = userAgent.toLowerCase()
  return (
    KNOWN_CRAWLER_UA_SUBSTRINGS.some((needle) => lower.includes(needle)) ||
    GENERIC_CRAWLER_UA_PATTERN.test(userAgent)
  )
}
