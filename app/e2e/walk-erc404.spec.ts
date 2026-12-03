/**
 * @fork — the ERC-404 part of the walk (data/walk/manifest.json): a bonding-curve collection from
 * launch through graduation, as its creator (anvil #0) and as a collector.
 *
 * A serial group sharing one collection. The creator bond is switched on through /admin for the
 * launch only, so the bond's refund (C-16) has something to refund, and switched back off at once.
 * The clock is moved twice — to the open time, then past maturity — inside one snapshot taken
 * before the first move and reverted after the last test, so the warps do not leak into specs that
 * share this fork.
 */
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createWalletClient, http, type Address, type Page } from 'viem'
import { test, expect, connectWallet, ANVIL_RPC, TEST_ACCOUNT } from './fixtures/anvilWallet'
import { goToStep, launchCollection } from './fixtures/launch'
import {
  client,
  deployed,
  earnVaultFees,
  forkChain,
  seedVault,
  sends,
  testClient,
} from './fixtures/walk'
import { erc404BondingInstanceAbi, masterRegistryV1Abi } from '../src/generated/contracts'

// anvil #0 owns ModuleUniV4Deployer (same deployer-owned set as the ERC-404 factory/treasury — see
// walk-operator.spec.ts) — used off-app to throw the alignment-hook switch for one graduation.
const deployer = createWalletClient({
  account: TEST_ACCOUNT,
  chain: forkChain,
  transport: http(ANVIL_RPC),
})
const uniTitheHookFactory = (
  JSON.parse(
    readFileSync(
      fileURLToPath(new URL('../../contracts/deployments/anvil.json', import.meta.url)),
      'utf8',
    ),
  ) as { contracts: Record<string, Address> }
).contracts.UniTitheHookFactory
const setAlignmentHookFactoryAbi = [
  {
    type: 'function',
    name: 'setAlignmentHookFactory',
    stateMutability: 'nonpayable',
    inputs: [{ name: 'factory', type: 'address' }],
    outputs: [],
  },
] as const

const button = (scope: Page | ReturnType<Page['locator']>, name: string) =>
  scope.getByRole('button', { name, exact: true })

async function openCreatorAdmin(page: Page): Promise<ReturnType<Page['locator']>> {
  const admin = page.getByRole('group').filter({ hasText: 'CREATOR ADMIN' })
  await admin.locator('summary').click()
  return admin
}

/** Reload the collection page as the connected wallet, at `at` on the page's clock if given. */
async function reopen(page: Page, slug: string): Promise<void> {
  await page.goto(`/1337/${slug}`)
  await connectWallet(page)
}

async function setCreatorBond(page: Page, eth: string): Promise<void> {
  await page.goto('/admin')
  await connectWallet(page)
  await page.getByLabel('creator bond amount in ETH', { exact: true }).fill(eth)
  await sends(button(page, 'set bond'))
}

/** Put the page's clock where the chain's is, after an off-page step moved the chain on: the page
 *  builds its swap deadlines from its own clock. */
async function followChainClock(page: Page): Promise<void> {
  const { timestamp } = await client.getBlock()
  await page.clock.install({ time: Number(timestamp) * 1000 })
}

