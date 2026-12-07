import { afterEach, describe, expect, it, vi } from 'vitest'
import { canonicalShareUrl } from './shareUrl'

afterEach(() => {
  vi.unstubAllEnvs()
})

describe('canonicalShareUrl', () => {
  it('falls back to the card host (ms2.fun) when VITE_SHARE_ORIGIN is unset', () => {
    vi.stubEnv('VITE_SHARE_ORIGIN', '')
    expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://ms2.fun/11155111/some-drop')
  })

  it('reads the configured card host, with or without a trailing slash', () => {
    vi.stubEnv('VITE_SHARE_ORIGIN', 'https://example.test/')
    expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://example.test/11155111/some-drop')
  })

  it('is not the origin of the host serving the build', () => {
    // The pin's own origin cannot card a route, so it must never leak into a share link.
    vi.stubEnv('VITE_SHARE_ORIGIN', '')
    vi.stubEnv('VITE_PUBLIC_ORIGIN', 'https://pin.example.test')
    expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://ms2.fun/11155111/some-drop')
  })

  it('never throws on a bad configured value — falls back instead, in front of a visitor', () => {
    for (const bad of ['not a url', 'ipfs://bafy', 'https://example.test/path']) {
      vi.stubEnv('VITE_SHARE_ORIGIN', bad)
      expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://ms2.fun/11155111/some-drop')
    }
  })

  it("is the IPFS build's own fix: a hash-routed page's window.location.href is never the answer", () => {
    vi.stubEnv('VITE_SHARE_ORIGIN', '')
    expect(canonicalShareUrl('/11155111/some-drop/edition/3')).toBe(
      'https://ms2.fun/11155111/some-drop/edition/3',
    )
  })
})
