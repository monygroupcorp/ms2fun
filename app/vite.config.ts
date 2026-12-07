/// <reference types="vitest/config" />
import { execFileSync } from 'node:child_process'
import { copyFileSync } from 'node:fs'
import { resolve } from 'node:path'
import react from '@vitejs/plugin-react'
import { defineConfig, type Plugin } from 'vite'
import { VitePWA } from 'vite-plugin-pwa'
import { precacheGlobs } from './precache.globs'
import { resolveAnvilPort } from './scripts/dev-chain/anvil-port'
import {
  PUBLIC_ORIGIN_ENV_KEY,
  injectPublicOrigin,
  resolvePublicOrigin,
} from './src/lib/share/origin'

// --- Distribution target -----------------------------------------------------------------------
// One source tree, two build targets, selected by `VITE_DIST_TARGET` (see `pnpm build:ipfs`):
//
//   default   → ms2.fun. Server-backed static host, root-anchored (`base: '/'`), history routing,
//               service worker on. Unchanged by this file's IPFS branch.
//   'ipfs'    → the share-safe distribution: a content-addressed pin, served from under a gateway
//               path prefix (`/ipfs/<cid>/...`) at whatever origin fronts it. This target names no
//               host on purpose — 2026-09-10: it previously documented itself as "reached through
//               noesis.gwei.domains", which is a dead premise (that ENS-gateway front does not
//               resolve to an address we control and has been moved off). Where the pin is fronted
//               is still open; the target does not depend on the answer, and hash routing is what
//               makes that true — a copied link resolves at any origin with no host rewrite rule,
//               which is what took the origin block off share links. Under the prefix:
//                 * `base: './'`   — every emitted asset URL is relative to the document.
//                 * hash routing   — see `src/App.tsx`; a public gateway has no SPA fallback, so a
//                                    history-mode deep link is a 404 from the gateway itself.
//                 * no service worker — a Workbox precache installed under one CID's scope
//                   outlives a contenthash repoint, which is a stale-pin trap on a distribution
//                   whose whole update mechanism is "publish a new CID". The ms2.fun target keeps
//                   the SW, where a deploy replaces the bytes at a stable URL.
//               Output goes to `dist/ipfs/` (inside the already-ignored `dist/`, so build output
//               never reaches git, prettier or eslint), packaged by `scripts/ipfs-dist/pack.ts`.
const isIpfsTarget = process.env.VITE_DIST_TARGET === 'ipfs'

