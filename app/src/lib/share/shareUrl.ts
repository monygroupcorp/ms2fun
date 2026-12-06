/**
 * The canonical, cardable URL for a drop's share button — always the brand's declared card-render
 * origin (`VITE_PUBLIC_ORIGIN`/`DEFAULT_PUBLIC_ORIGIN`, the exact value `index.html`'s `og:url` is
 * built from at build time, see `./origin.ts`), never `window.location.href`.
 *
 * Why this matters more than it would on an ordinary SPA: this app is ALSO published as a
 * hash-routed IPFS pin (noesis/per-drop-share-card clause 3 — see
 * `scripts/ipfs-dist/RUNBOOK.md`), on purpose, because a public gateway has no SPA fallback and a
 * fragment never reaches a server there — no scraper can ever card a route on that build, however
 * good the render host gets. `window.location.href` on that build is a `.../#/:chainId/:slug` url a
 * scraper cannot read even once the brand domain renders a per-drop card — the share button has to
 * hand out the brand domain's OWN url for the route instead, regardless of which build the visitor
 * is actually looking at the page from. On the brand-domain build itself this is a no-op: its own
 * `window.location.href` already names this same origin.
 */
import { DEFAULT_PUBLIC_ORIGIN, resolvePublicOrigin } from './origin'

/**
 * `pathname` is the route's own path (e.g. from `collectionRoutePath`), already leading with `/`.
 * `VITE_PUBLIC_ORIGIN` unset or unparseable falls back to `DEFAULT_PUBLIC_ORIGIN`
 * (`resolvePublicOrigin`'s own behaviour) rather than throwing in front of a visitor — a build-time
 * guard (`scripts/check-share-card.ts`, `vite.config.ts`'s `publicOrigin` plugin) is what refuses a
 * bad value before it ships.
 */
export function canonicalShareUrl(pathname: string): string {
  let origin: string
  try {
    origin = resolvePublicOrigin(import.meta.env.VITE_PUBLIC_ORIGIN)
  } catch {
    origin = DEFAULT_PUBLIC_ORIGIN
  }
  return `${origin}${pathname}`
}
