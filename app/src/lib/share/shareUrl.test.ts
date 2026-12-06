import { afterEach, describe, expect, it, vi } from 'vitest'
import { canonicalShareUrl } from './shareUrl'

afterEach(() => {
  vi.unstubAllEnvs()
})

describe('canonicalShareUrl', () => {
  it('falls back to DEFAULT_PUBLIC_ORIGIN (ms2.fun) when VITE_PUBLIC_ORIGIN is unset', () => {
    vi.stubEnv('VITE_PUBLIC_ORIGIN', '')
    expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://ms2.fun/11155111/some-drop')
  })

  it('reads the configured origin — the same value index.html’s og:url is built from', () => {
    vi.stubEnv('VITE_PUBLIC_ORIGIN', 'https://example.test')
    expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://example.test/11155111/some-drop')
  })

  it('never throws on a bad configured value — falls back instead, in front of a visitor', () => {
    vi.stubEnv('VITE_PUBLIC_ORIGIN', 'not a url')
    expect(canonicalShareUrl('/11155111/some-drop')).toBe('https://ms2.fun/11155111/some-drop')
  })

  it("is the IPFS build's own fix: a hash-routed page's window.location.href is never the answer", () => {
    vi.stubEnv('VITE_PUBLIC_ORIGIN', '')
    // Whatever the current page's actual origin/hash happens to be, the share url is always the
    // brand's cardable origin plus the plain route path — never a `#/...` fragment.
    expect(canonicalShareUrl('/11155111/some-drop/edition/3')).toBe(
      'https://ms2.fun/11155111/some-drop/edition/3',
    )
  })
})
