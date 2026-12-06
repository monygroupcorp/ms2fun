/**
 * Per-drop share card (noesis/per-drop-share-card clause 5, shape A' — rth 2026-12-06 picks A'):
 * ms2.fun becomes the render host for the three chain-scoped drop routes
 * (`/:chainId/:slug[/edition|token/:id]`, mirroring `CollectionPage.tsx`'s own route shapes), and
 * passes every other request straight through to the static SPA shell.
 *
 * ADDITIVE, NOT A REPLACEMENT: a request this cannot card for any reason at all — an unmatched
 * path, an unknown chain, a slug that does not resolve, an RPC or IPFS fetch that fails or times
 * out — falls through to `context.next()`, which answers exactly as it did before this file
 * existed (the static shell, carrying the site-wide card `index.html` already declares). A
 * visitor or scraper here never sees a WORSE card than the one already live; at best, a better
 * one. The one deliberate exception is `instance`/`card` coming back empty or zero: that is a
 * resolved "this slug does not exist", and the fallthrough to the SPA's own not-found state is
 * the correct answer, not a reason to keep trying.
 *
 * Deliberately stateless: a Cloudflare Pages Function is a one-shot read per request with nothing
 * to rank or remember between them, so this calls the chain and a gateway plainly (list order,
 * first success) rather than carrying `../src/lib/rpc.ts`'s/`uri.ts`'s health bookkeeping, sized
 * for a long-lived browser tab, across that boundary. See `../src/lib/share/dropRpc.ts` and
 * `../src/lib/share/dropMetadata.ts`'s doc comments for the rest of that reasoning.
 *
 * TWO guards bound how much of that cost a real visitor ever pays, both added once a review held
 * on the first cut for leaving them out:
 *
 *  1. `isCrawlerUserAgent` gates the whole slow path on the request's `User-Agent` — see that
 *     file's doc comment. A human with a browser never reaches `clientFor`/`fetchDropMetadata` at
 *     all; they fall through to `context.next()` before any chain or gateway call.
 *  2. `RPC_TIMEOUT_MS` (below) and `fetchDropMetadata`'s own `GATEWAY_FETCH_TIMEOUT_MS` bound every
 *     individual chain/gateway attempt to a few seconds instead of viem's/an unbounded `fetch`'s
 *     default, so even a spoofed or future non-browser caller that reaches this path fails fast
 *     through to the safe, site-wide card rather than hanging for tens of seconds.
 */
import { createPublicClient, fallback, http, type Chain, type PublicClient } from 'viem'
import { mainnet, sepolia } from 'viem/chains'
import { truncateAddress } from '../src/lib/format'
import { substituteCardTags } from '../src/lib/share/card'
import { isCrawlerUserAgent } from '../src/lib/share/crawlerUserAgent'
import {
  getProjectCardsBatchAbi,
  readEditionAbi,
  resolveNameAbi,
  tokenUriAbi,
} from '../src/lib/share/dropAbi'
import { buildDropCardOverrides, parseDropRoute } from '../src/lib/share/dropCard'
import { dropChainRegistries } from '../src/lib/share/dropChainConfig'
import { fetchDropMetadata, resolveMetadataImageUrl } from '../src/lib/share/dropMetadata'
import { PUBLIC_RPC_URLS } from '../src/lib/share/dropRpc'

interface Env {
  /** The static asset handler every Cloudflare Pages project is given automatically — this is
   * how a Function reads its own build output (the shell this rewrites) rather than the live
   * internet. */
  ASSETS: Fetcher
}

const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000'

const VIEM_CHAINS: Record<number, Chain> = { 1: mainnet, 11155111: sepolia }

/**
 * How long an edge cache may keep a rendered card before re-checking the chain. Generous on
 * purpose: a collection's name/creator/art is essentially fixed once minted (the one exception,
 * an edition's own metadata, still only ever grows a JSON file at a stable pointer), and every
 * miss costs an RPC round trip plus an IPFS fetch that a crawler's own retry would otherwise repeat
 * seconds later. `s-maxage` is what Cloudflare's edge honours; `max-age` covers a client that
 * caches it directly.
 */
const CACHE_CONTROL = 'public, max-age=300, s-maxage=3600'

/** Per-URL deadline for a single on-chain read, well under viem's ~10s `http` default — this
 * path tries up to 4 public RPC URLs in sequence (`fallback`), so a hung one must not be allowed
 * to add tens of seconds to a request a real visitor could still reach (see the file doc above). */
const RPC_TIMEOUT_MS = 5_000

function clientFor(chainId: number): PublicClient | null {
  const chain = VIEM_CHAINS[chainId]
  const urls = PUBLIC_RPC_URLS[chainId]
  if (chain === undefined || urls === undefined || urls.length === 0) return null
  return createPublicClient({
    chain,
    transport: fallback(urls.map((url) => http(url, { batch: true, timeout: RPC_TIMEOUT_MS }))),
  })
}

export const onRequest: PagesFunction<Env> = async (context) => {
  // A real browser never needs to reach the chain/IPFS path below at all — see the file doc's
  // guard (1). Checked before the URL is even parsed into a route.
  if (!isCrawlerUserAgent(context.request.headers.get('user-agent'))) return context.next()

  const url = new URL(context.request.url)
  const route = parseDropRoute(url.pathname)
  if (!route) return context.next()

  const registries = dropChainRegistries(route.chainId)
  const client = clientFor(route.chainId)
  if (!registries || !client) return context.next()

  try {
    const instance = await client.readContract({
      address: registries.masterRegistry,
      abi: resolveNameAbi,
      functionName: 'resolveName',
      args: [route.slug],
    })
    if (instance === ZERO_ADDRESS) return context.next()

    const cards = await client.readContract({
      address: registries.queryAggregator,
      abi: getProjectCardsBatchAbi,
      functionName: 'getProjectCardsBatch',
      args: [[instance]],
    })
    const card = cards[0]
    if (!card) return context.next()

    let title: string = card.name
    let metadataUri: string = card.metadataURI

    if (route.kind === 'edition') {
      const edition = await client.readContract({
        address: registries.queryAggregator,
        abi: readEditionAbi,
        functionName: 'readEdition',
        args: [instance, route.tokenId],
      })
      if (edition.pieceTitle !== '') title = edition.pieceTitle
      if (edition.metadataURI !== '') metadataUri = edition.metadataURI
    } else if (route.kind === 'token') {
      // ERC1155 collections have no per-token NFT (TokenDetailPage.tsx's own note) — a mismatched
      // instance/id just throws here, and the collection-level card below still renders.
      try {
        const tokenUri = await client.readContract({
          address: instance,
          abi: tokenUriAbi,
          functionName: 'tokenURI',
          args: [route.tokenId],
        })
        if (tokenUri !== '') metadataUri = tokenUri
      } catch {
        // Falls back to the collection's own metadataURI, already assigned above.
      }
    }

    const metadata = await fetchDropMetadata(metadataUri)
    const overrides = buildDropCardOverrides({
      origin: url.origin,
      pathname: url.pathname,
      title: title !== '' ? title : route.slug,
      description: metadata?.description,
      creator: truncateAddress(card.creator),
      imageUrl: resolveMetadataImageUrl(metadata?.image) ?? undefined,
    })

    const shellResponse = await context.env.ASSETS.fetch(new URL('/index.html', url))
    if (!shellResponse.ok) return context.next()
    const shell = await shellResponse.text()

    return new Response(substituteCardTags(shell, overrides), {
      headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': CACHE_CONTROL },
    })
  } catch {
    return context.next()
  }
}
