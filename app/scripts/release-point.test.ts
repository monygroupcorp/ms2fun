/**
 * `encodeIpfsContenthash` is the one piece of `release:point` that is worth testing without a chain
 * or a keystore: a wrong contenthash is a release nobody can retrieve, discovered only by loading
 * the site. The round trip below proves the encoding against the CID library's own decoder and an
 * independent unsigned-varint decoder (unsigned LEB128: 7 payload bits per byte, MSB set while more
 * bytes follow — the same algorithm `multiformats/src/vendor/varint.js` implements, reimplemented
 * here rather than imported because that module has no public subpath export), so a bug shared
 * between encoder and decoder in this file is still caught.
 */
import { expect, test } from 'vitest'
import { CID } from 'multiformats/cid'
import { IPFS_NS_CODE, encodeIpfsContenthash, encodeVarint } from './release-point'

const SAMPLE_CID_V1 = 'bafybeihugaojt3phztxwtjabp6rsi6wiuvg3lut2yfdgom33mqhl3vpvp4'

/** Independent of `encodeVarint`: decodes unsigned LEB128 starting at `offset`, returning the value
 * and the number of bytes it consumed. */
function decodeVarint(bytes: Uint8Array, offset = 0): [value: number, length: number] {
  let result = 0
  let shift = 0
  let index = offset
  for (;;) {
    const byte = bytes[index]
    result |= (byte & 0x7f) << shift
    index += 1
    if ((byte & 0x80) === 0) break
    shift += 7
  }
  return [result, index - offset]
}

test('encodeVarint round-trips against an independent decoder', () => {
  for (const value of [0, 1, 0x7f, 0x80, IPFS_NS_CODE, 0x3fff, 0x4000, 0x1fffff]) {
    const encoded = encodeVarint(value)
    const [decoded, length] = decodeVarint(encoded)
    expect(decoded).toBe(value)
    expect(length).toBe(encoded.length)
  }
})

test('encodeIpfsContenthash is varint(ipfs-ns) followed by the raw CID bytes', () => {
  const contentHash = encodeIpfsContenthash(SAMPLE_CID_V1)
  const bytes = Buffer.from(contentHash.slice(2), 'hex')
  const [code, prefixLength] = decodeVarint(bytes)
  expect(code).toBe(IPFS_NS_CODE)

  const recovered = CID.decode(bytes.subarray(prefixLength))
  expect(recovered.toString()).toBe(SAMPLE_CID_V1)
})

test('encodeIpfsContenthash rejects a string that is not a CID', () => {
  expect(() => encodeIpfsContenthash('not-a-cid')).toThrow()
})
