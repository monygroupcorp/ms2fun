import { defineConfig, devices } from '@playwright/test'
import { e2eAppPort } from './scripts/dev-chain/app-port'

/**
 * E2E config. Test tags:
 * - untagged: fork-independent (shell/navigation).
 * - `@fork`: needs the local anvil fork with the platform contracts deployed. These read
 *   LOCALLY-DEPLOYED contracts (MasterRegistry, QueryAggregator), so any fork works. The port is
 *   `ANVIL_PORT` (`:8545` unset), the one variable the whole mainnet channel follows — export it
 *   for the dev server and this run together, or the page and the wallet fixture drive two forks.
 *   The dev server's port follows it too (`scripts/dev-chain/app-port.ts`): `:5173` on `:8545`,
 *   `5173+n` on `8545+n`, or `E2E_PORT` when set. The run starts its own server there and fails if
 *   the port is already held rather than attaching to a server it did not start, which may be
 *   another checkout's, proxying another fork. `E2E_REUSE_SERVER=1` attaches on purpose.
 * - `@archive`: additionally reads FORKED-MAINNET state (the EXEC404 fossil + its V2 pool). Requires
 *   an ARCHIVE-capable fork RPC — a non-archive public RPC 403s on cold mainnet storage as the fork
 *   ages. Run it with `pnpm test:e2e:archive`; the default `pnpm test:e2e`
 *   excludes it via `--grep-invert @archive` (set in package.json so opt-in isn't blocked here).
 */
const port = e2eAppPort()

export default defineConfig({
  testDir: './e2e',
  // Every @fork spec writes to the same fork, most from the same anvil account: two at once race
  // that account's nonce and read each other's state, so the suite runs one spec at a time.
  workers: 1,
  use: { baseURL: `http://localhost:${port}` },
  webServer: {
    command: `pnpm dev --port ${port} --strictPort`,
    url: `http://localhost:${port}`,
    // The HMR client dials this port back; left at vite's 5173 it would reach another server.
    env: { APP_DEV_PORT: String(port) },
    reuseExistingServer: process.env.E2E_REUSE_SERVER === '1',
    timeout: 60_000,
  },
  projects: [{ name: 'chromium', use: { ...devices['Desktop Chrome'] } }],
})
