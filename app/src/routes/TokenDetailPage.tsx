/**
 * TokenDetailPage (W-D1 shell → filled by W-D3). Shareable per-token route
 * `/collection/:instance/token/:id` for a single NFT: the DN404 mirror token (ERC404) or an ERC721
 * auction piece. Shows the art (tokenURI), owner, and type-specific context (auction history for
 * ERC721). ERC1155 has no per-token NFT — its tokens are fungible editions — so that branch just
 * points back to the collection.
 *
 * The DN404 mirror's standard ERC721 view fns (`tokenURI`/`ownerOf`) aren't in the generated
 * bindings, so we read them through the public client with a minimal inline ABI (the read idiom
 * from useMessageFeed/useAuctions). Art is resolved with fetchJson/resolveUri (lib/metadata).
 */
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { Link, Redirect, useParams } from 'wouter'
import { useAccount, usePublicClient } from 'wagmi'
import {
  erc721AuctionInstanceAbi,
  useReadErc404BondingInstanceMirrorErc721,
} from '../generated/contracts'
import { useCollection } from '../components/useCollection'
import { AuctionAction } from '../components/collection/erc721/AuctionCard'
import { useAuctions, type ActiveAuction } from '../components/collection/erc721/useAuctions'
import { useBidHistory } from '../components/collection/erc721/useBidHistory'
import { useNowSec } from '../components/collection/erc721/useNowSec'
import { deriveAuctionState } from '../components/collection/erc721/auctionState'
import { MetadataHolderPanel } from '../components/collection/erc404/MetadataHolderPanel'
import { useOwnerGate } from '../components/ui/useOwnerGate'
import { forkChainId } from '../lib/addresses'
import { ART_BOX, fetchJson, jsonOrNull } from '../lib/metadata'
import { IpfsImage } from '../components/ui/IpfsImage'
import { formatPrice, formatPriceTitle, truncateAddress } from '../lib/format'
import { canonicalShareUrl } from '../lib/share/shareUrl'
import { StateBlock } from '../components/ui/StateBlock'
import { MintBar } from '../components/ui/MintBar'
import { ShareLink } from '../components/ui/ShareLink'
import { alignmentLawSentence } from '../lib/vaults/alignmentWording'
import {
  CollectionChainProvider,
  useCollectionAddresses,
  useCollectionChainId,
  useCollectionSlug,
} from '../components/collection/useCollectionChain'
import {
  RouteWrongChainBanner,
  collectionRoutePath,
  renderCollectionRouteState,
  useResolvedCollectionRoute,
} from './CollectionPage'
import styles from './TokenDetailPage.module.css'

function toAddress(raw: string | undefined): `0x${string}` | undefined {
  if (!raw) return undefined
  return /^0x[0-9a-fA-F]{40}$/.test(raw) ? (raw as `0x${string}`) : undefined
}

/** Minimal standard-ERC721 read surface of the DN404 mirror (not in generated bindings). */
const mirrorErc721Abi = [
  {
    type: 'function',
    name: 'tokenURI',
    stateMutability: 'view',
    inputs: [{ name: 'id', type: 'uint256' }],
    outputs: [{ name: '', type: 'string' }],
  },
  {
    type: 'function',
    name: 'ownerOf',
    stateMutability: 'view',
    inputs: [{ name: 'id', type: 'uint256' }],
    outputs: [{ name: '', type: 'address' }],
  },
] as const

function invalidTokenState() {
  return (
    <div className={styles.page}>
      <nav className={styles.crumb}>
        <Link href="/" className={styles.back}>
          ← noesis
        </Link>
      </nav>
      <StateBlock variant="empty">invalid token reference</StateBlock>
    </div>
  )
}

/** Chain-scoped route: `/:chainId/:slug/token/:id`. Resolves the slug, then renders the existing
 * per-type token body inside a `<CollectionChainProvider>`. */
export function TokenDetailPage() {
  const params = useParams<{ chainId?: string; slug?: string; id?: string }>()
  const resolution = useResolvedCollectionRoute(params.chainId, params.slug)
  const id = params.id !== undefined && /^\d+$/.test(params.id) ? BigInt(params.id) : undefined

  const state = renderCollectionRouteState(resolution, `/token/${params.id ?? ''}`)
  if (state !== undefined) return state
  if (resolution.status !== 'ok') return null // unreachable — narrows the type below

  if (id === undefined) return invalidTokenState()

  return (
    <CollectionChainProvider chainId={resolution.chainId} slug={resolution.slug}>
      <RouteWrongChainBanner chainId={resolution.chainId} />
      <TokenDetail instance={resolution.instance} id={id} />
    </CollectionChainProvider>
  )
}

