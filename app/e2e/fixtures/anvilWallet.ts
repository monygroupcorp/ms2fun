/**
 * Injected-wallet fixture for write-path E2E against the local anvil fork.
 *
 * The app talks to wallets via wagmi's `injected()` connector, which reads `window.ethereum`. This
 * fixture injects a minimal EIP-1193 provider that:
 *   - reports a single account (anvil's default account #0 by default, or any parameterized account —
 *     see `adminTest` below);
 *   - proxies every other RPC method to anvil via a Node-side `exposeFunction` bridge, which avoids
 *     browser CORS entirely (the request leaves from Node, not the page origin).
 *
 * An account OTHER than an anvil default key isn't unlocked on the fork, so anvil can't sign its
 * `eth_sendTransaction` on its own — the Node-side setup below calls `anvil_impersonateAccount` on the
 * account before the test body runs (released via `anvil_stopImpersonatingAccount` in teardown), which
 * makes anvil sign for it without a real private key (precedent: `deploy.ts` + `target-requests.spec`
 * already impersonate ADMIN contract-side via viem; this does the same so the account can ALSO sign
 * through the injected browser wallet, driving admin actions through the real UI instead of raw viem).
 *
 * Use the exported `test`/`expect` from this module instead of '@playwright/test' in write-path specs.
 * The fork it talks to is the one `ANVIL_PORT` names — see {@link ANVIL_RPC}.
 */
import { appendFileSync } from 'node:fs'
import { test as base, expect } from '@playwright/test'
import { createTestClient, http, type Address } from 'viem'
import { anvilRpcUrl } from '../../scripts/dev-chain/anvil-port'

/** anvil default account #0 — funded with 10000 ETH and unlocked on the fork. */
export const TEST_ACCOUNT = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266' as const
/** The platform testing wallet (ADMIN) — owns the handed-over registries + every seeded instance
 *  (SeedAnvil.s.sol `_transferAdmin`). Not an anvil default key, so driving it through the injected
 *  browser wallet needs impersonation (see `adminTest`). */
export const ADMIN = '0x54EfD4549AE44bD03B2cCC1C72492CA9A3219C86' as const
/**
 * The fork's JSON-RPC endpoint, resolved from `ANVIL_PORT` through the same module `fork.sh`,
 * `chain:deploy`/`chain:check` and the dev server's `/__rpc/mainnet` proxy target read
 * (`scripts/dev-chain/anvil-port.ts`); unset, it is `:8545` as before.
 *
 * It has to follow that variable rather than pin a port. A `@fork` spec drives BOTH sides of the
 * same chain — the page reads through the dev server, which is on the moved port, while this
 * fixture impersonates and signs over this URL. Pinned at `:8545`, a run under
 * `ANVIL_PORT=8600 pnpm dev` wrote to whatever fork still held `:8545` while the page read `:8600`:
 * two chains, no error, assertions failing against state the test had never written.
 */
export const ANVIL_RPC = anvilRpcUrl()

const forkChain = {
  id: 1337,
  name: 'anvil-fork',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [ANVIL_RPC] } },
} as const

/**
 * Opt-in send ledger. With `WALK_LEDGER=<file>` set, every `eth_sendTransaction` the page makes
 * through the injected wallet is appended to that file as one JSON line: the target, the calldata's
 * selector, the hash anvil returned (or its error), the receipt's status, the page path it was
 * sent from and the test that sent it.
 * Only sends that leave the page are recorded, so the ledger is the set of contract writes the app
 * itself fired — not the deploy or seed scripts, and not a spec's own viem calls.
 * `scripts/walk-ledger.ts` reads it back against the walk manifest.
 *
 * The status is read here, at send time, because a spec that brackets a time warp in a snapshot
 * reverts the fork afterwards and takes the receipt with it.
 */
const WALK_LEDGER = process.env.WALK_LEDGER

/** Every ledger record still being written, across pages. */
const ledgerInFlight = new Set<Promise<void>>()

/** Resolves once every send made so far is in the ledger. A spec that is about to revert the fork
 *  waits on this, or the receipt a record reads could be gone before it is read. */
export async function ledgerSettled(): Promise<void> {
  await Promise.all([...ledgerInFlight])
}

async function rpc(method: string, params: unknown[]): Promise<unknown> {
  const resp = await fetch(ANVIL_RPC, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
  })
  return ((await resp.json()) as { result?: unknown }).result
}

async function recordSend(
  body: string,
  response: string,
  test: string,
  url: string,
): Promise<void> {
  const req = JSON.parse(body) as {
    method: string
    params?: Array<{ to?: string; data?: string; input?: string }>
  }
  if (req.method !== 'eth_sendTransaction') return
  const tx = req.params?.[0] ?? {}
  const res = JSON.parse(response) as { result?: string; error?: { message: string } }
  let status: string | null = null
  // anvil mines on send, so the receipt is normally there at once; a short wait covers the rest.
  for (let i = 0; res.result && status === null && i < 20; i++) {
    const receipt = (await rpc('eth_getTransactionReceipt', [res.result])) as {
      status?: string
    } | null
    if (receipt?.status) status = receipt.status === '0x1' ? 'success' : 'reverted'
    else await new Promise((r) => setTimeout(r, 100))
  }
  const line = {
    test,
    page: new URL(url).pathname,
    to: tx.to ?? null,
    selector: (tx.data ?? tx.input ?? '0x').slice(0, 10),
    hash: res.result ?? null,
    status,
    error: res.error?.message ?? null,
  }
  appendFileSync(WALK_LEDGER as string, `${JSON.stringify(line)}\n`)
}

const anvilTestClient = createTestClient({
  mode: 'anvil',
  chain: forkChain,
  transport: http(ANVIL_RPC),
})

