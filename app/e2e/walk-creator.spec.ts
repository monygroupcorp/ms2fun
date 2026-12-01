/**
 * @fork — the creator act of the walk (data/walk/manifest.json, C-*), with the buyer steps that only
 * make sense on the collection the creator just made.
 *
 * Each test launches its own collection through /launch as anvil #0 — so no seeded collection that
 * another spec reads is changed — then drives that collection's creator-admin panel and its mint
 * surface, requiring every write to mine successfully (`sends`).
 */
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import type { Address, Page } from 'viem'
import { test, expect, connectWallet } from './fixtures/anvilWallet'
import { launchErc1155 } from './fixtures/launch'
import { client, deployed, sends } from './fixtures/walk'
import { erc1155InstanceAbi, masterRegistryV1Abi } from '../src/generated/contracts'

type SeedVault = { address: Address; type: string; targetId: number }
const seedVaults = JSON.parse(
  JSON.parse(
    readFileSync(
      fileURLToPath(new URL('../../contracts/deployments/anvil.json', import.meta.url)),
      'utf8',
    ),
  ).vaults as string,
) as SeedVault[]
/** A seeded vault by family and target: target 1 is MS2, target 2 is CULT. */
const seedVault = (type: string, targetId: number): Address =>
  seedVaults.find((v) => v.type === type && v.targetId === targetId)!.address

const button = (page: Page | ReturnType<Page['locator']>, name: string) =>
  page.getByRole('button', { name, exact: true })

async function instanceOf(slug: string): Promise<Address> {
  return client.readContract({
    address: deployed.MasterRegistryV1,
    abi: masterRegistryV1Abi,
    functionName: 'resolveName',
    args: [slug],
  })
}

/** Open a collection page's creator-admin disclosure. */
async function openCreatorAdmin(page: Page): Promise<ReturnType<Page['locator']>> {
  const admin = page.getByRole('group').filter({ hasText: 'CREATOR ADMIN' })
  await admin.locator('summary').click()
  return admin
}

test('walk C-2, C-8, C-10 … C-14, B-7, B-8 · an ERC-1155 from launch to migration @fork', async ({
  page,
}) => {
  test.setTimeout(240_000)
  const run = Date.now()

  // ── C-2 · launch on CULT's Uniswap V4 vault, and C-8 · add its first edition on the way out ──
  // CULT, not MS2: the seed pins CULT's reference pool, and a vault with none cannot convert.
  await page.goto('/launch')
  await connectWallet(page)
  const slug = await launchErc1155(page, {
    name: `walk-1155-${run}`,
    community: /^Milady Cult Coin/,
    venue: /^Uniswap V4 /,
    firstEdition: async (p) => {
      await p.getByRole('textbox', { name: 'Title', exact: true }).fill('Walk edition')
      await p.getByRole('spinbutton', { name: 'Base price ETH' }).fill('0.001')
      await p.getByRole('textbox', { name: 'Edition metadata URI' }).fill('ipfs://walk-edition')
      await sends(button(p, 'Add edition'))
    },
  })
  const instance = await instanceOf(slug)
  const editions = () =>
    client.readContract({
      address: instance,
      abi: erc1155InstanceAbi,
      functionName: 'nextEditionId',
    })
  expect(await editions()).toBe(2n) // edition 1 exists

  // ── B-7 · mint twenty of it ─────────────────────────────────────────────────────────────────
  const card = page.getByRole('listitem').filter({ hasText: 'Walk edition' })
  await card.getByRole('spinbutton', { name: 'mint amount' }).fill('20')
  await sends(button(card, 'mint'))

  // ── the creator panel ───────────────────────────────────────────────────────────────────────
  const admin = await openCreatorAdmin(page)

  // C-8 · a second edition from the panel, then edition 1's schedule, metadata and allocation
  await admin.getByRole('textbox', { name: 'Piece title' }).fill('Walk edition two')
  await admin.getByRole('spinbutton', { name: 'Base price (ETH)' }).fill('0.002')
  await admin
    .getByRole('textbox', { name: 'Metadata URI', exact: true })
    .fill('ipfs://walk-edition-two')
  await sends(button(admin, 'Add edition'))
  expect(await editions()).toBe(3n)

  await sends(button(admin, 'update schedule').first())

  await admin.getByLabel('edition to update').selectOption({ index: 1 })
  await admin.getByLabel('new metadata URI').fill('ipfs://walk-edition-updated')
  await sends(button(admin, 'update metadata'))

  await admin.getByLabel('edition to set free-mint allocation').selectOption({ index: 1 })
  await admin.getByRole('spinbutton', { name: 'free-mint allocation', exact: true }).fill('3')
  await sends(button(admin, 'set allocation'))

  // C-7 · the collection's style
  await admin.getByLabel('style URI').fill('data:application/json,{}')
  await sends(button(admin, 'set style'))

  // C-10 / C-12 · withdraw, so the vault's 19% cut is delivered. The vault refuses a contribution
  // under 0.001 ETH, and the instance stashes a refused cut for retry rather than block the creator;
  // two small withdrawals stash 0.00095 + 0.000057 ETH, which is over the minimum, so the retry
  // goes through. The remaining 0.0147 ETH is then withdrawn and its cut delivered directly.
  // A row that succeeded shows its receipt in place of its input, so each withdrawal starts from a
  // fresh page.
  const withdraw = async (eth: string) => {
    await admin.getByLabel('withdraw amount in ETH').fill(eth)
    await sends(button(admin, 'withdraw'))
    await page.reload()
    await connectWallet(page)
    await openCreatorAdmin(page)
  }
  await withdraw('0.005')
  await withdraw('0.0003')
  const stashed = () =>
    client.readContract({
      address: instance,
      abi: erc1155InstanceAbi,
      functionName: 'pendingVaultCut',
    })
  expect(await stashed()).toBe(1_007_000_000_000_000n)
  await sends(button(admin, 'retry contribution'))
  expect(await stashed()).toBe(0n)
  await withdraw('0.0147')

  // C-11 · sweep every fee bucket. (The single-vault claim is not walked here: it reverts
  // NoFeesToClaim until a keeper has converted the delivered cut and the position has earned swap
  // fees, which a fresh position on a quiet fork has not.)
  await sends(button(admin, 'claim all fees'))

  // C-14 · let a delegated agent act for the instance
  await sends(button(admin, 'enable delegation'))

  // C-13 · migrate to CULT's other liquidity vault (same target, same family)
  const zamm = seedVault('ZAMM', 2)
  await admin.getByLabel('new vault address').fill(zamm)
  await sends(button(admin, 'migrate vault'))
  expect(
    await client.readContract({
      address: deployed.MasterRegistryV1,
      abi: masterRegistryV1Abi,
      functionName: 'getActiveVault',
      args: [instance],
    }),
  ).toBe(zamm)

  // ── B-8 · claim the free mint the allocation opened ─────────────────────────────────────────
  await page.reload()
  await connectWallet(page)
  await sends(button(page, 'claim free mint'))
})
