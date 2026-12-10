import { describe, expect, it } from 'vitest'
import { buildDropCardOverrides, parseDropRoute } from './dropCard'

describe('parseDropRoute', () => {
  it('parses a collection route', () => {
    expect(parseDropRoute('/11155111/some-drop')).toEqual({
      chainId: 11155111,
      slug: 'some-drop',
      kind: 'collection',
    })
  })

  it('parses an edition route', () => {
    expect(parseDropRoute('/11155111/some-drop/edition/3')).toEqual({
      chainId: 11155111,
      slug: 'some-drop',
      kind: 'edition',
      tokenId: 3n,
    })
  })

  it('parses a token route', () => {
    expect(parseDropRoute('/1/birthday/token/2')).toEqual({
      chainId: 1,
      slug: 'birthday',
      kind: 'token',
      tokenId: 2n,
    })
  })

  it('tolerates a trailing slash', () => {
    expect(parseDropRoute('/11155111/some-drop/')?.kind).toBe('collection')
  })

  it('rejects a mixed-case slug — CollectionPage redirects it, so it is not a card target', () => {
    expect(parseDropRoute('/11155111/Some-Drop')).toBeNull()
  })

  it('rejects every non-drop path', () => {
    for (const path of ['/', '/collections', '/learn/ipfs', '/collection/0xabc', '/11155111']) {
      expect(parseDropRoute(path)).toBeNull()
    }
  })

  it('rejects a chain id that is not a bare integer', () => {
    expect(parseDropRoute('/abc/some-drop')).toBeNull()
  })

  it('rejects an edition/token suffix with a non-numeric id', () => {
    expect(parseDropRoute('/1/some-drop/edition/abc')).toBeNull()
  })
})

describe('buildDropCardOverrides', () => {
  const base = { origin: 'https://ms2.fun', pathname: '/11155111/birthday' }

  it('always sets title and the absolute, path-matching og:url', () => {
    const overrides = buildDropCardOverrides({ ...base, title: 'Birthday boy' })
    expect(overrides['og:title']).toBe('Birthday boy')
    expect(overrides['twitter:title']).toBe('Birthday boy')
    expect(overrides['og:url']).toBe('https://ms2.fun/11155111/birthday')
  })

  it('folds the creator into the description rather than inventing a creator tag', () => {
    const overrides = buildDropCardOverrides({
      ...base,
      title: 'Birthday boy',
      creator: '0xAbCd…1234',
      description: 'a piece about turning one',
    })
    expect(overrides['og:description']).toBe('by 0xAbCd…1234 — a piece about turning one')
    expect(overrides['twitter:description']).toBe(overrides['og:description'])
  })

  it('omits the description override entirely with neither creator nor description, leaving the site default', () => {
    const overrides = buildDropCardOverrides({ ...base, title: 'Birthday boy' })
    expect(overrides['og:description']).toBeUndefined()
    expect(overrides['twitter:description']).toBeUndefined()
  })

  it('upgrades to summary_large_image only when there is a drop-specific image', () => {
    const withImage = buildDropCardOverrides({
      ...base,
      title: 'Birthday boy',
      imageUrl: 'https://gateway.test/ipfs/Qm.../image.png',
    })
    expect(withImage['og:image']).toBe('https://gateway.test/ipfs/Qm.../image.png')
    expect(withImage['twitter:image']).toBe(withImage['og:image'])
    expect(withImage['og:image:alt']).toBe('Birthday boy')
    expect(withImage['twitter:card']).toBe('summary_large_image')

    const withoutImage = buildDropCardOverrides({ ...base, title: 'Birthday boy' })
    expect(withoutImage['og:image']).toBeUndefined()
    expect(withoutImage['twitter:card']).toBeUndefined()
  })
})
