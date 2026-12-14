import { describe, expect, it } from 'vitest'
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
} from './card'

function html(tags: Record<string, string>): string {
  const metas = Object.entries(tags)
    .map(([key, content]) =>
      key.startsWith('twitter:')
        ? `<meta name="${key}" content="${content}" />`
        : `<meta property="${key}" content="${content}" />`,
    )
    .join('\n')
  return `<!doctype html><html><head>${metas}</head><body></body></html>`
}

const wholeCard: Record<string, string> = Object.fromEntries(
  REQUIRED_CARD_TAGS.map((tag) => {
    if (tag === 'og:image' || tag === 'twitter:image')
      return [tag, 'https://example.test/icon-512.png']
    if (tag === 'og:url') return [tag, 'https://example.test']
    if (tag === 'og:image:width' || tag === 'og:image:height') return [tag, '512']
    return [tag, 'value']
  }),
)

describe('extractMetaTags', () => {
  it('reads both property= and name= keyed tags', () => {
    const tags = extractMetaTags(html({ 'og:title': 'a', 'twitter:card': 'summary' }))
    expect(tags.get('og:title')).toBe('a')
    expect(tags.get('twitter:card')).toBe('summary')
  })

  it('is attribute-order agnostic, so a minifier reordering does not go red', () => {
    const tags = extractMetaTags('<meta content="summary" property="og:type">')
    expect(tags.get('og:type')).toBe('summary')
  })

  it('records a content-less tag as empty rather than dropping it', () => {
    expect(extractMetaTags('<meta property="og:url" />').get('og:url')).toBe('')
  })
})

describe('findCardTagFaults', () => {
  it('passes a whole card', () => {
    expect(findCardTagFaults(extractMetaTags(html(wholeCard)))).toEqual([])
  })

  it('names a missing tag rather than counting', () => {
    const rest = Object.fromEntries(Object.entries(wholeCard).filter(([tag]) => tag !== 'og:image'))
    expect(findCardTagFaults(extractMetaTags(html(rest)))).toEqual([
      { tag: 'og:image', reason: 'missing' },
    ])
  })

  it('fails an empty content — the %VITE_PUBLIC_ORIGIN% failure mode', () => {
    expect(findCardTagFaults(extractMetaTags(html({ ...wholeCard, 'og:url': '' })))).toEqual([
      { tag: 'og:url', reason: 'empty' },
    ])
  })

  it('fails whitespace-only content too', () => {
    expect(findCardTagFaults(extractMetaTags(html({ ...wholeCard, 'og:title': '   ' })))).toEqual([
      { tag: 'og:title', reason: 'empty' },
    ])
  })
})

describe('isAbsoluteUrl', () => {
  it.each([
    ['https://example.test/icon-512.png', true],
    ['http://example.test/icon-512.png', true],
    ['/icon-512.png', false],
    ['icon-512.png', false],
    ['//example.test/icon-512.png', false],
  ])('%s → %s', (value, expected) => {
    expect(isAbsoluteUrl(value)).toBe(expected)
  })
})

describe('findOriginSplit', () => {
  it('passes when all three share an origin', () => {
    expect(findOriginSplit(extractMetaTags(html(wholeCard)))).toBeNull()
  })

  it('catches a partial origin substitution that misses one site', () => {
    const split = findOriginSplit(
      extractMetaTags(html({ ...wholeCard, 'og:image': 'https://other.test/icon-512.png' })),
    )
    expect(split).toEqual(['https://example.test', 'https://other.test', 'https://example.test'])
  })

  it('treats a relative url as a split rather than as agreement', () => {
    expect(
      findOriginSplit(extractMetaTags(html({ ...wholeCard, 'twitter:image': '/icon-512.png' }))),
    ).toContain('unparseable')
  })

  it('distinguishes a port and a scheme', () => {
    expect(
      findOriginSplit(
        extractMetaTags(html({ ...wholeCard, 'og:url': 'https://example.test:8443' })),
      ),
    ).not.toBeNull()
    expect(
      findOriginSplit(extractMetaTags(html({ ...wholeCard, 'og:url': 'http://example.test' }))),
    ).not.toBeNull()
  })
})

