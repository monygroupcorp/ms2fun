/**
 * @fork — proves the styleUri renderer: a collection created WITH a styleUri has that CSS applied to
 * its page (the `has-project-style` body flag + an injected <style data-project-style>). Drives the
 * REAL stepped launch wizard with the injected auto-signing wallet.
 */
import { test, expect, connectWallet } from './fixtures/anvilWallet'
import { launchErc1155 } from './fixtures/launch'

test('a collection styleUri is fetched and applied to its page @fork', async ({ page }) => {
  await page.goto('/launch')
  await connectWallet(page)

  // Style URI lives on the Collection-page step (a page concern, not a contract one). Distinctive
  // inline CSS scoped to the documented body flag.
  await launchErc1155(page, {
    name: `Styled-${Date.now()}`,
    styleUri: 'data:text/css,body.has-project-style{--seed-style-applied:1}',
  })

  // The renderer reads styleUri(), injects the CSS, and flags <body>.
  await expect(page.locator('body.has-project-style')).toBeVisible({ timeout: 15_000 })
  await expect(page.locator('style[data-project-style]')).toHaveCount(1)
  const applied = await page.evaluate(() =>
    getComputedStyle(document.body).getPropertyValue('--seed-style-applied').trim(),
  )
  expect(applied).toBe('1')
})