test.describe
  .serial('walk C-1, C-5 … C-7, C-11, C-13 … C-17, B-1 … B-6 · an ERC-404 collection', () => {
  let slug = ''
  let instance: Address = '0x'
  let snapshot: `0x${string}` = '0x'
  const read = (functionName: 'bondingOpenTime' | 'bondingActive' | 'graduated') =>
    client.readContract({ address: instance, abi: erc404BondingInstanceAbi, functionName })

  test('the creator launches with a bond, staking and a free-mint pool, and schedules the curve @fork', async ({
    page,
  }) => {
    test.setTimeout(240_000)
    await setCreatorBond(page, '0.01')

    // ── C-1 · launch: Uniswap V4 graduation, staking module, five free mints ──────────────────
    // Aligned to CULT, whose vaults can convert on the fork (the seed pins CULT's reference pool),
    // so the graduation's vault cut can become shares and earn the fees the staking steps pay out.
    await page.goto('/launch')
    await connectWallet(page)
    slug = await launchCollection(page, {
      name: `walk-404-${Date.now()}`,
      type: 'ERC-404',
      community: /^Milady Cult Coin/,
      venue: /^Uniswap V4 /,
      contract: async (p) => {
        await p.getByRole('textbox', { name: 'Symbol', exact: true }).fill('W404')
        await p.getByRole('spinbutton', { name: 'NFT supply' }).fill('50')
        await p.getByRole('textbox', { name: 'Piece art link' }).fill('ipfs://walk-404/')
      },
      between: async (p) => {
        await goToStep(p, 'Modules')
        await p.getByRole('button', { name: /^Staking / }).click()
        await goToStep(p, 'Gating')
        await p.getByRole('spinbutton', { name: 'Free allocation' }).fill('5')
      },
    })
    instance = await client.readContract({
      address: deployed.MasterRegistryV1,
      abi: masterRegistryV1Abi,
      functionName: 'resolveName',
      args: [slug],
    })
    await setCreatorBond(page, '0')

    // ── C-5 · open in an hour, mature a week after, activate ──────────────────────────────────
    await reopen(page, slug)
    let admin = await openCreatorAdmin(page)
    await button(admin, 'in 1 hour').click()
    await sends(button(admin, 'set open time'))
    expect(await read('bondingOpenTime')).toBeGreaterThan(0n)
    await reopen(page, slug)
    admin = await openCreatorAdmin(page)
    await button(admin, '7 days after open').click()
    await sends(button(admin, 'set maturity time'))
    await sends(button(admin, 'activate bonding'))
    expect(await read('bondingActive')).toBe(true)

    // ── C-15 (first half) · open staking; C-7 · the collection's style and metadata ───────────
    await reopen(page, slug)
    admin = await openCreatorAdmin(page)
    await sends(button(admin, 'activate staking'))
    // The style and metadata rows each have an "update uri" button, in that order.
    await admin.getByLabel('style uri').fill('data:application/json,{}')
    await sends(button(admin, 'update uri').nth(0))
    await reopen(page, slug)
    admin = await openCreatorAdmin(page)
    await admin.getByLabel('metadata uri').fill('ipfs://walk-404-metadata')
    await sends(button(admin, 'update uri').nth(1))
  })

  test('the curve opens and a collector buys, sells, claims, stakes and rerolls @fork', async ({
    page,
  }) => {
    test.setTimeout(240_000)
    snapshot = await testClient.snapshot()
    await testClient.increaseTime({ seconds: 2 * 3600 })
    await testClient.mine({ blocks: 1 })
    await page.clock.install({ time: Date.now() + 2 * 3600 * 1000 })
    await reopen(page, slug)

    // ── B-1 · buy 0.1 ETH with NFTs minted, then sell a little back ───────────────────────────
    await page.getByTestId('erc404-amount-input').fill('0.1')
    await page.getByTestId('erc404-mintnft').check()
    await sends(button(page.getByTestId('erc404-swap'), 'buy').last())
    await reopen(page, slug)
    await page.getByTestId('erc404-direction-sell').click()
    await page.getByTestId('erc404-amount-input').fill('100')
    await sends(page.getByTestId('erc404-sell'))

    // ── B-2 · the free mint the launch reserved ────────────────────────────────────────────────
    await reopen(page, slug)
    await sends(button(page, 'claim free mint'))

    // ── B-4 · turn skip-NFT on (the reroll itself is walked by the portfolio spec) ────────────
    // Before staking: a stake moves coin out of the wallet and can take its last whole piece, and
    // the portfolio only renders for a holder of one.
    // The portfolio lists the wallet's pieces from a log scan; reload until it has them.
    const portfolio = page.getByTestId('erc404-portfolio')
    await expect(async () => {
      await reopen(page, slug)
      await expect(portfolio).toBeVisible({ timeout: 5_000 })
    }).toPass({ timeout: 60_000 })
    await portfolio.getByTestId('erc404-reroll-disclosure').click()
    await sends(portfolio.getByTestId('erc404-setskipnft'))

    // ── B-5 (first half) · stake; rewards come from fees swept in after graduation ─────────────
    await reopen(page, slug)
    await page.getByRole('textbox', { name: 'stake (tokens)', exact: true }).fill('100000')
    await sends(button(page, 'stake'))
  })

  test('past maturity the creator graduates the curve and sweeps; the collector trades the pool @fork', async ({
    page,
  }) => {
    test.setTimeout(240_000)
    await testClient.increaseTime({ seconds: 8 * 24 * 3600 })
    await testClient.mine({ blocks: 1 })
    await page.clock.install({ time: Date.now() + (8 * 24 + 2) * 3600 * 1000 })
    await reopen(page, slug)

    // ── C-15 · graduate, with no carve ─────────────────────────────────────────────────────────
    const admin = await openCreatorAdmin(page)
    await sends(admin.getByTestId('erc404-admin-deploy-liquidity'))
    expect(await read('graduated')).toBe(true)

    // ── C-11 · sweep the vault's fees into the instance; B-5 · the stakers' share, then unstake ──
    // The graduation delivered the vault cut on the instance's behalf; a keeper converts it into
    // shares and the pool earns fees, off the page, so the sweep has real fees to stream to stakers.
    await earnVaultFees(seedVault('UNIv4', 2))
    await followChainClock(page)
    await reopen(page, slug)
    let creator = await openCreatorAdmin(page)
    await sends(creator.getByTestId('erc404-admin-claim-all-fees'))
    // The sweep streams to stakers over time; let some of it accrue.
    await testClient.increaseTime({ seconds: 3600 })
    await testClient.mine({ blocks: 1 })
    await followChainClock(page)
    await reopen(page, slug)
    const staking = page.getByTestId('erc404-staking-mount')
    await sends(button(staking, 'claim rewards'))
    await reopen(page, slug)
    await staking.getByRole('textbox', { name: 'unstake (tokens)' }).fill('100000')
    await sends(button(staking, 'unstake'))

    // ── C-16 · the bond charged at launch comes back now the curve has graduated ───────────────
    await reopen(page, slug)
    creator = await openCreatorAdmin(page)
    await sends(creator.getByTestId('erc404-admin-reclaim-bond'))

    // ── C-17 · sweep the surplus ───────────────────────────────────────────────────────────────
    // Surplus is a vault fee delta that lands while nobody is staked: the stream has no one to pay,
    // so it is the owner's to recover. Everyone has unstaked above; the pool earns again and the
    // creator sweeps it in.
    await earnVaultFees(seedVault('UNIv4', 2))
    await followChainClock(page)
    await reopen(page, slug)
    creator = await openCreatorAdmin(page)
    await sends(creator.getByTestId('erc404-admin-claim-all-fees'))
    await reopen(page, slug)
    creator = await openCreatorAdmin(page)
    await sends(creator.getByTestId('erc404-admin-withdraw-dust'))

    // ── C-14 · delegation; C-13 · migrate to CULT's ZAMM vault (same target, same family) ──────
    await reopen(page, slug)
    creator = await openCreatorAdmin(page)
    await sends(creator.getByTestId('erc404-admin-delegation'))
    await reopen(page, slug)
    creator = await openCreatorAdmin(page)
    const zamm = seedVault('ZAMM', 2)
    await creator.getByTestId('erc404-admin-migrate-vault-input').fill(zamm)
    await sends(creator.getByTestId('erc404-admin-migrate-vault'))

    // ── B-6 · buy on the graduated pool, then approve and sell back ───────────────────────────
    await reopen(page, slug)
    const swap = page.getByTestId('erc404-graduated-swap')
    await swap.getByTestId('erc404-graduated-amount-input').fill('0.01')
    await expect(swap.getByTestId('erc404-graduated-quote')).not.toContainText('—', {
      timeout: 20_000,
    })
    await sends(swap.getByTestId('erc404-graduated-swap-submit'))
    await reopen(page, slug)
    await swap.getByTestId('erc404-graduated-direction-sell').click()
    await swap.getByTestId('erc404-graduated-amount-input').fill('1000')
    if (await swap.getByTestId('erc404-graduated-approve').isVisible()) {
      await sends(swap.getByTestId('erc404-graduated-approve'))
    }
    await expect(swap.getByTestId('erc404-graduated-quote')).not.toContainText('—', {
      timeout: 20_000,
    })
    await sends(swap.getByTestId('erc404-graduated-swap-submit'))
  })

  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
  })
})

