/**
 * Share-card assertions, as pure functions over emitted build output.
 *
 * The runner (`scripts/check-share-card.ts`) does the filesystem reads; everything that decides
 * pass or fail lives here so it is covered by vitest rather than only by a build that happened to
 * be run. Nothing here knows an origin string, a title or a description — the guard asserts
 * structure and resolvability, and where an origin matters (A7) the runner passes the set it
 * accepts, so a later decision about the origin never has to edit this file.
 */

/** The card tags a scraper reads. Declared by name so a missing one is named, not counted. */
export const REQUIRED_CARD_TAGS = [
  'og:type',
  'og:site_name',
  'og:title',
  'og:description',
  'og:url',
  'og:image',
  'og:image:width',
  'og:image:height',
  'og:image:alt',
  'twitter:card',
  'twitter:title',
  'twitter:description',
  'twitter:image',
] as const

export type CardTag = (typeof REQUIRED_CARD_TAGS)[number]

/**
 * Extract `<meta property="…">` / `<meta name="…">` content by key from emitted HTML.
 *
 * Deliberately attribute-order agnostic: the build's HTML minifier is free to reorder them, and a
 * guard that only matches one order goes red for a formatting change.
 */
export function extractMetaTags(html: string): Map<string, string> {
  const found = new Map<string, string>()
  for (const tag of html.match(/<meta\b[^>]*>/gi) ?? []) {
    const key = /\b(?:property|name)\s*=\s*"([^"]*)"/i.exec(tag)?.[1]
    if (key === undefined) continue
    const content = /\bcontent\s*=\s*"([^"]*)"/i.exec(tag)?.[1]
    found.set(key, content ?? '')
  }
  return found
}

/** Escape a value for safe embedding inside a double-quoted HTML attribute. */
function escapeHtmlAttr(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/"/g, '&quot;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
}

/**
 * Overwrite the `content` of named `<meta>` tags in emitted HTML, leaving every other tag (and
 * every other attribute of the ones touched) untouched — used by `functions/[[path]].ts` to turn
 * the site-wide shell into a per-drop card at request time, without re-emitting the whole
 * `<head>`.
 *
 * A key with no matching tag in `html` is a no-op: callers only ever pass tags
 * `REQUIRED_CARD_TAGS` already lists, and `findCardTagFaults` is what catches one going missing.
 *
 * Values are escaped before they land in the attribute — `title`/`description`/`creator` here are
 * author-chosen on-chain strings, not ours, so an unescaped `"` would close the attribute early and
 * let the rest of the string (a creator's own collection name) write into the markup.
 */
export function substituteCardTags(
  html: string,
  overrides: Partial<Record<CardTag, string>>,
): string {
  let out = html
  for (const [tag, value] of Object.entries(overrides)) {
    if (value === undefined) continue
    const metaTag = new RegExp(`<meta\\b[^>]*\\b(?:property|name)\\s*=\\s*"${tag}"[^>]*>`, 'i')
    out = out.replace(metaTag, (match) =>
      match.replace(/\bcontent\s*=\s*"[^"]*"/i, `content="${escapeHtmlAttr(value)}"`),
    )
  }
  return out
}

export type CardFinding = { tag: string; reason: 'missing' | 'empty' }

/** A1 — every declared tag present, and none of them present-but-empty. */
export function findCardTagFaults(tags: Map<string, string>): CardFinding[] {
  return REQUIRED_CARD_TAGS.flatMap((tag): CardFinding[] => {
    const content = tags.get(tag)
    if (content === undefined) return [{ tag, reason: 'missing' }]
    if (content.trim() === '') return [{ tag, reason: 'empty' }]
    return []
  })
}

/** A5 — an `og:image` a scraper can fetch has to be absolute. */
export function isAbsoluteUrl(value: string): boolean {
  try {
    const url = new URL(value)
    return url.protocol === 'http:' || url.protocol === 'https:'
  } catch {
    return false
  }
}

/** A4 — scheme + host + port, the thing that must agree across the three URL tags. */
export function originOf(value: string): string | null {
  try {
    return new URL(value).origin
  } catch {
    return null
  }
}

/**
 * A4 — `og:url`, `og:image` and `twitter:image` must share one origin.
 *
 * This is what makes the three-site origin substitution safe: a substitution that
 * misses one site leaves a working title beside a picture nobody can fetch.
 */
