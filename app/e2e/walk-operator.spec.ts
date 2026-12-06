/**
 * @fork — the operator act of the walk (data/walk/manifest.json, O-1 … O-14), through /admin.
 *
 * Every write the admin console can send, sent from the console as the account that owns it, each
 * one required to mine successfully (`sends`). Registries were handed to ADMIN by the seed; the
 * ERC-404 factory, deploy bond, liquidity deployer and treasury stay with the deployer (anvil #0),
 * so the act is two tests, one per owner.
 *
 * Setters are sent the value they already hold where changing it would move another spec's ground
 * (featured bounds, post threshold, bonding fee …): the walk is that the console can send the write
 * and the chain accepts it. What the walk creates — a target, a factory, a vault, a component, an
 * agent, a collection to revoke — is fresh each run, so a second run against the same fork walks
 * the same steps rather than reverting on what the first one left.
 *
 * Two pieces of scaffolding, both fork-only: a factory and a vault the registry has never seen are
 * stand-ins planted with `anvil_setCode` (`plantStub`), answering `protocol()` and
 * `alignmentToken()` with real values; and the treasury's ERC-721 rescue is pointed at a stub whose
 * `transferFrom` succeeds. The registry and treasury calls made against them are the real ones.
 */
import {
  createWalletClient,
  encodeFunctionData,
  erc20Abi,
  http,
  parseEther,
  type Address,
} from 'viem'
import type { Page } from '@playwright/test'
import {
  test as deployerTest,
  adminTest,
  expect,
  connectWallet,
  ADMIN,
  ANVIL_RPC,
  TEST_ACCOUNT,
} from './fixtures/anvilWallet'
import { launchErc1155 } from './fixtures/launch'
import {
  client,
  deployBlock,
  deployed,
  forkChain,
  freshAddress,
  plantStub,
  sends,
  testClient,
} from './fixtures/walk'
import {
  alignmentRegistryV1Abi,
  alignmentTargetRequestRegistryAbi,
  featuredQueueManagerAbi,
  globalMessageRegistryAbi,
  masterRegistryV1Abi,
} from '../src/generated/contracts'

// anvil #0 is unlocked — used only to submit a request this spec's own O-5 step then rejects, so
// O-5 has something pending regardless of what order the other target-request specs ran in.
const requester = createWalletClient({
  account: TEST_ACCOUNT,
  chain: forkChain,
  transport: http(ANVIL_RPC),
})

const WETH = '0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2' as Address

const button = (page: Page, name: string) => page.getByRole('button', { name, exact: true })
const field = (page: Page, label: string) => page.getByLabel(label, { exact: true })

/** The id the registry gave the newest target titled `title`. */
async function targetIdOf(title: string): Promise<bigint> {
  const logs = await client.getContractEvents({
    address: deployed.AlignmentRegistryV1,
    abi: alignmentRegistryV1Abi,
    eventName: 'AlignmentTargetRegistered',
    fromBlock: deployBlock,
  })
  const hit = logs.filter((l) => l.args.title === title).at(-1)
  if (!hit?.args.targetId) throw new Error(`no target registered as ${title}`)
  return hit.args.targetId
}

