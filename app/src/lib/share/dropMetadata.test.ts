import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  decodeDataUri,
  fetchDropMetadata,
  metadataUrlCandidates,
  resolveMetadataImageUrl,
} from './dropMetadata'

function jsonResponse(body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { 'content-type': 'application/json' },
  })
}

function htmlChallenge(): Response {
  return new Response('<html>rate limited</html>', {
    status: 200,
    headers: { 'content-type': 'text/html' },
  })
}

describe('metadataUrlCandidates', () => {
  it('expands an ipfs:// pointer to the gateway roster', () => {
    const urls = metadataUrlCandidates('ipfs://QmTest/metadata.json')
    expect(urls.length).toBeGreaterThan(0)
    expect(urls.every((u) => u.includes('QmTest'))).toBe(true)
  })

  it('resolves ar:// to the arweave gateway', () => {
    expect(metadataUrlCandidates('ar://abc123')).toEqual(['https://arweave.net/abc123'])
  })

  it('passes http(s) and data: through unchanged', () => {
    expect(metadataUrlCandidates('https://example.test/x.json')).toEqual([
      'https://example.test/x.json',
    ])
    expect(metadataUrlCandidates('data:application/json,{}')).toEqual(['data:application/json,{}'])
  })

  it('returns nothing for garbage', () => {
    expect(metadataUrlCandidates('not-a-pointer')).toEqual([])
    expect(metadataUrlCandidates('')).toEqual([])
  })
})

describe('resolveMetadataImageUrl', () => {
  it('returns the first candidate', () => {
    expect(resolveMetadataImageUrl('https://example.test/art.png')).toBe(
      'https://example.test/art.png',
    )
  })

  it('returns null for undefined or unresolvable input', () => {
    expect(resolveMetadataImageUrl(undefined)).toBeNull()
    expect(resolveMetadataImageUrl('garbage')).toBeNull()
  })
})

describe('decodeDataUri', () => {
  it('decodes a URL-encoded JSON payload', () => {
    expect(decodeDataUri('data:application/json,%7B%22name%22%3A%22Cheeseworld%22%7D')).toBe(
      '{"name":"Cheeseworld"}',
    )
  })

  it('decodes a base64 payload as UTF-8', () => {
    const payload = btoa(String.fromCharCode(...new TextEncoder().encode('{"name":"Käse"}')))
    expect(decodeDataUri(`data:application/json;base64,${payload}`)).toBe('{"name":"Käse"}')
  })

  it('returns null for a non-data pointer, bad encoding, or an oversized payload', () => {
    expect(decodeDataUri('https://example.test/x.json')).toBeNull()
    expect(decodeDataUri('data:application/json,%E0%A4%A')).toBeNull()
    expect(decodeDataUri('data:application/json,{}', 1)).toBeNull()
  })
})

describe('fetchDropMetadata', () => {
  it('decodes a data: pointer in place and never fetches it — the Workers runtime cannot', async () => {
    const fetchImpl = vi.fn()
    const uri =
      'data:application/json,%7B%22schemaVersion%22%3A1%2C%22name%22%3A%22Cheeseworld%22%2C%22image%22%3A%22ipfs%3A%2F%2Fbafy%2Fimages%2Fpfp.jpg%22%7D'
    const meta = await fetchDropMetadata(uri, fetchImpl)
    expect(meta?.name).toBe('Cheeseworld')
    expect(meta?.image).toBe('ipfs://bafy/images/pfp.jpg')
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  it('returns null for a data: pointer that is not JSON', async () => {
    const fetchImpl = vi.fn()
    expect(await fetchDropMetadata('data:text/plain,hello', fetchImpl)).toBeNull()
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  it('parses the first candidate that answers JSON', async () => {
    const fetchImpl = vi.fn().mockResolvedValue(
      jsonResponse({
        schemaVersion: 1,
        name: 'Birthday boy',
        description: 'a piece',
        image: 'ipfs://Qm1',
      }),
    )
    const meta = await fetchDropMetadata('https://example.test/meta.json', fetchImpl)
    expect(meta?.name).toBe('Birthday boy')
    expect(meta?.image).toBe('ipfs://Qm1')
  })

  it('falls through a gateway HTML challenge page to the next candidate', async () => {
    const fetchImpl = vi
      .fn()
      .mockResolvedValueOnce(htmlChallenge())
      .mockResolvedValueOnce(jsonResponse({ schemaVersion: 1, name: 'ok' }))
    const meta = await fetchDropMetadata('ipfs://QmTest', fetchImpl)
    expect(meta?.name).toBe('ok')
    expect(fetchImpl).toHaveBeenCalledTimes(2)
  })

  it('returns null when every candidate fails', async () => {
    const fetchImpl = vi.fn().mockRejectedValue(new Error('network error'))
    expect(await fetchDropMetadata('ipfs://QmTest', fetchImpl)).toBeNull()
  })

  it('returns null for an unresolvable or missing pointer without calling fetch', async () => {
    const fetchImpl = vi.fn()
    expect(await fetchDropMetadata(undefined, fetchImpl)).toBeNull()
    expect(await fetchDropMetadata('garbage', fetchImpl)).toBeNull()
    expect(fetchImpl).not.toHaveBeenCalled()
  })

  describe('timeout', () => {
    afterEach(() => {
      vi.useRealTimers()
    })

    it('aborts a candidate that never answers at the configured bound, not viem/fetch defaults', async () => {
      vi.useFakeTimers()
      // Mimics real `fetch`'s own contract: it never settles on its own, but rejects once its
      // AbortSignal fires — exactly what `fetchWithTimeout`'s AbortController is relied on to do.
      const fetchImpl: typeof fetch = vi.fn(
        (_input, init) =>
          new Promise<Response>((_resolve, reject) => {
            init?.signal?.addEventListener('abort', () => {
              reject(new DOMException('aborted', 'AbortError'))
            })
          }),
      )

      const pending = fetchDropMetadata('https://example.test/meta.json', fetchImpl, 1_000)
      await vi.advanceTimersByTimeAsync(1_000)
      const result = await pending

      expect(result).toBeNull()
      expect(fetchImpl).toHaveBeenCalledTimes(1)
    })

    it('abandons every gateway candidate at the same short bound, not one default per URL', async () => {
      vi.useFakeTimers()
      // Same hang-until-aborted shape as above, across however many ipfs:// candidates the
      // gateway roster expands to — proves the whole multi-candidate loop finishes at
      // roster-size * 1s, not viem/fetch's unbounded (or ~10s-per-URL) default.
      const fetchImpl: typeof fetch = vi.fn(
        (_input, init) =>
          new Promise<Response>((_resolve, reject) => {
            init?.signal?.addEventListener('abort', () => {
              reject(new DOMException('aborted', 'AbortError'))
            })
          }),
      )
      const candidateCount = metadataUrlCandidates('ipfs://QmTest').length
      expect(candidateCount).toBeGreaterThan(1)

      const pending = fetchDropMetadata('ipfs://QmTest', fetchImpl, 1_000)
      await vi.advanceTimersByTimeAsync(1_000 * candidateCount)
      const result = await pending

      expect(result).toBeNull()
      expect(fetchImpl).toHaveBeenCalledTimes(candidateCount)
    })
  })
})