function TokenDetail({ instance, id }: { instance: `0x${string}`; id: bigint }) {
  const chainId = useCollectionChainId()
  const addresses = useCollectionAddresses()
  const slug = useCollectionSlug()
  const { data: card } = useCollection(instance, { chainId, addresses })

  const collectionName = card?.name || truncateAddress(instance)
  const tokenProps: TokenProps = {
    instance,
    id,
    collectionName,
    creator: card?.creator,
    vaultName: card?.vaultName,
  }

  return (
    <div className={styles.page} data-testid="token-detail" data-type={card?.contractType}>
      <nav className={styles.crumb}>
        <Link href={collectionRoutePath(chainId, slug)} className={styles.back}>
          Collections / {collectionName} / #{id.toString()}
        </Link>
      </nav>

      {card?.contractType === 'ERC404' && <Erc404Token {...tokenProps} />}
      {card?.contractType === 'ERC721' && <Erc721Token {...tokenProps} />}
      {card?.contractType !== undefined &&
        card.contractType !== 'ERC404' &&
        card.contractType !== 'ERC721' && (
          <EditionNote instance={instance} collectionName={collectionName} />
        )}
      {card === undefined && <StateBlock variant="loading">loading token…</StateBlock>}
    </div>
  )
}

/** Legacy address-keyed route (`/collection/:instance/token/:id`) — permanently redirects to the
 * slug URL. Chain-blind by design; see
 * `LegacyCollectionRedirect` in `./CollectionPage`. */
export function LegacyTokenRedirect() {
  const params = useParams<{ instance?: string; id?: string }>()
  const instance = toAddress(params.instance)
  const { data: card, isPending, isError } = useCollection(instance)

  if (!instance || params.id === undefined) return invalidTokenState()

  if (isPending) {
    return (
      <div className={styles.page}>
        <nav className={styles.crumb}>
          <Link href="/" className={styles.back}>
            ← noesis
          </Link>
        </nav>
        <StateBlock variant="loading">hanging the work…</StateBlock>
      </div>
    )
  }

  if (isError || !card || card.instance === '0x0000000000000000000000000000000000000000') {
    return (
      <div className={styles.page}>
        <nav className={styles.crumb}>
          <Link href="/" className={styles.back}>
            ← noesis
          </Link>
        </nav>
        <StateBlock variant="empty">token not found</StateBlock>
      </div>
    )
  }

  return (
    <Redirect
      to={collectionRoutePath(forkChainId, card.name.toLowerCase(), `/token/${params.id}`)}
      replace
    />
  )
}

interface TokenProps {
  instance: `0x${string}`
  id: bigint
  collectionName: string
  creator?: `0x${string}` | undefined
  vaultName?: string | undefined
}

function CollectionBackLink({
  collectionName,
}: {
  instance: `0x${string}`
  collectionName: string
}) {
  const chainId = useCollectionChainId()
  const slug = useCollectionSlug()
  return (
    <p className={styles.note}>
      part of{' '}
      <Link href={collectionRoutePath(chainId, slug)} className={styles.inlineLink}>
        {collectionName}
      </Link>
    </p>
  )
}

/** The work, hung — the `.noesis-frame`'s primary home: double 2px molding + corner ticks, the
 * art filling the inner inset. Colour lives only here; the rest of the placard is mono. */
function FramedArt({ image, alt }: { image: string | undefined; alt: string }) {
  return (
    <div className={styles.framewrap}>
      <div className={`noesis-frame ${styles.frame}`}>
        <span className="noesis-tick tl" />
        <span className="noesis-tick tr" />
        <span className="noesis-tick bl" />
        <span className="noesis-tick br" />
        <div className={styles.artInner}>
          <IpfsImage
            width={ART_BOX.full}
            uri={image ?? ''}
            alt={alt}
            className={`noesis-art ${styles.art}`}
            loading="eager"
            testId="token-art"
            fallback={
              <div className={styles.artGlyph} data-testid="token-art">
                ✦
              </div>
            }
          />
        </div>
      </div>
    </div>
  )
}

/**
 * The alignment honesty line. It claims the RATIO and neither the destination nor the source.
 *
 * It used to say "19% of every resale", which was wrong twice: no royalty standard is implemented
 * anywhere in `contracts/src` (`royaltyInfo`/ERC2981 appear in none of it), and a token page knows
 * its vault's NAME and not its `vaultType()`, so naming a source picks a family blind. See
 * `lib/vaults/alignmentWording`.
 */
function AlignmentLine({ vaultName }: { vaultName?: string | undefined }) {
  return (
    <p className={styles.alignLine} data-testid="token-alignment-law">
      <span aria-hidden>▪ </span>
      {alignmentLawSentence(vaultName || 'its alignment vault')}
    </p>
  )
}

