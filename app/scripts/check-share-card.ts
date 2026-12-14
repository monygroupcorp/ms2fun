/**
 * G5c — share-card emission guard. Runs as the last step of `pnpm build`, so `app-ci`'s existing
 * build gate covers it with no new CI step, exactly as the precache guard beside it does.
 *
 * Several separate changes built the share card — the tags, the SPA fallback, the payload — and
 * nothing asserted a line of it. Each of these
 * is a silently green CI run and a card nobody can render: the icon renamed, a plugin reordered so
 * `404.html` stops matching `index.html`, `_redirects` deleted, a tag dropped, or the pending
 * origin substitution landing on two of its three sites.
 *
 * It reads the *emitted* `dist/`, never the source, and it knows no title or description —
 * structure and resolvability only. With `--pinned` it checks the IPFS build in `dist/ipfs/`
 * instead, closing `pnpm build:ipfs`, and adds one content rule: the card's origin must be one of
 * the names a release points at (`RELEASE_ORIGINS`), since a pinned card naming any other host
 * points its image at bytes that host does not serve.
 *
 * A8 is the one other content check, and a narrow one: it exercises `substituteCardTags` (what
 * `functions/[[path]].ts` calls to turn this same emitted shell into a per-drop card at request
 * time) with a SAMPLE title/description/creator/image — arbitrary placeholder content, asserted
 * only for shape (every required tag still present, an image tag still absolute), never for
 * wording. A decision about what a real drop's card says still never has to edit this file.
 *
 * `--live <url>` is the other mode, and it reads no `dist/` at all: it fetches ONE shared drop
 * link from a deployment as a crawler, and the site root beside it, and asserts that the answer
 * is a per-route card (`findLiveCardFaults`) — a 200, the drop's own title and art, the
 * large-image shape — rather than the site-wide card falling through under a 200. It is the
 * check for the thing the build cannot see, which host the bytes landed on, and it is run by
 * hand against `pnpm pages:dev` or the live host, never by `pnpm build`, because it needs a
 * server, a chain and a gateway to answer.
 */
import { readFileSync, statSync } from 'node:fs'
import { join, resolve } from 'node:path'
import {
  REQUIRED_CARD_TAGS,
  distPathOf,
  extractMetaTags,
  findCardTagFaults,
  findFallbackFaults,
  findLiveCardFaults,
  findOriginSplit,
  findUnservedOrigin,
  isAbsoluteUrl,
  originOf,
  readPngDimensions,
  substituteCardTags,
} from '../src/lib/share/card'
import { buildDropCardOverrides, parseDropRoute } from '../src/lib/share/dropCard'
import { RELEASE_ORIGINS } from './ipfs-dist/verify-release'

/** What a scraper identifies itself as — `isCrawlerUserAgent` admits it, a browser string is
 * passed straight through to the shell, which is exactly what this probe must not measure. */
const CRAWLER_PROBE_USER_AGENT = 'Twitterbot/1.0'

const liveFlag = process.argv.indexOf('--live')
if (liveFlag !== -1) {
  const rawUrl = process.argv[liveFlag + 1]
  if (rawUrl === undefined || !/^https?:\/\//.test(rawUrl)) {
    console.error(
      'share-card guard: --live needs a shared drop link, e.g. --live https://ms2.fun/1/cheeseworld',
    )
    process.exit(2)
  }
  const url = new URL(rawUrl)
  if (parseDropRoute(url.pathname) === null) {
    console.error(
      `share-card guard: ${url.pathname} is not a drop route (/:chainId/:slug[/edition|token/:id])`,
    )
    process.exit(2)
  }
  const headers = { 'user-agent': CRAWLER_PROBE_USER_AGENT }
  const [siteRes, dropRes] = await Promise.all([
    fetch(new URL('/', url), { headers }),
    fetch(url, { headers }),
  ])
  const liveFaults = findLiveCardFaults({
    url: url.toString(),
    status: dropRes.status,
    siteTags: extractMetaTags(await siteRes.text()),
    dropTags: extractMetaTags(await dropRes.text()),
  })
  if (liveFaults.length > 0) {
    for (const fault of liveFaults) console.error(`share-card guard: live: ${fault.detail}`)
    console.error(`share-card guard: FAILED — ${url} does not card as its own drop for a scraper.`)
    process.exit(1)
  }
  console.log(
    `share-card guard: OK — ${url} cards as its own drop for a scraper ` +
      `(status ${dropRes.status}, title and art differ from the site root, summary_large_image)`,
  )
  process.exit(0)
}

const pinned = process.argv.includes('--pinned')
const distDir = resolve(import.meta.dirname, '..', ...(pinned ? ['dist', 'ipfs'] : ['dist']))
const failures: string[] = []

function read(path: string): string | null {
  try {
    return readFileSync(join(distDir, path), 'utf8')
  } catch {
    return null
  }
}

function exists(path: string): boolean {
  try {
    statSync(join(distDir, path))
    return true
  } catch {
    return false
  }
}

const indexHtml = read('index.html')
if (indexHtml === null) {
  console.error(`share-card guard: no index.html at ${distDir} — did the build emit one?`)
  process.exit(1)
}

const tags = extractMetaTags(indexHtml)

// A1 — every card tag present by name, and none present-but-empty.
for (const fault of findCardTagFaults(tags)) {
  failures.push(`${fault.tag} is ${fault.reason}`)
}

const ogImage = tags.get('og:image') ?? ''
const twitterImage = tags.get('twitter:image') ?? ''

