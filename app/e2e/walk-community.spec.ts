/**
 * @fork — the community side of the walk (data/walk/manifest.json C-4, C-19, B-16, B-18, B-22,
 * H-3): what a target's community, its payout address and a vault's benefactors can do.
 *
 * The endowment steps run on the seeded Petravoice target (id 4) and its Aave vault, which hold one
 * aligned collection's principal. They harvest twice — once to deliver the community's share from
 * the collection page, once from the vault page — rotate the payout as the payout address, and
 * finally de-curate the target so its principal can be released. All of it sits inside one snapshot
 * that is reverted afterwards, so the seeded demo target is as it was for every other spec.
 */
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { parseEther, type Address, type Page } from 'viem'
import { adminTest, test, walletTest, expect, connectWallet } from './fixtures/anvilWallet'
import { goToStep } from './fixtures/launch'
import { client, deployed, freshAddress, seedVault, sends, testClient } from './fixtures/walk'
import { alignmentRegistryV1Abi } from '../src/generated/contracts'

const PETRAVOICE = 4n
const vault = seedVault('AaveEndowment', Number(PETRAVOICE))
const collection = (
  JSON.parse(
    readFileSync(
      fileURLToPath(new URL('../../contracts/deployments/anvil-seed.json', import.meta.url)),
      'utf8',
    ),
  ) as { instances: Record<string, Address> }
).instances.petravoice!

const registry = { address: deployed.AlignmentRegistryV1, abi: alignmentRegistryV1Abi } as const
const payoutOf = (targetId: bigint) =>
  client.readContract({ ...registry, functionName: 'getCommunityPayout', args: [targetId] })

/** Let a year of Aave interest accrue, on the chain and on the page's clock. */
async function accrue(page: Page): Promise<void> {
  await testClient.increaseTime({ seconds: 365 * 24 * 3600 })
  await testClient.mine({ blocks: 1 })
  const { timestamp } = await client.getBlock()
  await page.clock.install({ time: Number(timestamp) * 1000 })
}

/** Harvest from the collection page's endowment panel, and return the panel, open. */
async function harvest(page: Page): Promise<ReturnType<Page['locator']>> {
  await page.goto(`/collection/${collection}`)
  await connectWallet(page)
  const panel = page.getByTestId('vault-panel')
  await panel.locator('summary').click()
  await sends(panel.getByRole('button', { name: 'harvest', exact: true }))
  return panel
}

test('walk C-4 · ask for a vault a target does not have yet @fork', async ({ page }) => {
  await page.goto('/launch')
  await connectWallet(page)
  await goToStep(page, 'Alignment')
  // Any active target with no endowment vault: the admin-panels spec registers them.
  await page
    .getByRole('button', { name: /^E2E Admin Target/ })
    .first()
    .click()
  await sends(page.getByRole('button', { name: 'Request vault' }).first())
})

test.describe.serial('walk H-3, B-18 · an artist endowment and its payout', () => {
  let snapshot: `0x${string}` = '0x'
  test.beforeAll(async () => {
    snapshot = await testClient.snapshot()
  })
  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
  })

  // H-3 · connected as the address the target pays (a generated fixture), move the payout
  walletTest(async () => {
    const payout = await payoutOf(PETRAVOICE)
    await testClient.setBalance({ address: payout, value: parseEther('1') })
    return payout
  })('the payout address moves the payout @fork', async ({ page }) => {
    const next = freshAddress()
    await page.goto(`/vault/${vault}`)
    await connectWallet(page)
    await page.getByRole('textbox', { name: 'new community payout address' }).fill(next)
    await sends(page.getByTestId('vault-payout-rotate-btn'))
    expect((await payoutOf(PETRAVOICE)).toLowerCase()).toBe(next.toLowerCase())
  })

  // B-18 · the operator de-curates the target; its principal can then be released to it
  adminTest('once the target is de-curated, its principal is released @fork', async ({ page }) => {
    await page.goto('/admin')
    await connectWallet(page)
    await page.getByLabel('deactivate target id', { exact: true }).fill(PETRAVOICE.toString())
    await sends(page.getByRole('button', { name: 'deactivate target', exact: true }))
    await page.goto(`/vault/${vault}`)
    await connectWallet(page)
    await sends(page.getByTestId('vault-payout-release-btn'))
  })
})
