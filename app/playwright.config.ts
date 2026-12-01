import { defineConfig, devices } from '@playwright/test'

/**
 * E2E config. Test tags:
 * - untagged: fork-independent (shell/navigation).
 * - `@fork`: needs the local anvil fork with the platform contracts deployed. These read
 *   LOCALLY-DEPLOYED contracts (MasterRegistry, QueryAggregator), so any fork works. The port is
 *   `ANVIL_PORT` (`:8545` unset), the one variable the whole mainnet channel follows — export it
 *   for the dev server and this run together, or the page and the wallet fixture drive two forks.
 * - `@archive`: additionally reads FORKED-MAINNET state (the EXEC404 fossil + its V2 pool). Requires
 *   an ARCHIVE-capable fork RPC — a non-archive public RPC 403s on cold mainnet storage as the fork
 *   ages. Run it with `pnpm test:e2e:archive`; the default `pnpm test:e2e`
 *   excludes it via `--grep-invert @archive` (set in package.json so opt-in isn't blocked here).
 */
export default defineConfig({
  testDir: './e2e',
  // Every @fork spec writes to the same fork, most from the same anvil account: two at once race
  // that account's nonce and read each other's state, so the suite runs one spec at a time.
  workers: 1,
  use: { baseURL: 'http://localhost:5173' },
  webServer: {
    command: 'pnpm dev --port 5173 --strictPort',
    url: 'http://localhost:5173',
    reuseExistingServer: true,
    timeout: 60_000,
  },
  projects: [{ name: 'chromium', use: { ...devices['Desktop Chrome'] } }],
})
