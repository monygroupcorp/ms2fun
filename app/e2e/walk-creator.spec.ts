/**
 * @fork — the creator act of the walk (data/walk/manifest.json, C-*), with the buyer steps that only
 * make sense on the collection the creator just made.
 *
 * Each test launches its own collection through /launch as anvil #0 — so no seeded collection that
 * another spec reads is changed — then drives that collection's creator-admin panel and its mint
 * surface, requiring every write to mine successfully (`sends`).
 */
import type { Address } from 'viem'
import type { Page } from '@playwright/test'
import { test, adminTest, expect, connectWallet, ADMIN, COLLECTOR } from './fixtures/anvilWallet'
import { goToStep, launchCollection, launchErc1155 } from './fixtures/launch'
import { client, deployed, earnVaultFees, seedVault, sends, testClient } from './fixtures/walk'
import {
  erc1155InstanceAbi,
  erc721AuctionInstanceAbi,
  masterRegistryV1Abi,
} from '../src/generated/contracts'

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

  // Reloaded first: edition 1 has sold, and its schedule form closes only once the page has re-read
  // it, which a reload guarantees; the form left open is then edition 2's.
  await page.reload()
  await connectWallet(page)
  await openCreatorAdmin(page)
  await expect(admin.getByTestId('edition-schedule-locked')).toBeVisible({ timeout: 20_000 })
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

  // C-11 · claim this instance's vault fees, then sweep every fee bucket. The claim pays only once
  // a keeper has converted the delivered cut into vault shares and the position has earned swap fees
  // since; both happen off the page, as on the live network. Earning them moves the chain a day on
  // (a Uni-V4 vault collects once a day), so the claim sits inside a snapshot: the specs after this
  // one build deadlines from the page's clock and must find the chain where it was.
  const feesSnapshot = await testClient.snapshot()
  try {
    await earnVaultFees(seedVault('UNIv4', 2))
    await page.reload()
    await connectWallet(page)
    await openCreatorAdmin(page)
    await sends(button(admin, 'claim fees'))
  } finally {
    await testClient.revert({ id: feesSnapshot })
  }
  await page.reload()
  await connectWallet(page)
  await openCreatorAdmin(page)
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

/*
 * The ERC-721 half runs as three accounts in turn, so it is a serial group sharing the instance:
 * the creator (#0) launches and queues, ADMIN bids, and anyone settles once the clock has run out.
 */