function Erc404Token({ instance, id, collectionName, creator, vaultName }: TokenProps) {
  const chainId = useCollectionChainId()
  const slug = useCollectionSlug()
  const client = usePublicClient({ chainId: forkChainId })
  const { address: connected } = useAccount()
  const { data: mirror } = useReadErc404BondingInstanceMirrorErc721({
    address: instance,
    chainId: forkChainId,
  })

  const { data, isPending, isError } = useQuery({
    queryKey: ['erc404-token', mirror ?? null, id.toString()],
    enabled: !!client && !!mirror,
    staleTime: 30_000,
    queryFn: async (): Promise<{ image: string | undefined; owner: `0x${string}` | undefined }> => {
      if (!client || !mirror) return { image: undefined, owner: undefined }
      const base = { address: mirror, abi: mirrorErc721Abi } as const
      const [uriRes, ownerRes] = await client.multicall({
        allowFailure: true,
        contracts: [
          { ...base, functionName: 'tokenURI', args: [id] },
          { ...base, functionName: 'ownerOf', args: [id] },
        ],
      })
      const tokenURI = uriRes.status === 'success' ? uriRes.result : ''
      const owner = ownerRes.status === 'success' ? ownerRes.result : undefined
      const meta = tokenURI
        ? jsonOrNull(await fetchJson<{ image?: string; name?: string }>(tokenURI))
        : null
      return { image: meta?.image, owner }
    },
  })

  if (isPending) return <StateBlock variant="loading">hanging the work…</StateBlock>
  if (isError)
    return (
      <StateBlock variant="error">
        couldn&apos;t load token — no response from the network.
      </StateBlock>
    )

  return (
    <article className={styles.wall}>
      <FramedArt image={data?.image} alt={`${collectionName} #${id.toString()}`} />
      <div className={styles.placard}>
        <p className={styles.artist}>{creator ? truncateAddress(creator) : collectionName}</p>
        <h1 className={styles.title}>
          {collectionName} <span className={styles.tokenId}>#{id.toString()}</span>
        </h1>
        <ShareLink url={canonicalShareUrl(collectionRoutePath(chainId, slug, `/token/${id}`))} />

        <dl className={styles.label}>
          <div className={styles.labelRow}>
            <dt>Standard</dt>
            <dd>ERC-404</dd>
          </div>
          {data?.owner && (
            <div className={styles.labelRow}>
              <dt>Owner</dt>
              <dd>
                <Link href={`/profile/${data.owner}`} className={styles.inlineLink}>
                  {truncateAddress(data.owner)}
                </Link>
              </dd>
            </div>
          )}
        </dl>

        <div className={styles.acquire}>
          <CollectionBackLink instance={instance} collectionName={collectionName} />
          <AlignmentLine vaultName={vaultName} />
        </div>
      </div>

      {/* Holder-side metadata controls (unlock / pin) — only for the connected wallet
          that owns THIS token; self-hides when the collection has no overlay module wired. */}
      {connected && data?.owner && connected.toLowerCase() === data.owner.toLowerCase() && (
        <MetadataHolderPanel instance={instance} id={id} holder={connected} />
      )}
    </article>
  )
}