/*
 * The overlay and tier steps (H-1, B-10, B-3) need an ERC-404 launched with those modules, which sit
 * behind the wizard's Advanced settings switch. Same shape as above: one collection, one snapshot
 * around the clock move.
 */
test.describe.serial('walk H-1, B-10, B-3 · an ERC-404 with an artist overlay and tiers', () => {
  let slug = ''
  let snapshot: `0x${string}` = '0x'
  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
  })

  test('the artist launches with an overlay and a two-rung tier ladder, and the curve opens @fork', async ({
    page,
  }) => {
    test.setTimeout(240_000)
    await page.goto('/launch')
    await connectWallet(page)
    slug = await launchCollection(page, {
      name: `walk-overlay-${Date.now()}`,
      type: 'ERC-404',
      venue: /^Uniswap V4 /,
      contract: async (p) => {
        await p.getByRole('switch', { name: /Advanced settings/i }).check()
        await p.getByRole('textbox', { name: 'Symbol', exact: true }).fill('WOVR')
        await p.getByRole('spinbutton', { name: 'NFT supply' }).fill('1000')
        await p.getByLabel('Launch preset').selectOption({ label: 'HYPE — 50 ETH target' })
        await p.getByRole('textbox', { name: 'Piece art link' }).fill('ipfs://walk-overlay/')
      },
      between: async (p) => {
        await goToStep(p, 'Modules')
        for (const module of ['Metadata Resolver', 'Artist Overlay', 'Token Tiers']) {
          await p
            .getByRole('button', { name: new RegExp(module, 'i') })
            .first()
            .click()
        }
        const rungs = [
          { weight: '2', count: '10', uri: 'ipfs://walk-lo/' },
          { weight: '10', count: '5', uri: 'ipfs://walk-hi/' },
        ]
        for (const [i, rung] of rungs.entries()) {
          await p.getByRole('button', { name: '+ Add Weight' }).click()
          await p.getByRole('button', { name: '+ Add Count' }).click()
          await p.getByRole('button', { name: '+ Add Band URI' }).click()
          await p
            .getByLabel(`Weight ${i + 1}`, { exact: true })
            .first()
            .fill(rung.weight)
          await p
            .getByLabel(`Count ${i + 1}`, { exact: true })
            .first()
            .fill(rung.count)
          await p
            .getByLabel(`Band URI ${i + 1}`, { exact: true })
            .first()
            .fill(rung.uri)
        }
      },
    })

    await reopen(page, slug)
    let admin = await openCreatorAdmin(page)
    await button(admin, 'in 1 hour').click()
    await sends(button(admin, 'set open time'))
    await reopen(page, slug)
    admin = await openCreatorAdmin(page)
    await sends(button(admin, 'activate bonding'))

    snapshot = await testClient.snapshot()
    await testClient.increaseTime({ seconds: 2 * 3600 })
    await testClient.mine({ blocks: 1 })
    const { timestamp } = await client.getBlock()
    await page.clock.install({ time: Number(timestamp) * 1000 })
    await reopen(page, slug)
    await page.getByTestId('erc404-amount-input').fill('0.5')
    await page.getByTestId('erc404-mintnft').check()
    await sends(button(page.getByTestId('erc404-swap'), 'buy').last())

    // ── B-3 · fold into both tier bands, unfold one, sell into the other's escrow release, claim it ──
    // The panel lists the wallet's pieces from a log scan; reload until the bought pieces are in it.
    const tiers = page.getByTestId('erc404-tier-panel')
    await expect(async () => {
      await reopen(page, slug)
      await tiers.getByRole('combobox', { name: 'target tier' }).selectOption({ index: 1 })
      await expect(tiers.getByRole('combobox', { name: 'id to consume' })).toBeEnabled({
        timeout: 5_000,
      })
    }).toPass({ timeout: 60_000 })
    await tiers.getByRole('combobox', { name: 'id to consume' }).selectOption({ index: 1 })
    await sends(button(tiers, 'mint up'))

    // A second band, a different tier: mintUp moves the FRESHEST band to owned-array index 0 so a
    // later debit's LIFO tail burn reaches it last (TierPanel's own docstring) — displacing the first
    // band off that protected slot. With two bands outstanding, only the newest is protected.
    await expect(async () => {
      await reopen(page, slug)
      await tiers.getByRole('combobox', { name: 'target tier' }).selectOption({ index: 2 })
      await expect(tiers.getByRole('combobox', { name: 'id to consume' })).toBeEnabled({
        timeout: 5_000,
      })
    }).toPass({ timeout: 60_000 })
    await tiers.getByRole('combobox', { name: 'id to consume' }).selectOption({ index: 1 })
    await sends(button(tiers, 'mint up'))

    // Unfold one of the two bands the ordinary way (direct payout, C-… mintDown).
    await expect(async () => {
      await reopen(page, slug)
      await expect(tiers.getByRole('combobox', { name: 'band NFT to unfold' })).toBeEnabled({
        timeout: 5_000,
      })
    }).toPass({ timeout: 60_000 })
    await tiers.getByRole('combobox', { name: 'band NFT to unfold' }).selectOption({ index: 1 })
    await sends(button(tiers, 'mint down'))

    // The other band is still outstanding, no longer protected at index 0. Selling the whole
    // transferable balance forces DN404's LIFO reconciliation to burn every remaining ordinary id and
    // reach it too — a coin-path debit, not mintDown, which is exactly what credits
    // `pendingEscrowRelease` (see ERC404BondingStorage's burn-safety hook) instead of paying directly.
    await reopen(page, slug)
    await page.getByTestId('erc404-direction-sell').click()
    await page.getByTestId('swap-quick-100%').click()
    await sends(page.getByTestId('erc404-sell'))

    // ── claim what that burn released ──────────────────────────────────────────────────────────
    await expect(async () => {
      await reopen(page, slug)
      await expect(tiers.getByTestId('tier-panel-claim')).toBeVisible({ timeout: 5_000 })
    }).toPass({ timeout: 60_000 })
    await sends(tiers.getByTestId('tier-panel-claim'))

    // The sell above spent the whole balance, leaving no ordinary piece for B-10 below — buy a
    // fresh one back.
    await reopen(page, slug)
    await page.getByTestId('erc404-amount-input').fill('0.2')
    await page.getByTestId('erc404-mintnft').check()
    await sends(button(page.getByTestId('erc404-swap'), 'buy').last())

    // The piece the collector (here the artist's own wallet) will dress in B-10.
    const instance = await client.readContract({
      address: deployed.MasterRegistryV1,
      abi: masterRegistryV1Abi,
      functionName: 'resolveName',
      args: [slug],
    })
    const [id] = await client.readContract({
      address: instance,
      abi: erc404BondingInstanceAbi,
      functionName: 'ownedIdsOf',
      args: [TEST_ACCOUNT],
    })

    // ── H-1 · as the artist: publish an open wave, set a paid commission on that piece, turn
    //    auto-latest on, then publish a second wave that is paid to unlock ─────────────────────
    const artist = async () => {
      await reopen(page, slug)
      return openCreatorAdmin(page)
    }
    admin = await artist()
    await admin.getByRole('textbox', { name: 'wave base uri' }).fill('ipfs://walk-wave-1/')
    await sends(button(admin, 'publish wave'))
    admin = await artist()
    await admin.getByRole('spinbutton', { name: 'token id' }).fill(id!.toString())
    await admin.getByRole('textbox', { name: 'commission uri' }).fill('ipfs://walk-commission')
    await admin.getByRole('combobox', { name: 'commission condition' }).selectOption({ index: 1 })
    await admin.getByRole('textbox', { name: 'commission price in ETH' }).fill('0.001')
    await sends(button(admin, 'set commission'))
    admin = await artist()
    await sends(button(admin, 'enable auto-latest'))
    admin = await artist()
    await admin.getByRole('textbox', { name: 'wave base uri' }).fill('ipfs://walk-wave-2/')
    await admin
      .getByRole('combobox', { name: 'wave eligibility condition' })
      .selectOption({ index: 2 })
    await admin.getByRole('textbox', { name: 'wave price in ETH' }).fill('0.001')
    await sends(button(admin, 'publish wave'))

    // ── B-10 · on that piece: unlock the commission, unlock the paid wave, pin a version ────────
    const holder = async () => {
      await page.goto(`/1337/${slug}/token/${id}`)
      await connectWallet(page)
      const panel = page.getByTestId('metadata-holder-panel')
      await expect(panel).toBeVisible({ timeout: 20_000 })
      return panel
    }
    let panel = await holder()
    await sends(panel.getByTestId('metadata-holder-unlock-commission'))
    panel = await holder()
    await sends(panel.getByTestId('metadata-holder-unlock-wave-1'))
    panel = await holder()
    await sends(panel.getByTestId('metadata-holder-pin-commission'))
  })
})

