/**
 * @fork — proves the styleUri renderer: a collection created WITH a styleUri has that CSS applied to
 * its page (the `has-project-style` body flag + an injected <style data-project-style>). Drives the
 * REAL stepped launch wizard with the injected auto-signing wallet.
 */
import { test, expect, connectWallet, TEST_ACCOUNT } from './fixtures/anvilWallet'

test('a collection styleUri is fetched and applied to its page @fork', async ({ page }) => {
  await page.goto('/launch')
  await connectWallet(page)

  // ERC-1155 is the wizard's default contract type — fill core details on the Contract step.
  // Labels carry a required-asterisk span, so match by prefix, not exact.
  // The Contract step no longer carries Name/Collection-metadata fields — name is set later via
  // #cmf-name on the Collection-page step, and metadataURI is no longer a user-facing field.
  const name = `Styled-${Date.now()}`
  await page.getByLabel(/^Creator/).fill(TEST_ACCOUNT)

  // Contract → Gating (skip) → Alignment → Collection page → Review. The stepper skips N/A steps.
  await page.getByRole('button', { name: /Continue/ }).click() // → Gating
  await page.getByRole('button', { name: /Continue/ }).click() // → Alignment
  // Target-first picker: pick the seeded community target with every venue deployed (MS2), then
  // its Aave vault — this spec only needs a working alignment vault, not a specific flavor.
  await page.getByRole('button', { name: /Milady-Station-2/ }).click()
  await page.getByRole('button', { name: /^Aave/ }).click()
  await page.getByRole('button', { name: /Continue/ }).click() // → Collection page
  await page.locator('#cmf-name').fill(name)
  // Style URI now lives on the Collection-page step (it's a page concern, not a contract one).
  // Distinctive inline CSS scoped to the documented body flag.
  await page
    .getByLabel(/^Style URI/)
    .fill('data:text/css,body.has-project-style{--seed-style-applied:1}')
  await page.getByRole('button', { name: /Continue/ }).click() // → Review & deploy

  await page.getByRole('button', { name: 'Deploy collection' }).click()
  // ERC-1155 offers a post-create "add an edition" step before redirecting; this spec doesn't
  // need an edition, so skip it. The redirect then lands on the slug URL (`/${chainId}/${slug}`),
  // not `/collection/0x...`.
  await page.getByRole('button', { name: 'Skip for now' }).click()
  await page.waitForURL((url) => !url.pathname.startsWith('/launch'), { timeout: 30_000 })

  // The renderer reads styleUri(), injects the CSS, and flags <body>.
  await expect(page.locator('body.has-project-style')).toBeVisible({ timeout: 15_000 })
  await expect(page.locator('style[data-project-style]')).toHaveCount(1)
  const applied = await page.evaluate(() =>
    getComputedStyle(document.body).getPropertyValue('--seed-style-applied').trim(),
  )
  expect(applied).toBe('1')
})
