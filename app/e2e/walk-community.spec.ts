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
import {
  createWalletClient,
  encodeFunctionData,
  http,
  keccak256,
  parseAbi,
  parseEther,
  parseEventLogs,
  toHex,
  type Address,
  type Page,
} from 'viem'
import {
  adminTest,
  test,
  walletTest,
  expect,
  connectWallet,
  collectorTest,
  ADMIN,
  ANVIL_RPC,
  COLLECTOR,
  TEST_ACCOUNT,
} from './fixtures/anvilWallet'
import { goToStep, launchErc1155 } from './fixtures/launch'
import {
  client,
  deployed,
  forkChain,
  freshAddress,
  seedVault,
  sends,
  testClient,
} from './fixtures/walk'
import { alignmentEndowmentVaultAbi, alignmentRegistryV1Abi } from '../src/generated/contracts'

const PETRAVOICE = 4n
const vault = seedVault('AaveEndowment', Number(PETRAVOICE))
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

/*
 * C-19 and B-16 deliver a community share the vault is HOLDING, and an endowment vault holds it only
 * while its target has no payout address — with one set, harvest pays the share out at once. So
 * this group makes a target of its own, harvests before the operator pins its payout, and then
 * delivers the held share once from each page (reverting between, so both deliver the same share).
 */
test.describe.serial('walk C-19, B-16 · a held community share, delivered', () => {
  let snapshot: `0x${string}` = '0x'
  let targetId = 0n
  let endowment: Address = '0x'
  let slug = ''
  const title = `Walk Endowment ${Date.now()}`
  test.beforeAll(async () => {
    snapshot = await testClient.snapshot()
  })
  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
  })

  adminTest('the operator registers a target with no payout yet @fork', async ({ page }) => {
    const token = freshAddress()
    await page.goto('/admin')
    await connectWallet(page)
    await page.getByLabel('target title', { exact: true }).fill(title)
    await page.getByLabel('target description', { exact: true }).fill('an endowment the walk makes')
    await page.getByLabel('target metadata URI', { exact: true }).fill('ipfs://walk-endowment')
    await page.getByLabel('asset token address', { exact: true }).fill(token)
    await page.getByLabel('asset symbol', { exact: true }).fill('WEND')
    await sends(page.getByRole('button', { name: 'register target', exact: true }))
    const logs = await client.getContractEvents({
      ...registry,
      eventName: 'AlignmentTargetRegistered',
      fromBlock: 0n,
    })
    targetId = logs.filter((l) => l.args.title === title).at(-1)!.args.targetId!

    // The endowment factory's owner deploys the target's vault, which registers itself. An
    // operator's deploy, not an app write.
    const factory = (
      JSON.parse(
        readFileSync(
          fileURLToPath(new URL('../../contracts/deployments/anvil.json', import.meta.url)),
          'utf8',
        ),
      ) as { factories: { AAVE: Address } }
    ).factories.AAVE
    const hash = await testClient.sendUnsignedTransaction({
      from: TEST_ACCOUNT,
      to: factory,
      data: encodeFunctionData({
        abi: parseAbi([
          'function deployVault(bytes32 salt, address alignmentToken, uint256 targetId)',
        ]),
        args: [keccak256(toHex(title)), token, targetId],
      }),
    })
    const receipt = await client.waitForTransactionReceipt({ hash })
    expect(receipt.status).toBe('success')
    const [registered] = parseEventLogs({
      abi: parseAbi([
        'event VaultRegistered(address indexed vault, address indexed creator, string name, uint256 indexed targetId)',
      ]),
      logs: receipt.logs,
    })
    endowment = registered!.args.vault
  })

  test('a creator launches on it, pays in, and the yield is harvested @fork', async ({ page }) => {
    test.setTimeout(180_000)
    await page.goto('/launch')
    await connectWallet(page)
    slug = await launchErc1155(page, {
      name: `walk-endow-${Date.now()}`,
      community: new RegExp(`^${title}`),
      venue: /^Aave /,
      firstEdition: async (p) => {
        await p.getByRole('textbox', { name: 'Title', exact: true }).fill('Endowment edition')
        await p.getByRole('spinbutton', { name: 'Base price ETH' }).fill('0.01')
        await p.getByRole('textbox', { name: 'Edition metadata URI' }).fill('ipfs://walk-endow')
        await sends(p.getByRole('button', { name: 'Add edition', exact: true }))
      },
    })
    await page.getByRole('spinbutton', { name: 'mint amount' }).first().fill('10')
    await sends(page.getByRole('button', { name: 'mint', exact: true }).first())
    const admin = page.getByRole('group').filter({ hasText: 'CREATOR ADMIN' })
    await admin.locator('summary').click()
    await admin.getByLabel('withdraw amount in ETH').fill('0.1')
    await sends(admin.getByRole('button', { name: 'withdraw', exact: true }))

    await accrue(page)
    await page.goto(`/1337/${slug}`)
    await connectWallet(page)
    const panel = page.getByTestId('vault-panel')
    await panel.locator('summary').click()
    await sends(panel.getByRole('button', { name: 'harvest', exact: true }))
  })

  adminTest('the operator pins the payout @fork', async ({ page }) => {
    await page.goto('/admin')
    await connectWallet(page)
    await page.getByLabel('payout target id', { exact: true }).fill(targetId.toString())
    await page.getByLabel('community payout address', { exact: true }).fill(freshAddress())
    await sends(page.getByRole('button', { name: 'pin payout', exact: true }))
  })

  test('the held share is delivered from the collection page, and from the vault page @fork', async ({
    page,
  }) => {
    // C-19 · from the collection's endowment panel
    const before = await testClient.snapshot()
    await page.goto(`/1337/${slug}`)
    await connectWallet(page)
    const panel = page.getByTestId('vault-panel')
    await panel.locator('summary').click()
    await sends(panel.getByTestId('vault-flush-target'))
    await testClient.revert({ id: before })

    // B-16 · the same share, from the vault page
    await page.goto(`/vault/${endowment}`)
    await connectWallet(page)
    await sends(page.getByTestId('vault-payout-deliver'))
  })
})