/** Build a Playwright `test` whose injected wallet reports `account`. Impersonates on the anvil fork
 *  (setup) / releases (teardown) whenever `account` isn't the already-unlocked anvil default (#0). */
function makeWalletTest(who: Address | (() => Promise<Address>)) {
  return base.extend({
    // `runTest` is Playwright's fixture-use callback (renamed from the conventional `use` so the
    // react-hooks lint rule doesn't mistake it for React's `use` hook).
    page: async ({ page }, runTest, testInfo) => {
      // An address read from the chain (a target's payout address) is resolved per test.
      const account = typeof who === 'function' ? await who() : who
      const needsImpersonation = account.toLowerCase() !== TEST_ACCOUNT.toLowerCase()
      if (needsImpersonation) await anvilTestClient.impersonateAccount({ address: account })
      // A spec confirms a write from the chain, not from the page, so it can finish while the bridge
      // is still recording that write; teardown waits for every record to land.
      const ledgerWrites: Promise<void>[] = []

      try {
        // Node-side RPC bridge — no browser CORS because the fetch originates in Node.
        await page.exposeBinding('__anvilRpc', async (source, body: string): Promise<string> => {
          const resp = await fetch(ANVIL_RPC, {
            method: 'POST',
            headers: { 'content-type': 'application/json' },
            body,
          })
          const text = await resp.text()
          if (WALK_LEDGER) {
            const write = recordSend(body, text, testInfo.titlePath.join(' › '), source.page.url())
            ledgerWrites.push(write)
            ledgerInFlight.add(write)
            await write.finally(() => ledgerInFlight.delete(write))
          }
          return text
        })

        await page.addInitScript((account: string) => {
          let nextId = 1
          const listeners: Record<string, Array<(...a: unknown[]) => void>> = {}
          async function rpc(method: string, params: unknown[]): Promise<unknown> {
            if (method === 'eth_requestAccounts' || method === 'eth_accounts') return [account]
            if (method === 'wallet_requestPermissions')
              return [{ parentCapability: 'eth_accounts', caveats: [] }]
            if (
              method === 'wallet_switchEthereumChain' ||
              method === 'wallet_addEthereumChain' ||
              method === 'wallet_watchAsset'
            )
              return null
            const w = window as unknown as { __anvilRpc: (b: string) => Promise<string> }
            const raw = await w.__anvilRpc(
              JSON.stringify({ jsonrpc: '2.0', id: nextId++, method, params }),
            )
            const json = JSON.parse(raw) as {
              result?: unknown
              error?: { message: string; code: number }
            }
            if (json.error) {
              const e = new Error(json.error.message) as Error & { code: number }
              e.code = json.error.code
              throw e
            }
            return json.result
          }
          const provider = {
            isMetaMask: true,
            request: ({ method, params }: { method: string; params?: unknown[] }) =>
              rpc(method, params ?? []),
            on(event: string, cb: (...a: unknown[]) => void) {
              ;(listeners[event] ||= []).push(cb)
            },
            removeListener(event: string, cb: (...a: unknown[]) => void) {
              listeners[event] = (listeners[event] ?? []).filter((f) => f !== cb)
            },
          }
          ;(window as unknown as { ethereum: unknown }).ethereum = provider
        }, account)

        await runTest(page)
      } finally {
        await Promise.all(ledgerWrites)
        if (needsImpersonation) await anvilTestClient.stopImpersonatingAccount({ address: account })
      }
    },
  })
}

/** Injected wallet = anvil #0 (permissionless write paths). */
export const test = makeWalletTest(TEST_ACCOUNT)
/** Injected wallet = ADMIN, via anvil impersonation (owner-gated write paths). */
export const adminTest = makeWalletTest(ADMIN)
/** anvil default account #1 — funded and unlocked, owns nothing the seed made, and is on no allowlist. */
export const COLLECTOR = '0x70997970C51812dc3A010C7d01b50e0d17dc79C8' as const
/** Injected wallet = any address, impersonated on the fork (a target's payout address, an
 *  ambassador, a delegate), given outright or resolved from the chain when the test starts. */
export const walletTest = makeWalletTest
/** Injected wallet = anvil #1, for walks that change a wallet's own state (its profile, its sets)
 *  without touching an account other specs read. */
export const collectorTest = makeWalletTest(COLLECTOR)

export { expect }

/** Click CONNECT WALLET, then the (single) injected connector in the modal; wait until connected.
 *  Mobile-aware: at ≤1024px the top-bar nav (incl. the wallet) is hidden behind the MENU overlay, so
 *  open it first. */
export async function connectWallet(page: import('@playwright/test').Page): Promise<void> {
  const menuButton = page.getByRole('button', { name: 'open menu' })
  if (await menuButton.isVisible().catch(() => false)) await menuButton.click()
  // Connected = the wallet UI swaps CONNECT WALLET for the disconnect (⏏) control.
  const connected = page.getByRole('button', { name: 'disconnect wallet' }).first()
  const modal = page.getByRole('dialog', { name: 'Connect Wallet' })
  // A second page load in one test finds wagmi mid-reconnect: the button reads CONNECT WALLET, a
  // click opens the modal, and the reconnect settling re-renders the button and drops the modal with
  // it. So this converges rather than clicking once — open the modal, pick the injected connector,
  // and go round again until the wallet reads connected.
  await expect(async () => {
    if (await connected.isVisible()) return
    if (!(await modal.isVisible())) {
      await page.getByRole('button', { name: 'CONNECT WALLET' }).first().click({ timeout: 2_000 })
    }
    // The modal lists the generic injected connector; click the first connector button.
    await modal.locator('ul li button').first().click({ timeout: 2_000 })
    await expect(connected).toBeVisible({ timeout: 3_000 })
  }).toPass({ timeout: 20_000 })
}