// Build identity. The pinned distribution is repointed on its own cadence, so it can lag ms2.fun;
// stamping the commit into BOTH builds makes that skew observable from a bug report instead of
// guessed at. Read once at config time and inlined via `define`, which keeps the value constant
// for a given commit — the CAR/CID packaging depends on the build being reproducible.
function buildCommit(): string {
  if (process.env.VITE_BUILD_COMMIT) return process.env.VITE_BUILD_COMMIT
  try {
    return execFileSync('git', ['rev-parse', '--short', 'HEAD'], {
      cwd: import.meta.dirname,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim()
  } catch {
    // A tarball export or a CI checkout without git history still has to build.
    return 'unknown'
  }
}

// Share-card origin. `index.html`'s og:/twitter: tags have to name an absolute
// origin — a scraper fetches them with no page context — and that origin used to be typed into the
// markup three times. It was typed wrong: it named an ENS-gateway front that answers 404 and is not
// ours, so a shared link rendered a title beside a picture nobody could fetch, and the card guard
// could not see it (it knows structure and same-origin consistency, never an origin string).
//
// So the origin is deployment config. This substitutes it at every site from one value, which is
// what makes the origin split the guard checks for unreachable by editing markup, and it throws
// rather than emitting a card that points somewhere nobody chose — see `src/lib/share/origin.ts`.
// It runs in `serve` too, so the dev page carries the same card the build emits rather than a raw
// placeholder, and `enforce: 'pre'` puts it ahead of vite's own `%KEY%` env substitution, whose
// behaviour for an unset key is to leave the token in place.
function publicOrigin(): Plugin {
  const origin = resolvePublicOrigin(process.env[PUBLIC_ORIGIN_ENV_KEY])
  return {
    name: 'public-origin',
    enforce: 'pre',
    transformIndexHtml: {
      order: 'pre',
      handler: (html) => injectPublicOrigin(html, origin),
    },
  }
}

// GitHub Pages / static-host SPA fallback: mirrors the built index.html to 404.html so a host that
// answers unknown paths with its own 404 page serves the app shell (and its og:/twitter: tags)
// instead. Build-only — a dev server has no 404.html convention to satisfy. Copies the *emitted*
// file (hashed asset URLs already rewritten), not the source, and resolves the output directory
// from the resolved config rather than hardcoding `dist`.
function spaFallback404(): Plugin {
  let outDir = 'dist'
  let root = process.cwd()
  return {
    name: 'spa-fallback-404',
    apply: 'build',
    configResolved(config) {
      root = config.root
      outDir = config.build.outDir
    },
    closeBundle() {
      const resolvedOutDir = resolve(root, outDir)
      copyFileSync(resolve(resolvedOutDir, 'index.html'), resolve(resolvedOutDir, '404.html'))
    },
  }
}

// Same-origin proxy for the two local anvil dev channels (`scripts/dev-chain/README.md`,
// `scripts/dev-chain/SEPOLIA-CHANNEL.md`). The page's CSP is `connect-src 'self' ...` with no
// loopback entry (`index.html` is untouched by this file), and Chrome now gates a page fetching
// loopback cross-origin behind a Local Network Access permission prompt. A same-origin path is
// covered by `'self'` and is exempt from that gate, and it keeps working when the app is opened
// from another machine (the proxy target is server-side, so it stays `localhost` regardless of
// which host served the page). Dev-server-only: `server.proxy`/`preview.proxy` exist only under
// `serve`/`preview`, never in the emitted build, so the IPFS/prod artifact is untouched.
// `rewrite` strips the `/__rpc/<channel>` prefix: anvil's JSON-RPC server answers only at `/`,
// so forwarding the prefixed path through unrewritten 404s at the target (verified live).
// The mainnet channel's port follows ANVIL_PORT — the same variable `scripts/dev-chain/fork.sh`
// reads — so a channel started elsewhere is still reachable from the page without editing this
// file. Unset, the target is `:8545` as before. (The dev server reads it at startup, so a changed
// ANVIL_PORT needs a restart.) The Sepolia channel's port is fixed and does not follow it.
const devChainProxy = {
  '/__rpc/mainnet': {
    target: `http://localhost:${resolveAnvilPort(process.env.ANVIL_PORT)}`,
    changeOrigin: true,
    rewrite: (path: string) => path.replace(/^\/__rpc\/mainnet/, ''),
  },
  '/__rpc/sepolia': {
    target: 'http://localhost:8546',
    changeOrigin: true,
    rewrite: (path: string) => path.replace(/^\/__rpc\/sepolia/, ''),
  },
}

export default defineConfig({
  // `/` reproduces the pre-existing default for ms2.fun; `./` makes every emitted URL relative to
  // the document so the build survives a gateway's `/ipfs/<cid>/` path prefix.
  base: isIpfsTarget ? './' : '/',
  // `__BUILD_COMMIT__` is a define (a constant of the build, not of the environment). The routing
  // mode is deliberately NOT a define: it is read from `import.meta.env.VITE_DIST_TARGET` at render
  // time so the routing-mode matrix in `src/ipfs-routing.test.tsx` can exercise both modes in one
  // suite instead of asserting against whichever one the test run happened to be compiled for.
  // `__ANVIL_PORT__` carries the dev channel's port into the bundle so the local chain's DECLARED
  // rpc (`src/lib/chains.ts`) names the port the fork actually listens on. That URL is handed to a
  // WALLET (`wallet_addEthereumChain`, `WrongNetworkBanner`'s manual fallback), which cannot use
  // the same-origin proxy below, so it is the one place the port has to be absolute in the page.
  // A define rather than `import.meta.env`: `ANVIL_PORT` is the scripts' own variable name, not a
  // `VITE_`-prefixed one, and reading it here keeps the page and the proxy on one value.
  define: {
    __BUILD_COMMIT__: JSON.stringify(buildCommit()),
    __ANVIL_PORT__: JSON.stringify(resolveAnvilPort(process.env.ANVIL_PORT)),
  },
  ...(isIpfsTarget ? { build: { outDir: 'dist/ipfs', emptyOutDir: true } } : {}),
  plugins: [
    react(),
    publicOrigin(),
    spaFallback404(),
    // Service worker for the app shell (ADR-0010). A static/IPFS client reloads a lot; Workbox
    // precaches the built JS/CSS/HTML so repeat loads paint instantly (and work offline) instead of
    // re-fetching the bundle from a gateway. Content-addressed hosting makes this safe: a new deploy
    // is a new CID/URL, so there's no stale-cache-across-deploys problem; `autoUpdate` swaps in a new
    // SW the moment one is served. `manifest: false` — this is app-shell caching, not an installable
    // PWA (no icon set yet); add a manifest + 192/512 icons later if we want install.
    //
    // OFF in the IPFS target (see the target notes at the top of this file): a precache installed
    // under one CID's scope survives a contenthash repoint, so the pinned site would keep serving
    // the release it first cached.
    ...(isIpfsTarget
      ? []
      : [
          VitePWA({
            registerType: 'autoUpdate',
            injectRegister: 'auto',
            includeAssets: [
              'favicon.svg',
              'favicon-16.png',
              'favicon-32.png',
              'apple-touch-icon.png',
            ],
            manifest: {
              name: 'noesis',
              short_name: 'noesis',
              description:
                'noesis — onchain alignment launchpad. Every curated release is bound to the community that inspired it and pays it 19%, at a ratio nobody can change.',
              theme_color: '#0a0a0a',
              background_color: '#0a0a0a',
              display: 'standalone',
              start_url: '/',
              icons: [
                { src: 'icon-192.png', sizes: '192x192', type: 'image/png' },
                { src: 'icon-512.png', sizes: '512x512', type: 'image/png' },
                {
                  src: 'icon-maskable-512.png',
                  sizes: '512x512',
                  type: 'image/png',
                  purpose: 'maskable',
                },
              ],
            },
            workbox: {
              ...precacheGlobs,
              navigateFallback: 'index.html', // SPA: unknown routes serve the cached shell (wouter routes client-side)
              cleanupOutdatedCaches: true,
            },
            devOptions: { enabled: false }, // SW only in production build; dev server is untouched
          }),
        ]),
  ],
  // Dev over Tailscale (walking the app from another machine): allow any host and let the HMR
  // client dial the same host:port it loaded from, so the live-reload WebSocket upgrades cleanly
  // instead of logging "Connection header did not include 'upgrade'". Dev-only. `APP_DEV_PORT` moves
  // it with the server when the e2e run starts one off 5173 (see `scripts/dev-chain/app-port.ts`).
  server: {
    host: true,
    allowedHosts: true,
    hmr: { clientPort: Number(process.env.APP_DEV_PORT || 5173) },
    proxy: devChainProxy,
    // `src/lib/vaults/acquireVenues.test.ts` reads the registry interface out of the contracts tree
    // so the app's venue-label mirror is pinned to the enum it mirrors rather than to a copy of it.
    // `src/lib/metadata/artService.contract.test.ts` reads `services/art/` the same way, so the
    // width rungs the app asks for and the ones that service will serve cannot drift apart silently.
    // Vite refuses to load a file outside the project root unless it is allowed here, and that
    // refusal reaches the test runner too. Scoped to trees that ship in this repository already.
    fs: {
      allow: ['.', resolve(__dirname, '../contracts/src'), resolve(__dirname, '../services/art')],
    },
  },
  preview: {
    proxy: devChainProxy,
  },
  resolve: {
    alias: { '@': resolve(__dirname, 'src') },
  },
  test: {
    environment: 'jsdom',
    setupFiles: './src/test/setup.ts',
    include: ['src/**/*.test.{ts,tsx}', 'scripts/**/*.test.{ts,tsx}'],
    css: true,
  },
})