/*
 * B-21 … B-23 on a liquidity vault's benefactor position. A wallet becomes a benefactor of a Uni or
 * ZAMM vault by sending it ETH directly — a plain transfer, which the app offers no button for — and
 * its contribution becomes shares at the next conversion, a keeper's call. Both are done here off
 * the page; everything the position section offers is then walked from it.
 */
test.describe.serial('walk B-21 … B-23 · a benefactor position, its claim and its delegate', () => {
  const zamm = seedVault('ZAMM', 2)
  let snapshot: `0x${string}` = '0x'
  test.beforeAll(async () => {
    snapshot = await testClient.snapshot()
    const pay = await testClient.sendUnsignedTransaction({
      from: COLLECTOR,
      to: zamm,
      value: parseEther('0.002'),
    })
    expect((await client.waitForTransactionReceipt({ hash: pay })).status).toBe('success')
    const convert = await testClient.sendUnsignedTransaction({
      from: TEST_ACCOUNT,
      to: zamm,
      data: encodeFunctionData({
        abi: parseAbi([
          'function convertAndAddLiquidity(uint256 minTokenOut, uint256 minEth, uint256 minToken)',
        ]),
        args: [1n, 0n, 0n],
      }),
    })
    expect((await client.waitForTransactionReceipt({ hash: convert })).status).toBe('success')
  })
  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
  })

  collectorTest('the benefactor claims, then names a delegate @fork', async ({ page }) => {
    await page.goto(`/vault/${zamm}`)
    await connectWallet(page)

    // `lpVaultAbi.withdrawProtocolFees` and the LP leg of `communityPayoutAbi.withdrawTargetFees`
    // stay unwalked here. Both pay out of `accumulatedProtocolFees`/`accumulatedTargetFees`, which
    // only a real LP-fee collection (`_collectAndAccrueNow`/`_harvestAccruedFees`, run from
    // `convertAndAddLiquidity` or a benefactor's own `claimFees`) can credit — and that in turn needs
    // real swap-fee growth on the aligned pool since the position's last collection, not merely a
    // contribution and a convert. This vault's position was opened fresh by the convert above, so
    // there is nothing to collect yet: the protocol-cut section renders nothing at all (zero hides
    // the whole section, not just the button — see `VaultDeliveries`), and the community-cut
    // delivery is on the page but disabled with "no fees waiting". Putting real volume through a
    // target's own aligned pool — one this walk does not seed or trade against — is what would move
    // both: this is the "LP swap-fee accrual on a graduated pool" the walk-last-nine-writes goal
    // names as the reason most of its nine were still unwalked.
    await expect(page.getByTestId('vault-deliveries')).toHaveCount(0)
    await expect(page.getByTestId('vault-payout-deliver')).toBeDisabled()

    const position = page.getByTestId('vault-benefactor-position')
    await sends(position.getByTestId('vault-position-claim'))
    await position.getByRole('textbox', { name: 'pay this wallet’s claims to' }).fill(ADMIN)
    await sends(position.getByTestId('vault-position-delegate-btn'))
  })

  adminTest('the delegate claims for the benefactor that named it @fork', async ({ page }) => {
    await page.goto(`/vault/${zamm}`)
    await connectWallet(page)
    const position = page.getByTestId('vault-benefactor-position')
    await position
      .getByRole('textbox', { name: 'claim for benefactors who delegated to you' })
      .fill(COLLECTOR)
    await sends(position.getByTestId('vault-position-claim-for-btn'))
  })

  collectorTest('the benefactor revokes the delegate @fork', async ({ page }) => {
    await page.goto(`/vault/${zamm}`)
    await connectWallet(page)
    const position = page.getByTestId('vault-benefactor-position')
    await position.getByRole('textbox', { name: 'pay this wallet’s claims to' }).fill('')
    await sends(position.getByTestId('vault-position-delegate-btn'))
  })
})