// A5 — an og:image a scraper can fetch has to be absolute.
for (const [tag, value] of [
  ['og:image', ogImage],
  ['twitter:image', twitterImage],
] as const) {
  if (value !== '' && !isAbsoluteUrl(value)) {
    failures.push(`${tag} is not an absolute http(s) url: ${value}`)
  }
}

// A4 — og:url, og:image and twitter:image must share one origin.
const split = findOriginSplit(tags)
if (split !== null) {
  failures.push(
    `og:url / og:image / twitter:image are on different origins: ${split.join(' | ')} — ` +
      'a card with a working title and a picture nobody can fetch',
  )
}

// A7 — a pinned card names a host that serves the pin.
if (pinned) {
  const unserved = findUnservedOrigin(tags, RELEASE_ORIGINS)
  if (unserved !== null) {
    failures.push(
      `the pinned card's origin is ${unserved}, which does not serve the pin ` +
        `(served at ${RELEASE_ORIGINS.join(', ')}) — set VITE_PUBLIC_ORIGIN to one of those`,
    )
  }
}

// A2 — the image tags resolve to a file that exists in dist/.
let resolvedImage: string | null = null
for (const [tag, value] of [
  ['og:image', ogImage],
  ['twitter:image', twitterImage],
] as const) {
  const path = distPathOf(value)
  if (path === null) continue
  try {
    statSync(join(distDir, path))
    if (tag === 'og:image') resolvedImage = path
  } catch {
    failures.push(`${tag} points at ${path}, which the build did not emit`)
  }
}

// A3 — declared dimensions match the actual PNG.
let dimensions: { width: number; height: number } | null = null
if (resolvedImage !== null) {
  dimensions = readPngDimensions(new Uint8Array(readFileSync(join(distDir, resolvedImage))))
  if (dimensions !== null) {
    const declared = {
      width: Number(tags.get('og:image:width')),
      height: Number(tags.get('og:image:height')),
    }
    if (declared.width !== dimensions.width || declared.height !== dimensions.height) {
      failures.push(
        `og:image:width/height declare ${declared.width}x${declared.height} but ${resolvedImage} ` +
          `is ${dimensions.width}x${dimensions.height}`,
      )
    }
  }
}

// A6 — the deep-link fallback is an ABSENCE on Cloudflare Pages: a top-level 404.html switches
// the shell fallback off (every deep link then answers 404, which no scraper cards), and the
// `/* /index.html 200` rewrite is refused as a loop. See `findFallbackFaults` for the record.
for (const fault of findFallbackFaults({
  has404Html: exists('404.html'),
  redirects: read('_redirects'),
})) {
  failures.push(fault.detail)
}

// A8 — the per-drop card (`functions/[[path]].ts`): prove that
// `substituteCardTags`, applied to THIS build's own emitted shell with a representative resolved
// drop, still yields a well-formed card — A1 (every required tag present and non-empty) and A5 (an
// image tag has to be absolute) — rather than asserting that only indirectly, through
// `dropCard.test.ts`'s unit tests against a synthetic shell. The Function cannot be run here (it
// needs a live chain and an IPFS gateway, which would make `pnpm build` flaky and
// network-dependent); this instead proves the one piece of it that is deterministic and that a
// change to `index.html`'s markup could silently break — whether its own substitution logic still
// produces a card off the real, emitted document.
//
// A4 (one shared origin across `og:url`/`og:image`/`twitter:image`) deliberately does NOT apply
// here: a drop's art is real IPFS-gateway content, off ms2.fun's own origin BY DESIGN, not a
// substitution defect — so only `og:url` (built from the site's own origin, never the image's) is
// checked against it, via A8's og:url check below.
const siteOrigin = originOf(tags.get('og:url') ?? '')
if (siteOrigin === null) {
  failures.push('per-drop card: could not read an origin off og:url to build a sample drop card')
} else {
  const dropPath = '/11155111/example-drop'
  const dropTags = extractMetaTags(
    substituteCardTags(
      indexHtml,
      buildDropCardOverrides({
        origin: siteOrigin,
        pathname: dropPath,
        title: 'Example drop',
        description: 'a piece from the showcase',
        creator: '0xAbCd…1234',
        imageUrl: 'https://gateway.pinata.cloud/ipfs/QmExample/image.png',
      }),
    ),
  )
  for (const fault of findCardTagFaults(dropTags)) {
    failures.push(`per-drop card: ${fault.tag} is ${fault.reason}`)
  }
  for (const tag of ['og:image', 'twitter:image'] as const) {
    const value = dropTags.get(tag) ?? ''
    if (value !== '' && !isAbsoluteUrl(value)) {
      failures.push(`per-drop card: ${tag} is not an absolute http(s) url: ${value}`)
    }
  }
  // og:url still names the SITE's origin (the thing a substitution bug could break),
  // joined to the drop's own path.
  const dropUrl = dropTags.get('og:url') ?? ''
  if (dropUrl !== `${siteOrigin}${dropPath}`) {
    failures.push(`per-drop card: og:url is ${dropUrl}, not ${siteOrigin}${dropPath}`)
  }
}

if (failures.length > 0) {
  for (const failure of failures) console.error(`share-card guard: ${failure}`)
  console.error(
    'share-card guard: FAILED — the emitted build does not carry a card a scraper can render.',
  )
  process.exit(1)
}

const shape =
  dimensions === null
    ? 'dimensions not checked (not a PNG)'
    : `${dimensions.width}x${dimensions.height}`
console.log(
  `share-card guard: OK — ${REQUIRED_CARD_TAGS.length} card tags, image ${resolvedImage} (${shape}), ` +
    `one origin${pinned ? ' that serves the pin' : ''}, no top-level 404.html and no shell ` +
    'rewrite to switch off the Pages fallback, a sample per-drop substitution still cards',
)