test.describe
  .serial('walk C-3, C-9, C-11, C-13, C-14, C-18, B-9 · an ERC-721 auction collection', () => {
  let slug = ''
  let instance: Address = '0x'

  test('the creator launches with three auction lines and queues three pieces @fork', async ({
    page,
  }) => {
    test.setTimeout(180_000)
    await page.goto('/launch')
    await connectWallet(page)
    // CULT's Uniswap V4 vault, so the act can later migrate to CULT's ZAMM vault.
    slug = await launchCollection(page, {
      name: `walk-721-${Date.now()}`,
      type: 'ERC-721',
      community: /^Milady Cult Coin/,
      venue: /^Uniswap V4 /,
      contract: async (p) => {
        await p.getByRole('textbox', { name: 'Symbol', exact: true }).fill('WALK')
        await p.getByRole('spinbutton', { name: 'Auction lines' }).fill('3')
        await p.getByRole('spinbutton', { name: 'Base duration', exact: true }).fill('1')
        await p.getByRole('spinbutton', { name: 'Anti-snipe buffer', exact: true }).fill('1')
        await p.getByRole('combobox', { name: 'Anti-snipe buffer unit' }).selectOption('minutes')
        await p.getByRole('spinbutton', { name: 'Min bid increment ETH' }).fill('0.001')
      },
    })
    instance = await instanceOf(slug)

    // C-9 · three pieces, one per line, each starting its own auction
    for (const n of [1, 2, 3]) {
      const admin = await openCreatorAdmin(page)
      await admin.getByLabel('piece token URI').fill(`ipfs://walk-piece-${n}`)
      await admin.getByLabel('piece minimum bid in ETH').fill('0.001')
      await sends(button(admin, 'queue piece'))
      await page.reload()
      await connectWallet(page)
    }
  })

  adminTest('a collector bids on two of the three @fork', async ({ page }) => {
    await page.goto(`/1337/${slug}`)
    await connectWallet(page)
    // B-9 · 0.004 ETH on #1 and #2; #3 is left without a bid to be reclaimed. Each settled bid's
    // 19% cut (0.00076 ETH) is under the vault's minimum, so settlement stashes both, and the two
    // together clear it — which is what makes the stranded-tithe flush walkable.
    for (const id of ['#1', '#2']) {
      const lot = page
        .getByRole('listitem')
        .filter({ has: page.getByRole('heading', { name: id }) })
      await lot.getByRole('textbox', { name: 'bid amount in ETH' }).fill('0.004')
      await sends(button(lot, 'place bid'))
    }
  })

  test('once the clock has run out, the auctions are closed and the creator sweeps @fork', async ({
    page,
  }) => {
    test.setTimeout(180_000)
    // The warp is bracketed in a snapshot so it does not leak into specs that share this fork.
    const snapshot = await testClient.snapshot()
    try {
      await testClient.increaseTime({ seconds: 2 * 3600 })
      await testClient.mine({ blocks: 1 })
      await page.clock.install({ time: Date.now() + 2 * 3600 * 1000 })
      await page.goto(`/1337/${slug}`)
      await connectWallet(page)

      // B-9 · settle the two that sold, and reclaim the deposit on the one that did not
      const lot = (id: string) =>
        page.getByRole('listitem').filter({ has: page.getByRole('heading', { name: id }) })
      await sends(button(lot('#1'), 'settle auction'))
      await sends(button(lot('#2'), 'settle auction'))
      await sends(button(lot('#3'), 'reclaim deposit'))

      // C-18 · both settlements' vault cuts were under the minimum and stashed; together they are
      // over it, so the flush delivers them
      const stashed = () =>
        client.readContract({
          address: instance,
          abi: erc721AuctionInstanceAbi,
          functionName: 'pendingVaultCut',
        })
      expect(await stashed()).toBeGreaterThanOrEqual(1_000_000_000_000_000n)
      await page.reload()
      await connectWallet(page)
      let admin = await openCreatorAdmin(page)
      await sends(button(admin, 'flush tithe'))
      expect(await stashed()).toBe(0n)

      // C-11 · claim this instance's vault fees once the delivered cut has been converted and has
      // earned (off the page, as on the ERC-1155 side above), then sweep every fee stream.
      // C-14 · enable delegation
      await earnVaultFees(seedVault('UNIv4', 2))
      await page.reload()
      await connectWallet(page)
      admin = await openCreatorAdmin(page)
      await sends(button(admin, 'claim fees'))
      await page.reload()
      await connectWallet(page)
      admin = await openCreatorAdmin(page)
      await sends(button(admin, 'claim all fees'))
      await page.reload()
      await connectWallet(page)
      admin = await openCreatorAdmin(page)
      await sends(button(admin, 'enable delegation'))

      // C-13 · migrate to CULT's ZAMM vault (same target, same family)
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
    } finally {
      await testClient.revert({ id: snapshot })
    }
  })
})

test('walk C-6 · gate an ERC-1155 to an allowlist from the creator panel @fork', async ({
  page,
}) => {
  test.setTimeout(180_000)
  await page.goto('/launch')
  await connectWallet(page)
  await launchCollection(page, {
    name: `walk-gated-${Date.now()}`,
    between: async (p) => {
      await goToStep(p, 'Gating')
      await p.getByRole('button', { name: /^Merkle Allowlist/ }).click()
    },
  })
  const admin = await openCreatorAdmin(page)
  await admin.getByTestId('erc1155-allowlist-mode-paste').click()
  await admin.getByTestId('erc1155-allowlist-paste').fill(`${ADMIN},2\n${COLLECTOR},2`)
  await admin.getByTestId('erc1155-allowlist-check').click()
  await sends(admin.getByTestId('erc1155-allowlist-configure'))
})
