/**
 * @fork — write-path walk of the vault-family venue picker (docs/design/vault-families.md).
 *
 * Drives the REAL stepped launch wizard with an injected, auto-signing anvil wallet to prove the
 * alignment step renders the two-level picker:
 *   - Level 1: the community (alignment target).
 *   - Level 2: that community's vaults, grouped by economic family off on-chain `vaultType()` —
 *     Yield ⇒ Aave, Liquidity ⇒ Uniswap V4 / ZAMM (both deployed + liquidity-ready on the fork). The
 *     retired Cypher venue is asserted ABSENT, so a picker that starts offering it again fails here
 *     rather than at create time.
 * Then it creates an ERC-1155 collection aligned to the Uniswap V4 venue and asserts on-chain (via
 * viem) that the bound vault is actually a `UniswapV4LP` vault — i.e. picking a venue produced a
 * working create tx bound to the venue the creator chose.
 *
 * Needs the local fork up + deployed (`pnpm chain:fork` then `pnpm chain:deploy`). Run via
 * `pnpm test:e2e` (tagged @fork, not @archive — it only reads locally-deployed contracts).
 */
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createPublicClient, http, type Address } from 'viem'
import { test, expect, connectWallet, ANVIL_RPC } from './fixtures/anvilWallet'

const forkChain = {
  id: 1337,
  name: 'anvil-fork',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [ANVIL_RPC] } },
} as const

// Read the locally-deployed MasterRegistry from the deploy-generated config (the spec body runs in
// Node; importing the JSON via ESM would need an import attribute Playwright's transform lacks).
const deployment = JSON.parse(
  readFileSync(
    fileURLToPath(new URL('../src/config/local-deployment.json', import.meta.url)),
    'utf8',
  ),
) as {
  contracts: { MasterRegistryV1: Address; ERC1155Factory: Address }
}
const MASTER_REGISTRY = deployment.contracts.MasterRegistryV1

const REGISTRY_ABI = [
  {
    type: 'function',
    name: 'resolveName',
    stateMutability: 'view',
    inputs: [{ type: 'string' }],
    outputs: [{ type: 'address' }],
  },
  {
    type: 'function',
    name: 'getActiveVault',
    stateMutability: 'view',
    inputs: [{ type: 'address' }],
    outputs: [{ type: 'address' }],
  },
] as const
const VAULT_ABI = [
  {
    type: 'function',
    name: 'vaultType',
    stateMutability: 'pure',
    inputs: [],
    outputs: [{ type: 'string' }],
  },
  {
    type: 'function',
    name: 'isLiquidityReady',
    stateMutability: 'view',
    inputs: [],
    outputs: [{ type: 'bool' }],
  },
] as const

const client = createPublicClient({ chain: forkChain, transport: http(ANVIL_RPC) })

test('vault flavors: alignment step is a community → venue picker; Uniswap V4 binds a UniswapV4LP vault @fork', async ({
  page,
}) => {
  await page.goto('/launch')
  await connectWallet(page)

  // ── STEP 01 · Contract — ERC-1155 is the wizard default; its fields are all optional. ──
  const name = `E2E-Flavor-${Date.now()}`
  await page.getByRole('button', { name: /Continue/ }).click() // → Gating

  // ── STEP · Gating — leave open (skip). ──
  await page.getByRole('button', { name: /Continue/ }).click() // → Alignment

  // ── STEP · Alignment — community, then that community's venues. ──────────────
  // Venue buttons open with the venue's name and community cards with the community's, so the
  // anchored matches below cannot pick a card whose description mentions a venue.
  await page.getByRole('button', { name: /^Milady-Station-2/ }).click()
  const venues = page.getByRole('heading', { name: 'Vault for Milady-Station-2' }).locator('..')
  await expect(venues).toContainText('Yield')
  await expect(venues).toContainText('Liquidity')
  await expect(page.getByRole('button', { name: /^Aave / })).toBeVisible()
  await expect(page.getByRole('button', { name: /^Uniswap V4 / })).toBeVisible()
  await expect(page.getByRole('button', { name: /^ZAMM / })).toBeVisible()
  await expect(page.getByRole('button', { name: /^Cypher/ })).toHaveCount(0)

  // Pick Uniswap V4 (the workhorse venue) and continue.
  await page.getByRole('button', { name: /^Uniswap V4 / }).click()
  await page.getByRole('button', { name: /Continue/ }).click() // → Collection page

  // ── STEP · Collection page — a name is required to deploy. ──
  await page.locator('#cmf-name').fill(name)
  await page.getByRole('button', { name: /Continue/ }).click() // → Review & deploy

  // ── STEP · Review — the injected wallet auto-signs; ERC-1155 then offers a first edition. ──
  await page.getByRole('button', { name: 'Deploy collection' }).click()
  await page.getByRole('button', { name: 'Skip for now' }).click({ timeout: 30_000 })
  await page.waitForURL(new RegExp(`/1337/${name.toLowerCase()}$`), { timeout: 30_000 })
  const instance = (await client.readContract({
    address: MASTER_REGISTRY,
    abi: REGISTRY_ABI,
    functionName: 'resolveName',
    args: [name.toLowerCase()],
  })) as Address

  // ── On-chain — the bound vault is the Uni LP venue the creator picked. ──────
  const readVault = () =>
    client.readContract({
      address: MASTER_REGISTRY,
      abi: REGISTRY_ABI,
      functionName: 'getActiveVault',
      args: [instance],
    })
  await expect.poll(() => readVault().catch(() => '0x'), { timeout: 15_000 }).not.toBe('0x')
  const vault = (await readVault()) as Address

  expect(
    await client.readContract({ address: vault, abi: VAULT_ABI, functionName: 'vaultType' }),
  ).toBe('UniswapV4LP')
  expect(
    await client.readContract({ address: vault, abi: VAULT_ABI, functionName: 'isLiquidityReady' }),
  ).toBe(true)
})