adminTest('walk O-1 … O-13 · the registries, as their owner @fork', async ({ page }) => {
  adminTest.setTimeout(240_000)
  const run = Date.now()

  // ── O-4 · register a target (its token is fresh), then update it ──────────────────────────
  const token = freshAddress()
  const title = `Walk Target ${run}`
  await page.goto('/admin')
  await connectWallet(page)
  await field(page, 'target title').fill(title)
  await field(page, 'target description').fill('registered by the operator walk')
  await field(page, 'target metadata URI').fill('ipfs://walk')
  await field(page, 'asset token address').fill(token)
  await field(page, 'asset symbol').fill('WALK')
  await field(page, 'asset info').fill('walk asset')
  await sends(button(page, 'register target'))
  const targetId = await targetIdOf(title)

  await field(page, 'update target id').fill(targetId.toString())
  await field(page, 'updated description').fill('updated by the operator walk')
  await field(page, 'updated metadata URI').fill('ipfs://walk-updated')
  await sends(button(page, 'update target'))
  const target = await client.readContract({
    address: deployed.AlignmentRegistryV1,
    abi: alignmentRegistryV1Abi,
    functionName: 'getAlignmentTarget',
    args: [targetId],
  })
  expect(target.description).toBe('updated by the operator walk')

  await field(page, 'payout target id').fill(targetId.toString())
  await field(page, 'community payout address').fill(freshAddress())
  await sends(button(page, 'pin payout'))

  // ── O-13 · add, then remove, an ambassador on it ───────────────────────────────────────────
  const ambassador = freshAddress()
  await field(page, 'ambassador target id').fill(targetId.toString())
  await field(page, 'ambassador address').fill(ambassador)
  await sends(button(page, 'add ambassador'))
  await sends(button(page, 'remove ambassador'))

  // ── O-1 · register a factory and a vault the registry has never seen ───────────────────────
  // The factory answers protocol() with the treasury; the vault answers alignmentToken() with the
  // target's own token, which is what registerVault checks the target for.
  const factory = await plantStub(deployed.ProtocolTreasuryV1)
  await field(page, 'factory address').fill(factory)
  await field(page, 'contract type').fill('ERC1155')
  await field(page, 'title').fill(`walk-factory-${run}`)
  await field(page, 'display title').fill('Walk factory')
  await page.getByTestId('admin-register-factory-meta').fill('ipfs://walk-factory')
  await page.getByTestId('admin-register-factory-creator').fill(ADMIN)
  await sends(button(page, 'register factory'))
  expect(
    await client.readContract({
      address: deployed.MasterRegistryV1,
      abi: masterRegistryV1Abi,
      functionName: 'registeredFactories',
      args: [factory],
    }),
  ).toBe(true)

  const vault = await plantStub(token)
  await field(page, 'vault address').fill(vault)
  await page.getByTestId('admin-register-vault-creator').fill(ADMIN)
  await field(page, 'vault name').fill(`Walk vault ${run}`)
  await field(page, 'vault metadata uri').fill('ipfs://walk-vault')
  await field(page, 'target id').fill(targetId.toString())
  await sends(button(page, 'register vault'))

  // ── O-9 · deactivate both again ────────────────────────────────────────────────────────────
  await field(page, 'factory address to deactivate').fill(factory)
  await sends(button(page, 'deactivate factory'))
  await field(page, 'vault address to deactivate').fill(vault)
  await sends(button(page, 'deactivate vault'))

  // ── O-10 · deactivate the target the walk registered ───────────────────────────────────────
  await field(page, 'deactivate target id').fill(targetId.toString())
  await sends(button(page, 'deactivate target'))
  expect(
    await client.readContract({
      address: deployed.AlignmentRegistryV1,
      abi: alignmentRegistryV1Abi,
      functionName: 'isAlignmentTargetActive',
      args: [targetId],
    }),
  ).toBe(false)

  // ── O-12 · request-registry parameters, re-sent at the values they hold ────────────────────
  await field(page, 'target request deposit in ETH').fill('0.05')
  await sends(button(page, 'set deposit'))
  await field(page, 'maximum pending target requests').fill('50')
  await sends(button(page, 'set max pending'))
  await field(page, 'target request TTL in days').fill('30')
  await sends(button(page, 'set TTL'))

  // ── O-5 · reject a pending request (its deposit is refunded) ───────────────────────────────
  // Submitted here, off-app as anvil #0 (the admin-panels and target-request specs each approve
  // their own, so neither reliably leaves one pending for this step to find): a request this test
  // owns end to end, rejected rather than approved so O-5 is actually exercised somewhere.
  const rejectToken = freshAddress()
  const rejectDeposit = await client.readContract({
    address: deployed.AlignmentTargetRequestRegistry,
    abi: alignmentTargetRequestRegistryAbi,
    functionName: 'requestDeposit',
  })
  const rejectHash = await requester.writeContract({
    address: deployed.AlignmentTargetRequestRegistry,
    abi: alignmentTargetRequestRegistryAbi,
    functionName: 'submitRequest',
    args: [
      rejectToken,
      `Walk Reject Target ${run}`,
      'submitted for the operator walk to reject',
      'ipfs://walk-reject',
      [{ token: rejectToken, symbol: 'WREJ', info: 'walk reject asset', metadataURI: '' }],
    ],
    value: rejectDeposit,
  })
  await client.waitForTransactionReceipt({ hash: rejectHash })
  await page.reload()
  await connectWallet(page)
  const requests = page.getByTestId('admin-target-requests')
  await expect(requests.getByRole('button', { name: 'reject + refund' }).first()).toBeVisible({
    timeout: 15_000,
  })
  await sends(requests.getByRole('button', { name: 'reject + refund' }).first())

  // ── O-6 · approve a component, then revoke it ──────────────────────────────────────────────
  const component = freshAddress()
  await page.getByTestId('admin-component-address').fill(component)
  await page.getByTestId('admin-component-tag').fill('walk_component')
  await page.getByTestId('admin-component-name').fill('Walk component')
  await sends(button(page, 'approve component'))
  await page.getByTestId('admin-revoke-component-address').fill(component)
  await sends(button(page, 'revoke component'))

  // ── O-3 · featured-queue configuration, at the values it holds ─────────────────────────────
  const fqm = { address: deployed.FeaturedQueueManager, abi: featuredQueueManagerAbi } as const
  const decay = await client.readContract({ ...fqm, functionName: 'dailyDecayRate' })
  await field(page, 'featured daily decay rate').fill(decay.toString())
  await sends(button(page, 'set decay rate'))
  await field(page, 'minimum featured duration in days').fill('7')
  await field(page, 'maximum featured duration in days').fill('365')
  await sends(button(page, 'set bounds'))
  const maxSize = await client.readContract({ ...fqm, functionName: 'maxFeaturedSize' })
  await field(page, 'maximum featured size').fill(maxSize.toString())
  await sends(button(page, 'set max size'))

  // ── O-7 · authorize an agent, name an emergency revoker, and revoke the agent as it ─────────
  // revokeAgent answers only to the emergency revoker, not to the owner, so the owner names itself
  // revoker first.
  const agent = freshAddress()
  await field(page, 'agent address').fill(agent)
  await sends(button(page, 'set agent'))
  await field(page, 'emergency revoker address').fill(ADMIN)
  await sends(button(page, 'set revoker'))
  await field(page, 'agent address to revoke').fill(agent)
  await sends(button(page, 'revoke agent'))

  // ── O-2 (board half) · the post threshold, at the value it holds ───────────────────────────
  const threshold = await client.readContract({
    address: deployed.GlobalMessageRegistry,
    abi: globalMessageRegistryAbi,
    functionName: 'postThreshold',
  })
  await field(page, 'post threshold in ETH').fill(threshold === 0n ? '0' : threshold.toString())
  await sends(button(page, 'set threshold'))

  // ── O-8 · revoke a collection — one this walk launches, so no seeded one is touched ────────
  await page.goto('/launch')
  await connectWallet(page)
  const slug = await launchErc1155(page, { name: `walk-revoke-${run}` })
  const instance = await client.readContract({
    address: deployed.MasterRegistryV1,
    abi: masterRegistryV1Abi,
    functionName: 'resolveName',
    args: [slug],
  })
  await page.goto('/admin')
  await connectWallet(page)
  await field(page, 'instance address to revoke').fill(instance)
  await sends(button(page, 'revoke instance'))
  expect(
    await client.readContract({
      address: deployed.MasterRegistryV1,
      abi: masterRegistryV1Abi,
      functionName: 'isRegisteredInstance',
      args: [instance],
    }),
  ).toBe(false)
})