describe('originOf / distPathOf', () => {
  it('drops the leading slash so the path indexes emitted output', () => {
    expect(distPathOf('https://example.test/icon-512.png')).toBe('icon-512.png')
    expect(distPathOf('https://example.test/assets/a/b.png')).toBe('assets/a/b.png')
  })

  it('decodes a percent-escaped path', () => {
    expect(distPathOf('https://example.test/icon%20512.png')).toBe('icon 512.png')
  })

  it('ignores query and hash', () => {
    expect(distPathOf('https://example.test/icon-512.png?v=2#x')).toBe('icon-512.png')
  })

  it('returns null for an unparseable url', () => {
    expect(distPathOf('/icon-512.png')).toBeNull()
    expect(originOf('nonsense')).toBeNull()
  })
})

describe('readPngDimensions', () => {
  function pngHeader(width: number, height: number): Uint8Array {
    const bytes = new Uint8Array(24)
    bytes.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0)
    const view = new DataView(bytes.buffer)
    view.setUint32(8, 13)
    bytes.set([0x49, 0x48, 0x44, 0x52], 12)
    view.setUint32(16, width)
    view.setUint32(20, height)
    return bytes
  }

  it('reads IHDR width and height', () => {
    expect(readPngDimensions(pngHeader(512, 512))).toEqual({ width: 512, height: 512 })
    expect(readPngDimensions(pngHeader(1024, 512))).toEqual({ width: 1024, height: 512 })
  })

  it('returns null for a non-PNG rather than a false red', () => {
    expect(readPngDimensions(new Uint8Array([0x3c, 0x73, 0x76, 0x67]))).toBeNull()
    expect(readPngDimensions(new Uint8Array(0))).toBeNull()
  })

  it('returns null when the first chunk is not IHDR', () => {
    const bytes = pngHeader(512, 512)
    bytes.set([0x49, 0x44, 0x41, 0x54], 12)
    expect(readPngDimensions(bytes)).toBeNull()
  })
})

describe('findUnservedOrigin', () => {
  const served = ['https://noesis.gwei.domains/', 'https://noesis.wei.domains/']
  const card = (origin: string) =>
    extractMetaTags(html({ 'og:url': origin, 'og:image': `${origin}/icon-512.png` }))

  it('passes a card on a host that serves the build, with or without a trailing slash', () => {
    expect(findUnservedOrigin(card('https://noesis.gwei.domains'), served)).toBeNull()
    expect(findUnservedOrigin(card('https://noesis.wei.domains/'), served)).toBeNull()
  })

  it('names a host that forwards elsewhere instead of serving the build', () => {
    expect(findUnservedOrigin(card('https://ms2.fun'), served)).toBe('https://ms2.fun')
  })

  it('refuses a card with no parseable og:url', () => {
    expect(findUnservedOrigin(new Map(), served)).toBe('unparseable')
  })
})

describe('substituteCardTags', () => {
  it('overwrites only the named tags, leaving the rest of the shell untouched', () => {
    const shell = html(wholeCard)
    const out = substituteCardTags(shell, {
      'og:title': 'Birthday boy',
      'twitter:card': 'summary_large_image',
    })
    const tags = extractMetaTags(out)
    expect(tags.get('og:title')).toBe('Birthday boy')
    expect(tags.get('twitter:card')).toBe('summary_large_image')
    // Every other tag survives unchanged.
    for (const tag of REQUIRED_CARD_TAGS) {
      if (tag === 'og:title' || tag === 'twitter:card') continue
      expect(tags.get(tag)).toBe(wholeCard[tag])
    }
  })

  it('is a no-op for a key with no matching tag in the html', () => {
    expect(substituteCardTags('<html></html>', { 'og:title': 'x' })).toBe('<html></html>')
  })

  it('leaves other attributes of the touched tag alone', () => {
    const shell = '<meta property="og:title" content="old" data-x="1" />'
    expect(substituteCardTags(shell, { 'og:title': 'new' })).toBe(
      '<meta property="og:title" content="new" data-x="1" />',
    )
  })

  it("escapes a creator's own string rather than letting it break out of the attribute", () => {
    const shell = html(wholeCard)
    const out = substituteCardTags(shell, {
      'og:title': '"><script>alert(1)</script>',
    })
    expect(out).not.toContain('<script>alert(1)</script>')
    expect(out).toContain('content="&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;"')
  })
})

