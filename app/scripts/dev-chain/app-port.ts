/**
 * The app dev server's port for an e2e run, resolved from E2E_PORT or, unset, from ANVIL_PORT.
 *
 * A `@fork` spec drives one chain from two sides: the page reads it through the dev server's
 * `/__rpc/mainnet` proxy, and the wallet fixture signs on it directly. Both have to name the same
 * fork. With the server pinned at `:5173` and reused, a run on `ANVIL_PORT=8611` would attach to
 * whatever server already held `:5173` — another checkout's, proxying another fork — and mine its
 * transactions on one chain while awaiting receipts on the other.
 *
 * Keying the server's port to the fork's makes each channel its own server: `:8545` (the default)
 * keeps `:5173`, and `ANVIL_PORT=8545+n` gets `5173+n`. E2E_PORT overrides that outright.
 */

import { DEFAULT_ANVIL_PORT, resolveAnvilPort } from './anvil-port'

export const DEFAULT_APP_PORT = 5173

/** Resolves the port from raw env values. Exported for the test; callers want {@link e2eAppPort}. */
export function resolveE2eAppPort(env: { E2E_PORT?: string; ANVIL_PORT?: string }): number {
  const raw = env.E2E_PORT
  if (raw !== undefined && raw !== '') {
    if (!/^\d+$/.test(raw) || Number(raw) < 1 || Number(raw) > 65535) {
      throw new Error(`E2E_PORT must be a port number between 1 and 65535, got '${raw}'`)
    }
    return Number(raw)
  }
  const port = DEFAULT_APP_PORT + resolveAnvilPort(env.ANVIL_PORT) - DEFAULT_ANVIL_PORT
  if (port < 1 || port > 65535) {
    throw new Error(
      `ANVIL_PORT=${env.ANVIL_PORT} puts the dev server on ${port}, outside 1..65535; set E2E_PORT`,
    )
  }
  return port
}

/** The port this e2e run's dev server listens on. */
export function e2eAppPort(): number {
  return resolveE2eAppPort(process.env)
}
