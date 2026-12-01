/**
 * @fork — write-path walk of the vault-flavors family → venue picker (vault-flavors.md, exit #3).
 *
 * Drives the REAL stepped launch wizard with an injected, auto-signing anvil wallet to prove the
 * alignment step renders the target-first picker's level 2 grouped off on-chain `vaultType()`:
 *   - Level 1: pick a community target (MS2 — seeded with every venue deployed).
 *   - Level 2: that target's vaults, grouped family → venue — Yield ⇒ Aave, Liquidity ⇒
 *     Uniswap V4 / ZAMM (both deployed + liquidity-ready on the fork). The retired Cypher venue is
 *     asserted ABSENT, so a picker that starts offering it again fails here rather than at create
 *     time.
 * Then it creates an ERC-1155 collection aligned to the Liquidity → Uniswap V4 venue and asserts on
 * -chain (via viem) that the bound vault is actually a `UniswapV4LP` vault — i.e. picking a venue
 * produced a working create tx bound to the venue the creator chose.
 *
 * Needs the local fork up + deployed (`pnpm chain:fork` then `pnpm chain:deploy`). Run via
 * `pnpm test:e2e` (tagged @fork, not @archive — it only reads locally-deployed contracts).
 */
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createPublicClient, http, type Address } from 'viem'
import { test, expect, connectWallet, ANVIL_RPC, TEST_ACCOUNT } from './fixtures/anvilWallet'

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
  deployBlock: number
  contracts: { MasterRegistryV1: Address; ERC1155Factory: Address }
}
const MASTER_REGISTRY = deployment.contracts.MasterRegistryV1
const DEPLOY_BLOCK = BigInt(deployment.deployBlock)

const REGISTRY_ABI = [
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

// The deploy redirect now lands on a slug URL (`/${chainId}/${slug}`), not `/collection/0x...` —
// resolve the fresh instance from the factory's own creation event instead of the URL.
const INSTANCE_CREATED_1155 = {
  type: 'event',
  name: 'InstanceCreated',
  inputs: [
    { name: 'instance', type: 'address', indexed: true },
    { name: 'creator', type: 'address', indexed: true },
    { name: 'name', type: 'string', indexed: false },
    { name: 'vault', type: 'address', indexed: true },
  ],
} as const

async function findErc1155ByName(name: string): Promise<Address> {
  const logs = await client.getLogs({
    address: deployment.contracts.ERC1155Factory,
    event: INSTANCE_CREATED_1155,
    fromBlock: DEPLOY_BLOCK,
    toBlock: 'latest',
  })
  const hit = logs.find((l) => l.args.name === name)
  if (!hit?.args.instance) throw new Error(`created ERC1155 instance "${name}" not found`)
  return hit.args.instance
}

test('vault flavors: alignment step is a family → venue picker; Liquidity → Uni binds a UniswapV4LP vault @fork', async ({
  page,
}) => {
  await page.goto('/launch')
  await connectWallet(page)

  // ── STEP 01 · Contract — ERC-1155 is the wizard default; fill core details. ──
  // The Contract step no longer carries Name/Collection-metadata fields — name is set later via
  // #cmf-name on the Collection-page step, and metadataURI is no longer a user-facing field.
  const name = `E2E-Flavor-${Date.now()}`
  await page.getByLabel(/^Creator/).fill(TEST_ACCOUNT)
  await page.getByRole('button', { name: /Continue/ }).click() // → Gating

  // ── STEP · Gating — leave open (skip). ──
  await page.getByRole('button', { name: /Continue/ }).click() // → Alignment

  // ── STEP · Alignment — the target-first picker. ──────────────────────────
  // Level 1: pick the seeded community target with every venue deployed (MS2) — only after a
  // target is chosen does level 2 (its vaults, grouped family → venue) render.
  await page.getByRole('button', { name: /Milady-Station-2/ }).click()

  // Level 2: both economic families render at once, grouped by venue. Both LP venues are
  // deployed + liquidity-ready on the fork, Yield's single Aave venue is always ready, and the
  // retired Cypher venue is offered by neither family.
  await expect(page.getByRole('button', { name: /^Aave/ })).toBeVisible()
  await expect(page.getByRole('button', { name: /^Uniswap V4/ })).toBeVisible()
  await expect(page.getByRole('button', { name: /^ZAMM/ })).toBeVisible()
  await expect(page.getByRole('button', { name: /^Cypher/ })).toHaveCount(0)

  // Pick the Liquidity → Uniswap V4 venue (the workhorse) and continue.
  await page.getByRole('button', { name: /^Uniswap V4/ }).click()
  await page.getByRole('button', { name: /Continue/ }).click() // → Collection page

  // ── STEP · Collection page — a name is required to deploy. ──
  await page.locator('#cmf-name').fill(name)
  await page.getByRole('button', { name: /Continue/ }).click() // → Review & deploy

  // ── STEP · Review — the injected wallet auto-signs; wait for the collection redirect. ──
  await page.getByRole('button', { name: 'Deploy collection' }).click()
  // ERC-1155 offers a post-create "add an edition" step before redirecting; this spec doesn't
  // need an edition, so skip it.
  await page.getByRole('button', { name: 'Skip for now' }).click()
  await page.waitForURL((url) => !url.pathname.startsWith('/launch'), { timeout: 30_000 })
  const instance = await findErc1155ByName(name)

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