/*
 * B-6's hooked-pool leg: `AlignmentHookSwapRouter.swap` trades a Uni-V4 graduation taken AFTER the
 * module's alignment-hook factory was switched on — the hook is baked into the pool key at
 * `deployLiquidity` time, so no already-graduated collection can retroactively acquire one. The
 * switch has no app control (ModuleUniV4Deployer.setAlignmentHookFactory is owner-only and unwired
 * to any panel), so it is thrown off-app, as the deployer, exactly where the manifest says a real
 * operator would reach for it: outside the app, once, before the graduation. The switch is
 * module-wide, so it is thrown back off at the end — every other spec that graduates a Uni-V4
 * collection assumes a hookless pool and trades it through zRouter, which cannot reach a hooked one.
 */
test.describe
  .serial('walk B-6 (hooked) · a Uni-V4 graduation taken with the alignment hook on', () => {
  let slug = ''
  let snapshot: `0x${string}` = '0x'

  test.beforeAll(async () => {
    await deployer.writeContract({
      address: deployed.ModuleUniV4Deployer,
      abi: setAlignmentHookFactoryAbi,
      functionName: 'setAlignmentHookFactory',
      args: [uniTitheHookFactory],
    })
  })
  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
    await deployer.writeContract({
      address: deployed.ModuleUniV4Deployer,
      abi: setAlignmentHookFactoryAbi,
      functionName: 'setAlignmentHookFactory',
      args: ['0x0000000000000000000000000000000000000000'],
    })
  })

  test('launch, graduate with the hook on, and trade the hooked pool in-site @fork', async ({
    page,
  }) => {
    test.setTimeout(240_000)
    await page.goto('/launch')
    await connectWallet(page)
    slug = await launchCollection(page, {
      name: `walk-hook-${Date.now()}`,
      type: 'ERC-404',
      venue: /^Uniswap V4 /,
      contract: async (p) => {
        await p.getByRole('textbox', { name: 'Symbol', exact: true }).fill('WHOOK')
        await p.getByRole('spinbutton', { name: 'NFT supply' }).fill('50')
        await p.getByRole('textbox', { name: 'Piece art link' }).fill('ipfs://walk-hook/')
      },
    })
    const instance = await client.readContract({
      address: deployed.MasterRegistryV1,
      abi: masterRegistryV1Abi,
      functionName: 'resolveName',
      args: [slug],
    })
    const read = (functionName: 'bondingOpenTime' | 'graduated') =>
      client.readContract({ address: instance, abi: erc404BondingInstanceAbi, functionName })

    await reopen(page, slug)
    let admin = await openCreatorAdmin(page)
    await button(admin, 'in 1 hour').click()
    await sends(button(admin, 'set open time'))
    expect(await read('bondingOpenTime')).toBeGreaterThan(0n)
    await reopen(page, slug)
    admin = await openCreatorAdmin(page)
    await button(admin, '7 days after open').click()
    await sends(button(admin, 'set maturity time'))
    await sends(button(admin, 'activate bonding'))

    snapshot = await testClient.snapshot()
    await testClient.increaseTime({ seconds: 2 * 3600 })
    await testClient.mine({ blocks: 1 })
    await page.clock.install({ time: Date.now() + 2 * 3600 * 1000 })
    await reopen(page, slug)
    await page.getByTestId('erc404-amount-input').fill('0.1')
    await sends(button(page.getByTestId('erc404-swap'), 'buy').last())

    await testClient.increaseTime({ seconds: 8 * 24 * 3600 })
    await testClient.mine({ blocks: 1 })
    await page.clock.install({ time: Date.now() + (8 * 24 + 2) * 3600 * 1000 })
    await reopen(page, slug)
    admin = await openCreatorAdmin(page)
    await sends(admin.getByTestId('erc404-admin-deploy-liquidity'))
    expect(await read('graduated')).toBe(true)

    // ── B-6 · buy on the hooked pool, then approve and sell back through AlignmentHookSwapRouter ──
    await reopen(page, slug)
    const swap = page.getByTestId('erc404-graduated-swap')
    await swap.getByTestId('erc404-graduated-amount-input').fill('0.01')
    await expect(swap.getByTestId('erc404-graduated-quote')).not.toContainText('—', {
      timeout: 20_000,
    })
    await sends(swap.getByTestId('erc404-graduated-swap-submit'))
    await reopen(page, slug)
    await swap.getByTestId('erc404-graduated-direction-sell').click()
    await swap.getByTestId('erc404-graduated-amount-input').fill('1000')
    if (await swap.getByTestId('erc404-graduated-approve').isVisible()) {
      await sends(swap.getByTestId('erc404-graduated-approve'))
    }
    await expect(swap.getByTestId('erc404-graduated-quote')).not.toContainText('—', {
      timeout: 20_000,
    })
    await sends(swap.getByTestId('erc404-graduated-swap-submit'))
  })
})
