/**
 * Helpers for the walk specs (`walk-*.spec.ts`): each one drives a manifest step's writes through the
 * page and holds the chain to account for every click.
 *
 * `sends` is the unit of a walk. It clicks a control and requires that a transaction was mined from
 * it and succeeded — not that a success label appeared, which a panel can render without the write
 * it describes. On the fork anvil mines one transaction per block, so the block after the click is
 * the one the page sent.
 */
import type { Locator } from '@playwright/test'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createPublicClient, createTestClient, http, type Address } from 'viem'
import { expect, ANVIL_RPC, ledgerSettled } from './anvilWallet'

export const forkChain = {
  id: 1337,
  name: 'anvil-fork',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [ANVIL_RPC] } },
} as const

export const client = createPublicClient({ chain: forkChain, transport: http(ANVIL_RPC) })
export const testClient = createTestClient({
  mode: 'anvil',
  chain: forkChain,
  transport: http(ANVIL_RPC),
})

/** The deploy-generated frontend config: every address the app itself reads. */
export const deployed = (
  JSON.parse(
    readFileSync(
      fileURLToPath(new URL('../../src/config/local-deployment.json', import.meta.url)),
      'utf8',
    ),
  ) as { contracts: Record<string, Address> }
).contracts

type SeedVault = { address: Address; type: string; targetId: number }
const seedVaults = JSON.parse(
  (
    JSON.parse(
      readFileSync(
        fileURLToPath(new URL('../../../contracts/deployments/anvil.json', import.meta.url)),
        'utf8',
      ),
    ) as { vaults: string }
  ).vaults,
) as SeedVault[]

/** A vault the deploy seeded, by family (`UNIv4`, `ZAMM`, `AaveEndowment`) and target id: target
 *  1 is MS2, target 2 is CULT. */
export function seedVault(type: string, targetId: number): Address {
  const hit = seedVaults.find((v) => v.type === type && v.targetId === targetId)
  if (!hit) throw new Error(`no seeded ${type} vault for target ${targetId}`)
  return hit.address
}

/** Click `control` and require that the page sent a transaction and the fork mined it successfully. */
export async function sends(control: Locator): Promise<void> {
  const before = await client.getBlockNumber({ cacheTime: 0 })
  await control.click({ timeout: 20_000 })
  await expect
    .poll(() => client.getBlockNumber({ cacheTime: 0 }), { timeout: 20_000 })
    .toBeGreaterThan(before)
  await ledgerSettled()
  const block = await client.getBlock({ blockNumber: before + 1n })
  for (const hash of block.transactions) {
    const receipt = await client.getTransactionReceipt({ hash })
    expect(receipt.status, `transaction ${hash} sent from the page`).toBe('success')
  }
}

/** A fresh address no earlier run has touched. */
export function freshAddress(): Address {
  const salt = BigInt(Date.now()) * 1000n + BigInt(Math.floor(Math.random() * 1000))
  return `0x${(0xe2en * 2n ** 140n + salt).toString(16).padStart(40, '0')}` as Address
}

/**
 * Plant, at a fresh address, a contract that answers every call with one 32-byte word: `word`.
 * It stands in where a walk needs a contract nobody has registered yet — a factory whose
 * `protocol()` is set, a vault whose alignment token is a target's — or a token whose transfer
 * succeeds. The registry and treasury calls the walk makes against it are the real ones.
 */
export async function plantStub(word: Address | bigint): Promise<Address> {
  const at = freshAddress()
  const hex = typeof word === 'bigint' ? word.toString(16) : word.slice(2)
  // PUSH32 word · PUSH1 0 · MSTORE · PUSH1 32 · PUSH1 0 · RETURN
  const code = `0x7f${hex.padStart(64, '0')}60005260206000f3` as const
  await testClient.setCode({ address: at, bytecode: code })
  return at
}
