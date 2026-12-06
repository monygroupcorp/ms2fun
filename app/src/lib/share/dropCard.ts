/**
 * Pure logic for a per-drop share card: which path is a drop link, and what tag values it cards —
 * split out of `functions/[[path]].ts` so it is covered by vitest rather than only by a build that
 * happened to run against a live chain. Nothing here reads the chain, fetches metadata, or touches
 * `env` — it is a pathname in, a resolved (title, description, image) in, a tag map out.
 *
 * Route shapes mirror `app/src/routes/CollectionPage.tsx`'s three chain-scoped routes
 * (chain-scoped-slug-routes noesis-079): `/:chainId/:slug`, `/:chainId/:slug/edition/:id`,
 * `/:chainId/:slug/token/:id`.
 */
import type { CardTag } from './card'

export type DropRouteKind = 'collection' | 'edition' | 'token'

/** Discriminated on `kind` so a caller narrowing on it also narrows `tokenId` — no `edition`/
 * `token` branch has to assert its way past an optional field the `collection` branch lacks. */
export type DropRoute =
  | { chainId: number; slug: string; kind: 'collection' }
  | { chainId: number; slug: string; kind: 'edition' | 'token'; tokenId: bigint }

const DROP_PATH = /^\/(\d+)\/([^/]+)(?:\/(edition|token)\/(\d+))?\/?$/

/**
 * Parse a request path into a drop route, or `null` for anything that is not one — including a
 * slug typed with uppercase letters (`CollectionPage`'s `case-redirect`: the canonical route is
 * already lower-case, so a mixed-case path is a client-side redirect to it, not a card target in
 * its own right — carding the redirect's destination is what the next request to the lower-cased
 * path does).
 */
export function parseDropRoute(pathname: string): DropRoute | null {
  const match = DROP_PATH.exec(pathname)
  if (!match) return null
  const [, rawChainId, slug, suffix, rawId] = match
  // Both groups are mandatory in the pattern — always present when `match` is non-null — but
  // `exec`'s type cannot express that correlation, so this is a type guard, not a real runtime path.
  if (rawChainId === undefined || slug === undefined) return null
  if (slug !== slug.toLowerCase()) return null
  const chainId = Number(rawChainId)
  if (suffix === undefined) return { chainId, slug, kind: 'collection' }
  if (rawId === undefined) return null // mandatory alongside `suffix`; same type-guard note as above
  return { chainId, slug, kind: suffix as 'edition' | 'token', tokenId: BigInt(rawId) }
}

export interface DropCardInput {
  /** Bare origin (scheme + host[:port]), no trailing slash — what `og:url` is built against. */
  origin: string
  /** The request pathname, exactly as the route was parsed from. */
  pathname: string
  title: string
  description?: string | undefined
  /** An already-resolved, fetchable image URL — this module does no IPFS/gateway resolution. */
  imageUrl?: string | undefined
  /** Rendered for display (e.g. `truncateAddress`'s output) — not an address to validate. */
  creator?: string | undefined
}

/**
 * The tag overrides for one drop, to hand to `substituteCardTags`. Pure string composition only:
 * callers supply already-resolved, already-safe-to-display values (name/description/image/creator
 * coming off the chain or IPFS are untrusted strings, but escaping them is `substituteCardTags`'s
 * job, done once, at the one place they reach markup — not duplicated here).
 */
export function buildDropCardOverrides(input: DropCardInput): Partial<Record<CardTag, string>> {
  const description = input.creator
    ? `by ${input.creator}${input.description ? ` — ${input.description}` : ''}`
    : input.description
  const overrides: Partial<Record<CardTag, string>> = {
    'og:title': input.title,
    'og:url': `${input.origin}${input.pathname}`,
    'twitter:title': input.title,
  }
  if (description) {
    overrides['og:description'] = description
    overrides['twitter:description'] = description
  }
  if (input.imageUrl) {
    overrides['og:image'] = input.imageUrl
    overrides['twitter:image'] = input.imageUrl
    overrides['og:image:alt'] = input.title
    // Only upgraded when there IS a drop-specific image — a card with no art is the site mark at
    // its declared 512x512, which `summary` (not `_large_image`) is sized for.
    overrides['twitter:card'] = 'summary_large_image'
  }
  return overrides
}