/*
 * B-17 · an ambassador deploys an endowment's corpus down to a sliver, closing the funding round and
 * parking the residue. The app has no control for the deploy — manifest: "the deploy is sent from
 * the ambassador's own wallet" — so it is sent here the same way, off-app, as the seated ambassador,
 * on a target this group makes so the round it closes is real and the residue that follows it is too.
 */
test.describe.serial('walk B-17 · a closed funding round, its residue delivered', () => {
  let snapshot: `0x${string}` = '0x'
  let targetId = 0n
  let endowment: Address = '0x'
  let ambassador: Address = '0x'
  const title = `Walk Residue ${Date.now()}`

  test.beforeAll(async () => {
    snapshot = await testClient.snapshot()
  })
  test.afterAll(async () => {
    if (snapshot !== '0x') await testClient.revert({ id: snapshot })
  })

  adminTest(
    'the operator registers a target, pins its payout, and seats an ambassador @fork',
    async ({ page }) => {
      const token = freshAddress()
      await page.goto('/admin')
      await connectWallet(page)
      await page.getByLabel('target title', { exact: true }).fill(title)
      await page
        .getByLabel('target description', { exact: true })
        .fill('a target the walk closes a round on')
      await page.getByLabel('target metadata URI', { exact: true }).fill('ipfs://walk-residue')
      await page.getByLabel('asset token address', { exact: true }).fill(token)
      await page.getByLabel('asset symbol', { exact: true }).fill('WRES')
      await sends(page.getByRole('button', { name: 'register target', exact: true }))
      const logs = await client.getContractEvents({
        ...registry,
        eventName: 'AlignmentTargetRegistered',
        fromBlock: 0n,
      })
      targetId = logs.filter((l) => l.args.title === title).at(-1)!.args.targetId!

      await page.getByLabel('payout target id', { exact: true }).fill(targetId.toString())
      await page.getByLabel('community payout address', { exact: true }).fill(freshAddress())
      await sends(page.getByRole('button', { name: 'pin payout', exact: true }))

      ambassador = freshAddress()
      await testClient.setBalance({ address: ambassador, value: parseEther('1') })
      await page.getByLabel('ambassador target id', { exact: true }).fill(targetId.toString())
      await page.getByLabel('ambassador address', { exact: true }).fill(ambassador)
      await sends(page.getByRole('button', { name: 'add ambassador', exact: true }))

      // The endowment factory's owner deploys the target's vault, which registers itself — an
      // operator's deploy, not an app write (mirrors the C-19/B-16 setup above).
      const factory = (
        JSON.parse(
          readFileSync(
            fileURLToPath(new URL('../../contracts/deployments/anvil.json', import.meta.url)),
            'utf8',
          ),
        ) as { factories: { AAVE: Address } }
      ).factories.AAVE
      const hash = await testClient.sendUnsignedTransaction({
        from: TEST_ACCOUNT,
        to: factory,
        data: encodeFunctionData({
          abi: parseAbi([
            'function deployVault(bytes32 salt, address alignmentToken, uint256 targetId)',
          ]),
          args: [keccak256(toHex(title)), token, targetId],
        }),
      })
      const receipt = await client.waitForTransactionReceipt({ hash })
      expect(receipt.status).toBe('success')
      const [registered] = parseEventLogs({
        abi: parseAbi([
          'event VaultRegistered(address indexed vault, address indexed creator, string name, uint256 indexed targetId)',
        ]),
        logs: receipt.logs,
      })
      endowment = registered!.args.vault
    },
  )

  test('a creator launches on it and settles principal into the vault @fork', async ({ page }) => {
    test.setTimeout(180_000)
    await page.goto('/launch')
    await connectWallet(page)
    await launchErc1155(page, {
      name: `walk-residue-${Date.now()}`,
      community: new RegExp(`^${title}`),
      venue: /^Aave /,
      firstEdition: async (p) => {
        await p.getByRole('textbox', { name: 'Title', exact: true }).fill('Residue edition')
        await p.getByRole('spinbutton', { name: 'Base price ETH' }).fill('0.01')
        await p
          .getByRole('textbox', { name: 'Edition metadata URI' })
          .fill('ipfs://walk-residue-ed')
        await sends(p.getByRole('button', { name: 'Add edition', exact: true }))
      },
    })
    await page.getByRole('spinbutton', { name: 'mint amount' }).first().fill('10')
    await sends(page.getByRole('button', { name: 'mint', exact: true }).first())
    const admin = page.getByRole('group').filter({ hasText: 'CREATOR ADMIN' })
    await admin.locator('summary').click()
    await admin.getByLabel('withdraw amount in ETH').fill('0.1')
    await sends(admin.getByRole('button', { name: 'withdraw', exact: true }))
  })

  test('B-17 · the ambassador deploys the corpus to a sliver off-app, and the residue is delivered on it @fork', async ({
    page,
  }) => {
    // Off-app, as the seated ambassador: `execute()` redeems the requested value out of the Aave
    // position. Draining to 1 wei of basis crosses `_closeRoundIfPriceCollapsed`'s floor
    // (`basis * MIN_SHARE_PRICE_INVERSE < shares`) for any deposit this size, closing the round and
    // parking what was redeemed as `roundResidue`.
    const vaultContract = { address: endowment, abi: alignmentEndowmentVaultAbi } as const
    const corpus = await client.readContract({ ...vaultContract, functionName: 'deployableCorpus' })
    expect(corpus).toBeGreaterThan(0n)
    await testClient.impersonateAccount({ address: ambassador })
    const ambassadorWallet = createWalletClient({
      account: ambassador,
      chain: forkChain,
      transport: http(ANVIL_RPC),
    })
    const hash = await ambassadorWallet.writeContract({
      ...vaultContract,
      functionName: 'execute',
      args: [freshAddress(), corpus - 1n, '0x'],
    })
    const receipt = await client.waitForTransactionReceipt({ hash })
    expect(receipt.status).toBe('success')
    await testClient.stopImpersonatingAccount({ address: ambassador })
    expect(
      await client.readContract({ ...vaultContract, functionName: 'roundResidue' }),
    ).toBeGreaterThan(0n)

    // ── B-17 · deliver the residue, permissionless ────────────────────────────────────────────
    await page.goto(`/vault/${endowment}`)
    await connectWallet(page)
    await sends(page.getByTestId('vault-payout-flush-residue'))
    expect(await client.readContract({ ...vaultContract, functionName: 'roundResidue' })).toBe(0n)
  })
})