export function findOriginSplit(tags: Map<string, string>): string[] | null {
  const keys = ['og:url', 'og:image', 'twitter:image'] as const
  const origins = keys.map((key) => originOf(tags.get(key) ?? ''))
  if (origins.some((origin) => origin === null))
    return origins.map((origin) => origin ?? 'unparseable')
  return new Set(origins).size === 1 ? null : (origins as string[])
}

/** The path an emitted-file lookup should use for an absolute asset URL. Leading slash stripped. */
export function distPathOf(value: string): string | null {
  try {
    return decodeURIComponent(new URL(value).pathname).replace(/^\/+/, '')
  } catch {
    return null
  }
}

/**
 * A3 — read width/height out of a PNG's IHDR chunk.
 *
 * Returns null for anything that is not a PNG, so a future SVG or WebP card image degrades to
 * "dimensions not checked" rather than to a false red.
 */
export function readPngDimensions(bytes: Uint8Array): { width: number; height: number } | null {
  const signature = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
  if (bytes.length < 24) return null
  if (signature.some((byte, index) => bytes[index] !== byte)) return null
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  // IHDR is required to be the first chunk: 8-byte signature, 4-byte length, 4-byte type, then data.
  if (String.fromCharCode(...bytes.slice(12, 16)) !== 'IHDR') return null
  return { width: view.getUint32(16), height: view.getUint32(20) }
}

/**
 * A7 — a card's origin must be one of the hosts that serve the build carrying it.
 *
 * The rest of this module knows no origin, and stays that way; the runner passes the set it knows
 * serves the build. Without this, a card can be internally consistent and still name a host that
 * forwards elsewhere, which is how the pinned card came to point its image at a host answering 404.
 * Returns the offending origin, or null when the card's origin is served.
 */
export function findUnservedOrigin(
  tags: Map<string, string>,
  servedOrigins: readonly string[],
): string | null {
  const origin = originOf(tags.get('og:url') ?? '')
  if (origin === null) return 'unparseable'
  const served = new Set(servedOrigins.map((value) => originOf(value)))
  return served.has(origin) ? null : origin
}

/**
 * A6 — the deep-link fallback, read for the thing that actually decides whether a shared drop link
 * cards at all: the STATUS CODE the host answers a deep link with.
 *
 * Every URL a creator shares is a deep link (`/:chainId/:slug`, `…/edition/:id`, `…/token/:id`);
 * none of those paths exist as files in `dist/`. Two conventions in the emitted build address
 * that, and only one of them produces a card:
 *
 *   * `_redirects` (`/* /index.html 200`) is a REWRITE. The host answers the deep link with the
 *     app shell under a 200, the scraper reads the card, and the card renders. It is a
 *     Netlify/Cloudflare Pages convention.
 *   * `404.html` is a FALLBACK BODY under a 404 status. A browser recovers from it, because it
 *     runs the JS. A scraper does not: a 4xx aborts card generation before any tag is read, and
 *     Twitterbot runs no JS, so the tags in that document are never used.
 *
 * GitHub Pages — the host `CNAME` names and `.github/workflows/deploy.yml` publishes to — supports
 * only the second. Verified live 2026-09-21: `https://ms2.fun/1/somecollection` answers
 * `HTTP/2 404` with `server: GitHub.com`, serving a body that carries ten card tags that no
 * scraper will read. So the emitted `_redirects` is a statement of INTENT about the host, and this
 * function is what keeps that intent legible: the rule has to name a 200, because a rewrite to
 * anything else is the 404.html story again with extra steps.
 *
 * What this cannot see is which host the bytes land on. That is deployment config, not build
 * output, and it is the substance of the per-drop-card shape decision rather than a guard's call.
 */
export type FallbackFinding = { reason: 'missing' | 'empty' | 'no-200-rewrite'; detail: string }

/** Matches a catch-all rewrite to the app shell under a 200 — the only rule that cards. */
const SHELL_REWRITE_200 = /^\s*\/\*\s+\/index\.html\s+200\s*$/

export function findFallbackFaults(redirects: string | null): FallbackFinding[] {
  if (redirects === null) return [{ reason: 'missing', detail: '_redirects was not emitted' }]
  const lines = redirects.split('\n').filter((line) => line.trim() !== '')
  if (lines.length === 0) return [{ reason: 'empty', detail: '_redirects is empty' }]
  if (lines.some((line) => SHELL_REWRITE_200.test(line))) return []
  return [
    {
      reason: 'no-200-rewrite',
      detail:
        '_redirects declares no `/* /index.html 200` rule, so a host that reads it still answers ' +
        'a shared drop link with a status no scraper cards',
    },
  ]
}