describe('findFallbackFaults', () => {
  it('passes a build that emits neither a top-level 404.html nor a shell rewrite', () => {
    expect(findFallbackFaults({ has404Html: false, redirects: null })).toEqual([])
    expect(findFallbackFaults({ has404Html: false, redirects: '/old /new 301\n' })).toEqual([])
  })

  it('names a top-level 404.html — it switches off the Pages SPA fallback', () => {
    expect(findFallbackFaults({ has404Html: true, redirects: null })[0]?.reason).toBe(
      'top-level-404',
    )
  })

  it('names the catch-all shell rewrite Pages refuses as a loop, whatever status it names', () => {
    expect(
      findFallbackFaults({ has404Html: false, redirects: '/* /index.html 200\n' })[0]?.reason,
    ).toBe('shell-rewrite')
    expect(
      findFallbackFaults({ has404Html: false, redirects: '# spa\n/* /index.html 302' })[0]?.reason,
    ).toBe('shell-rewrite')
  })

  it('reports both faults when both are present', () => {
    const faults = findFallbackFaults({ has404Html: true, redirects: '/* /index.html 200' })
    expect(faults.map((f) => f.reason)).toEqual(['top-level-404', 'shell-rewrite'])
  })
})

describe('findLiveCardFaults', () => {
  const site = new Map<string, string>([
    ['og:type', 'website'],
    ['og:site_name', 'noesis'],
    ['og:title', 'noesis — onchain alignment launchpad'],
    ['og:description', 'the site'],
    ['og:url', 'https://ms2.fun'],
    ['og:image', 'https://ms2.fun/icon-512.png'],
    ['og:image:width', '512'],
    ['og:image:height', '512'],
    ['og:image:alt', 'the mark'],
    ['twitter:card', 'summary'],
    ['twitter:title', 'noesis — onchain alignment launchpad'],
    ['twitter:description', 'the site'],
    ['twitter:image', 'https://ms2.fun/icon-512.png'],
  ])
  const drop = new Map(site)
  drop.set('og:title', 'Cheeseworld')
  drop.set('twitter:title', 'Cheeseworld')
  drop.set('og:url', 'https://ms2.fun/1/cheeseworld')
  drop.set('og:image', 'https://gateway.test/ipfs/bafy/pfp.jpg')
  drop.set('twitter:image', 'https://gateway.test/ipfs/bafy/pfp.jpg')
  drop.set('twitter:card', 'summary_large_image')
  const url = 'https://ms2.fun/1/cheeseworld'

  it('passes a per-route card that differs from the site in title and art', () => {
    expect(findLiveCardFaults({ url, status: 200, siteTags: site, dropTags: drop })).toEqual([])
  })

  it('tolerates a trailing slash on the shared link', () => {
    expect(
      findLiveCardFaults({ url: `${url}/`, status: 200, siteTags: site, dropTags: drop }),
    ).toEqual([])
  })

  it('names a non-200 answer first', () => {
    expect(
      findLiveCardFaults({ url, status: 404, siteTags: site, dropTags: drop })[0]?.reason,
    ).toBe('status')
  })

  it('names the site-wide card served under a 200 as the fallthrough it is', () => {
    const reasons = findLiveCardFaults({ url, status: 200, siteTags: site, dropTags: site }).map(
      (f) => f.reason,
    )
    expect(reasons).toEqual(['url', 'site-title', 'site-image', 'card-shape'])
  })

  it('names a missing tag, a relative image and the small card shape', () => {
    const broken = new Map(drop)
    broken.delete('og:description')
    broken.set('og:image', '/art.png')
    broken.set('twitter:card', 'summary')
    const reasons = findLiveCardFaults({ url, status: 200, siteTags: site, dropTags: broken }).map(
      (f) => f.reason,
    )
    expect(reasons).toEqual(['tags', 'image-url', 'card-shape'])
  })
})
