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
 * A6 — the deep-link fallback, read for the thing that decides whether a shared drop link cards
 * at all: the STATUS CODE the host answers a deep link with.
 *
 * Every URL a creator shares is a deep link (`/:chainId/:slug`, `…/edition/:id`, `…/token/:id`);
 * none of those paths exist as files in `dist/`. The host is Cloudflare Pages — the one static
 * host with a Functions runtime for `functions/[[path]].ts` — and its SPA fallback is a
 * convention about what the build does NOT contain. Verified 2026-12-14 against wrangler
 * 4.171.0's Pages emulator, which matches Cloudflare's own documentation of the edge:
 *
 *   * With no top-level `404.html`, Pages answers any path that is not a file with `index.html`
 *     under a 200. The scraper reads the card and it renders.
 *   * A top-level `404.html` DISABLES that: Pages serves it for every unmatched path under a
 *     404. A browser recovers, because it runs the JS; a scraper aborts on the 4xx before reading
 *     a tag. (This is also all GitHub Pages ever offered, and why a drop link on the old host
 *     carded nothing.)
 *   * A `_redirects` rule `/* /index.html 200` is refused as an infinite loop ("Infinite loop
 *     detected in this rule and has been ignored") and does nothing. It only looks like a
 *     fallback, and its presence hides the absence of the real one.
 *
 * So this guard asserts an ABSENCE: no top-level `404.html`, and no `_redirects` rewrite of the
 * shell. What it cannot see is which host the bytes land on; that is deployment config, and
 * `--live` (`findLiveCardFaults`) is the check for that.
 */
export type FallbackFinding = { reason: 'top-level-404' | 'shell-rewrite'; detail: string }

/** The catch-all rewrite to the app shell that Pages refuses as a loop. */
const SHELL_REWRITE = /^\s*\/\*\s+\/index\.html\s+\d{3}\s*$/

export function findFallbackFaults(emitted: {
  has404Html: boolean
  redirects: string | null
}): FallbackFinding[] {
  const faults: FallbackFinding[] = []
  if (emitted.has404Html) {
    faults.push({
      reason: 'top-level-404',
      detail:
        'a top-level 404.html was emitted — it switches off Pages’ SPA fallback, so every deep ' +
        'link answers 404 and no scraper cards it',
    })
  }
  const lines = (emitted.redirects ?? '').split('\n')
  if (lines.some((line) => SHELL_REWRITE.test(line))) {
    faults.push({
      reason: 'shell-rewrite',
      detail:
        '_redirects rewrites `/*` to /index.html — Pages refuses that rule as an infinite loop ' +
        'and ignores it, so it is not the fallback it looks like',
    })
  }
  return faults
}

/**
 * The live check (`check-share-card.ts --live <url>`): what a scraper actually got back for ONE
 * shared drop link, against what it gets for the site root. Pure: the runner does the two
 * fetches as a crawler and hands over the status and both tag maps.
 *
 * A per-route card has to differ from the site-wide one in the two things a preview shows — the
 * title and the picture — and has to be the large-image shape, because the work's art is what a
 * shared drop link exists to show. A card that carries the site mark and the site title under a
 * 200 is the fallthrough, not the feature, and this names it.
 */
export type LiveCardFinding = {
  reason: 'status' | 'tags' | 'url' | 'site-title' | 'site-image' | 'image-url' | 'card-shape'
  detail: string
}

function withoutTrailingSlash(value: string): string {
  return value.endsWith('/') ? value.slice(0, -1) : value
}

export function findLiveCardFaults(probe: {
  url: string
  status: number
  siteTags: Map<string, string>
  dropTags: Map<string, string>
}): LiveCardFinding[] {
  const faults: LiveCardFinding[] = []
  if (probe.status !== 200) {
    faults.push({
      reason: 'status',
      detail: `the host answered ${probe.status}, and a scraper reads no tag off a non-200`,
    })
  }
  for (const fault of findCardTagFaults(probe.dropTags)) {
    faults.push({ reason: 'tags', detail: `${fault.tag} is ${fault.reason}` })
  }
  const ogUrl = probe.dropTags.get('og:url') ?? ''
  if (withoutTrailingSlash(ogUrl) !== withoutTrailingSlash(probe.url)) {
    faults.push({ reason: 'url', detail: `og:url is ${ogUrl || '(empty)'}, not the link shared` })
  }
  const title = probe.dropTags.get('og:title') ?? ''
  if (title !== '' && title === probe.siteTags.get('og:title')) {
    faults.push({
      reason: 'site-title',
      detail: `og:title is the site-wide title (${title}) — the route was not carded`,
    })
  }
  const image = probe.dropTags.get('og:image') ?? ''
  if (image !== '' && image === probe.siteTags.get('og:image')) {
    faults.push({
      reason: 'site-image',
      detail: 'og:image is the site mark — the card carries no art of its own',
    })
  }
  if (image !== '' && !isAbsoluteUrl(image)) {
    faults.push({
      reason: 'image-url',
      detail: `og:image is not an absolute http(s) url: ${image}`,
    })
  }
  const shape = probe.dropTags.get('twitter:card') ?? ''
  if (shape !== 'summary_large_image') {
    faults.push({
      reason: 'card-shape',
      detail: `twitter:card is ${shape || '(empty)'}, not summary_large_image — the art is not shown large`,
    })
  }
  return faults
}
