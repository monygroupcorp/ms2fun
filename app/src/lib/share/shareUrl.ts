/**
 * The canonical, cardable URL for a drop's share button — always the card host's own URL for the
 * route, never `window.location.href`.
 *
 * The card host is not the host that serves the app. The app is served as a hash-routed IPFS pin
 * (see `scripts/ipfs-dist/RUNBOOK.md`), on purpose, because a public gateway has no SPA fallback;
 * every in-app link there is a `.../#/:chainId/:slug` url, and a fragment never reaches a server,
 * so no scraper can ever card a route on that host. The card host is a separate origin that runs
 * `functions/[[path]].ts`: it answers a scraper on the plain path `/:chainId/:slug` with that
 * drop's own tags. So the share button hands out that origin plus the route's plain path,
 * regardless of which build the visitor is looking at the page from.
 *
 * This is deliberately NOT `VITE_PUBLIC_ORIGIN` (`./origin.ts`): that names the host serving the
 * build, which the static, site-wide card in `index.html` points at, and on the pin that host is
 * the one that cannot card a route.
 */

/** The deployment-config key that overrides the default card host. */
export const SHARE_ORIGIN_ENV_KEY = 'VITE_SHARE_ORIGIN'

/** The brand domain, which runs the per-drop card Function. */
export const DEFAULT_SHARE_ORIGIN = 'https://ms2.fun'

/** A bare http(s) origin, or null for anything else (a path, a query, a non-http scheme). */
function parseOrigin(raw: string | undefined): string | null {
  const value = raw?.trim() ?? ''
  if (value === '') return null
  let url: URL
  try {
    url = new URL(value)
  } catch {
    return null
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return null
  if (url.pathname !== '/' || url.search !== '' || url.hash !== '') return null
  return url.origin
}

/**
 * `pathname` is the route's own path (e.g. from `collectionRoutePath`), already leading with `/`.
 * `VITE_SHARE_ORIGIN` unset or unusable falls back to `DEFAULT_SHARE_ORIGIN` rather than throwing
 * in front of a visitor.
 */
export function canonicalShareUrl(pathname: string): string {
  const origin = parseOrigin(import.meta.env[SHARE_ORIGIN_ENV_KEY]) ?? DEFAULT_SHARE_ORIGIN
  return `${origin}${pathname}`
}
