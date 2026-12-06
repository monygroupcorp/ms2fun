/**
 * @fork — the walk steps that live on a page of their own rather than on a collection
 * (data/walk/manifest.json B-14, B-20, B-24 … B-26): a profile, a curation, the target-request
 * queue's expiry.
 *
 * Walked as anvil #1 (`collectorTest`), so the profile it saves and clears is not one another spec
 * reads.
 */
import { collectorTest as test, expect, connectWallet, ADMIN } from './fixtures/anvilWallet'
import { client, deployed, freshAddress, sends, testClient } from './fixtures/walk'
import { alignmentTargetRequestRegistryAbi } from '../src/generated/contracts'

test('walk B-14 · save a profile, then clear it @fork', async ({ page }) => {
  await page.goto('/profile')
  await connectWallet(page)
  // "Set up your profile" for a wallet with none, "Edit" for one that has one.
  await page.getByRole('button', { name: /^(Edit|Set up your profile)$/ }).click()
  await page.getByRole('textbox', { name: 'Name' }).fill('Walk collector')
  await page.getByRole('textbox', { name: 'Bio' }).fill('saved by the walk')
  await sends(page.getByRole('button', { name: 'Save profile' }))
  await expect(page.getByRole('heading', { name: 'Walk collector' })).toBeVisible({
    timeout: 20_000,
  })
  await sends(page.getByTestId('profile-clear'))
})

test('walk B-24 … B-26 · publish a curation, edit it, take it off view, grant and revoke @fork', async ({
  page,
}) => {
  await page.goto('/curations')
  await connectWallet(page)
  await page.getByRole('button', { name: 'Create a curation' }).click()
  const title = `Walk set ${Date.now()}`
  await page.getByRole('textbox', { name: 'Title' }).fill(title)
  await page.getByRole('textbox', { name: 'Note' }).fill('published by the walk')
  await sends(page.getByRole('button', { name: 'Publish curation' }))
  await page.getByRole('link', { name: new RegExp(title) }).click()
  await expect(page).toHaveURL(/\/curation\/\d+/, { timeout: 20_000 })

  // B-25 · edit the set (setCurationURI), then take it off view and put it back (setRetired)
  await page.getByRole('button', { name: 'Edit', exact: true }).click()
  await page.getByRole('textbox', { name: 'Note' }).fill('edited by the walk')
  await sends(page.getByRole('button', { name: /^(Save|Publish)/ }).first())
  await sends(page.getByRole('button', { name: 'Take off view' }))
  await sends(page.getByRole('button', { name: 'Put back on view' }))

  // B-26 · grant a collaborator, then revoke them
  await page.getByRole('textbox', { name: 'Collaborator address' }).fill(ADMIN)
  await sends(page.getByRole('button', { name: 'Grant', exact: true }))
  await page.getByRole('textbox', { name: 'Collaborator address' }).fill(ADMIN)
  await sends(page.getByRole('button', { name: 'Revoke', exact: true }))
})

test('walk B-20 · expire a target request nobody acted on @fork', async ({ page }) => {
  const registry = {
    address: deployed.AlignmentTargetRequestRegistry,
    abi: alignmentTargetRequestRegistryAbi,
  } as const
  // The expire control is offered on the requester's own rows, so this wallet submits one first.
  await page.goto('/request-target')
  await connectWallet(page)
  const token = freshAddress()
  await page.getByLabel('community token address').fill(token)
  await page.getByLabel('target title').fill(`Walk request ${Date.now()}`)
  await page.getByLabel('asset 1 token address').fill(token)
  await sends(page.getByTestId('submit-request'))
  const id = await client.readContract({ ...registry, functionName: 'nextRequestId' })

  const ttl = await client.readContract({ ...registry, functionName: 'requestTTL' })
  // The warp is bracketed in a snapshot so it does not leak into specs that share this fork.
  const snapshot = await testClient.snapshot()
  try {
    await testClient.increaseTime({ seconds: Number(ttl) + 3600 })
    await testClient.mine({ blocks: 1 })
    // The page judges expiry by its own clock against the chain's submittedAt; the fork's clock runs
    // ahead of the wall clock, so the page is set to the chain's time, not moved by the warp.
    const { timestamp } = await client.getBlock()
    await page.clock.install({ time: Number(timestamp) * 1000 })
    await page.reload()
    await connectWallet(page)
    await sends(page.getByTestId(`prune-request-${id}`))
  } finally {
    await testClient.revert({ id: snapshot })
  }
})