function Erc721Token({ instance, id, collectionName, creator, vaultName }: TokenProps) {
  const chainId = useCollectionChainId()
  const slug = useCollectionSlug()
  const client = usePublicClient({ chainId: forkChainId })
  const nowSec = useNowSec()
  const queryClient = useQueryClient()
  const { isOwner } = useOwnerGate(instance)
  // The instance-level auction config (bidIncrement etc.) the inline bid form needs (N13).
  const { data: auctionsData } = useAuctions(instance)

  const { data, isPending, isError, refetch } = useQuery({
    // NB: do NOT key on nowSec — the auction read is time-independent; deriveAuctionState(a, nowSec)
    // below recomputes the badge each tick without refetching the contract every second.
    queryKey: ['erc721-token', instance, id.toString()],
    enabled: !!client,
    staleTime: 15_000,
    queryFn: async () => {
      if (!client) throw new Error('no client')
      const auction = await client.readContract({
        address: instance,
        abi: erc721AuctionInstanceAbi,
        functionName: 'getAuction',
        args: [Number(id)],
      })
      const meta = auction.tokenURI
        ? jsonOrNull(await fetchJson<{ image?: string; name?: string }>(auction.tokenURI))
        : null
      return { auction, image: meta?.image, name: meta?.name }
    },
  })

  const { data: bids } = useBidHistory(instance, data ? id : undefined)

  if (isPending) return <StateBlock variant="loading">hanging the work…</StateBlock>
  if (isError || !data)
    return (
      <StateBlock variant="error">
        couldn&apos;t load token — no response from the network.
      </StateBlock>
    )

  const a = data.auction
  const state = deriveAuctionState(
    {
      startTime: BigInt(a.startTime),
      endTime: BigInt(a.endTime),
      highBidder: a.highBidder,
      settled: a.settled,
    },
    nowSec,
  )
  const hasBidder = a.highBidder.toLowerCase() !== '0x0000000000000000000000000000000000000000'
  const title = data.name || `${collectionName} #${id.toString()}`

  // Reconstruct the ActiveAuction the inline action needs from this token's getAuction struct — same
  // shape useAuctions builds (line is display-only and unused by the action). (N13)
  const activeAuction: ActiveAuction = {
    line: 0,
    tokenId: id,
    tokenURI: a.tokenURI,
    minBid: a.minBid,
    highBid: a.highBid,
    highBidder: a.highBidder,
    startTime: BigInt(a.startTime),
    endTime: BigInt(a.endTime),
    settled: a.settled,
  }
  const refetchAuction = () => {
    void refetch()
    void queryClient.invalidateQueries({ queryKey: ['erc721-bids', instance, id.toString()] })
  }

  return (
    <article className={styles.wall}>
      <FramedArt image={data.image} alt={title} />
      <div className={styles.placard}>
        <p className={styles.artist}>{creator ? truncateAddress(creator) : collectionName}</p>
        <h1 className={styles.title}>
          {data.name || collectionName} <span className={styles.tokenId}>#{id.toString()}</span>
        </h1>
        <ShareLink url={canonicalShareUrl(collectionRoutePath(chainId, slug, `/token/${id}`))} />

        <dl className={styles.label}>
          <div className={styles.labelRow}>
            <dt>Standard</dt>
            <dd>ERC-721 · auction</dd>
          </div>
          <div className={styles.labelRow}>
            <dt>State</dt>
            <dd>{state}</dd>
          </div>
          {hasBidder && (
            <div className={styles.labelRow}>
              <dt>{state === 'settled' ? 'Winner' : 'Top bidder'}</dt>
              <dd>
                <Link href={`/profile/${a.highBidder}`} className={styles.inlineLink}>
                  {truncateAddress(a.highBidder)}
                </Link>
              </dd>
            </div>
          )}
        </dl>

        {/* Provenance — the acquisition record. On an auction piece, the bid history IS the
            custody record; shown as fact (price + actor), newest first. */}
        {bids.length > 0 && (
          <div className={styles.sec} data-testid="token-bid-history">
            <p className={styles.secHead}>Provenance — bids</p>
            <div className="noesis-prov">
              {bids.slice(0, 10).map((b, i) => (
                <div className="p" key={`${b.blockNumber}-${i}`}>
                  <span className="ev">Bid</span>
                  <span className="val" title={formatPriceTitle(b.amount)}>
                    {formatPrice(b.amount)}
                  </span>
                  <span className="who">{truncateAddress(b.bidder)}</span>
                  <span className="when">—</span>
                </div>
              ))}
            </div>
          </div>
        )}

        <div className={styles.acquire} id="bid">
          <div className={styles.priceRow}>
            <span className={styles.priceLabel}>{hasBidder ? 'High bid' : 'Min bid'}</span>
            <span
              className={styles.price}
              title={formatPriceTitle(hasBidder ? a.highBid : a.minBid)}
            >
              {formatPrice(hasBidder ? a.highBid : a.minBid)}
            </span>
          </div>
          {/* N13: bid (and settle/reclaim) INLINE on the token page — the same auction action the
              collection page uses, without duplicating the card's art/stats. */}
          {auctionsData?.config && (
            <AuctionAction
              instance={instance}
              auction={activeAuction}
              config={auctionsData.config}
              state={state}
              isOwner={isOwner}
              refetch={refetchAuction}
            />
          )}
          <Link href={collectionRoutePath(chainId, slug)} className={styles.bidLink}>
            View the collection →
          </Link>
          <AlignmentLine vaultName={vaultName} />
        </div>
      </div>

      {/* Mobile: the acquire action stays in thumb reach — jumps to the inline bid form. */}
      <MintBar
        price={
          <span title={formatPriceTitle(hasBidder ? a.highBid : a.minBid)}>
            {formatPrice(hasBidder ? a.highBid : a.minBid)}
          </span>
        }
        sub={hasBidder ? 'high bid' : 'min bid'}
        action={<a href="#bid">{state === 'active' ? 'Bid' : 'View'}</a>}
      />
    </article>
  )
}

function EditionNote({
  instance,
  collectionName,
}: {
  instance: `0x${string}`
  collectionName: string
}) {
  return (
    <div className={styles.detail}>
      <p className={styles.note} data-testid="token-art">
        this collection&apos;s tokens are editions — they have no per-token NFT art.
      </p>
      <CollectionBackLink instance={instance} collectionName={collectionName} />
    </div>
  )
}