deployerTest(
  'walk O-2, O-11, O-14 · economics and treasury, as the deployer @fork',
  async ({ page }) => {
    deployerTest.setTimeout(180_000)
    await page.goto('/admin')
    await connectWallet(page)

    // ── O-2 · graduation economics and deploy bond, at the values they hold ────────────────────
    await field(page, 'bonding fee in basis points').fill('100')
    await sends(button(page, 'set bonding fee'))
    await field(page, 'graduation pool floor in ETH').fill('1')
    await sends(button(page, 'set pool floor'))
    await field(page, 'first bracket breakpoint in ETH').fill('4')
    await field(page, 'second bracket breakpoint in ETH').fill('20')
    await field(page, 'first bracket rate in bps').fill('5000')
    await field(page, 'second bracket rate in bps').fill('2500')
    await field(page, 'third bracket rate in bps').fill('1000')
    await sends(button(page, 'set brackets'))
    await field(page, 'creator bond amount in ETH').fill('0')
    await sends(button(page, 'set bond'))
    await field(page, 'bond grace period in days').fill('30')
    await sends(button(page, 'set grace'))
    await field(page, 'max bond duration in days').fill('180')
    await sends(button(page, 'set max duration'))

    // ── O-14 · protocol-owned liquidity, left off ──────────────────────────────────────────────
    await field(page, 'protocol-owned liquidity address').fill(
      '0x0000000000000000000000000000000000000000',
    )
    await sends(button(page, 'set POL address'))
    await field(page, 'POL fee cut in basis points').fill('0')
    await sends(button(page, 'set POL fee cut'))

    // ── O-11 · treasury withdrawals: ETH, an ERC-20 it holds, and an ERC-721 rescue ─────────────
    await field(page, 'ETH recipient').fill(TEST_ACCOUNT)
    await field(page, 'ETH amount').fill('0.001')
    await sends(button(page, 'withdraw ETH'))

    // Give the treasury some WETH to withdraw: wrap as #0 and transfer it in, off-UI.
    const amount = parseEther('0.01')
    const wrap = await testClient.sendUnsignedTransaction({
      from: TEST_ACCOUNT,
      to: WETH,
      data: '0xd0e30db0', // deposit()
      value: amount,
    })
    await client.waitForTransactionReceipt({ hash: wrap })
    const fund = await testClient.sendUnsignedTransaction({
      from: TEST_ACCOUNT,
      to: WETH,
      data: encodeFunctionData({
        abi: erc20Abi,
        functionName: 'transfer',
        args: [deployed.ProtocolTreasuryV1, amount],
      }),
    })
    await client.waitForTransactionReceipt({ hash: fund })
    const held = await client.readContract({
      address: WETH,
      abi: erc20Abi,
      functionName: 'balanceOf',
      args: [deployed.ProtocolTreasuryV1],
    })
    await field(page, 'ERC20 token').fill(WETH)
    await field(page, 'ERC20 recipient').fill(TEST_ACCOUNT)
    await field(page, 'ERC20 amount').fill(amount.toString())
    await sends(button(page, 'withdraw ERC20'))
    expect(
      await client.readContract({
        address: WETH,
        abi: erc20Abi,
        functionName: 'balanceOf',
        args: [deployed.ProtocolTreasuryV1],
      }),
    ).toBe(held - amount)

    const nft = await plantStub(1n)
    await field(page, 'ERC721 token').fill(nft)
    await field(page, 'ERC721 recipient').fill(TEST_ACCOUNT)
    await field(page, 'ERC721 token id').fill('1')
    await sends(button(page, 'withdraw ERC721'))
  },
)
