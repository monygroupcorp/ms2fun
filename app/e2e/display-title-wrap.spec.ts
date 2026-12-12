/**
 * @fork — display-size titles wrap only between words. The reset's global overflow-wrap: break-word
 * once split an edition titled "GODZAMN, I MISS THE RAGE" into "GODZAM" / "N" at h1 size. Launches an
 * ERC-1155 whose name is one word too long for any column and whose first edition carries that title,
 * then, at desktop and phone width, requires every word of each h1 to sit on a single line, the h1
 * to stay inside the viewport, and the edition title to shrink to fit rather than cut a word. A screenshot of each title is attached to the run.
 */
import type { Locator, Page } from '@playwright/test'
import { test, expect, connectWallet } from './fixtures/anvilWallet'
import { launchErc1155 } from './fixtures/launch'
import { sends } from './fixtures/walk'

const EDITION_TITLE = 'GODZAMN, I MISS THE RAGE'
const WIDTHS = [
  { name: 'desktop', width: 1280, height: 900 },
  { name: 'phone', width: 375, height: 812 },
]

/** Words of the element's text whose glyphs land on more than one line. */
async function splitWords(title: Locator): Promise<string[]> {
  return title.evaluate((el) => {
    const text = el.firstChild
    if (!text || text.nodeType !== Node.TEXT_NODE)
      throw new Error('title is not a single text node')
    const value = text.textContent ?? ''
    const split: string[] = []
    for (const match of value.matchAll(/\S+/g)) {
      const range = document.createRange()
      range.setStart(text, match.index)
      range.setEnd(text, match.index + match[0].length)
      const tops = new Set(Array.from(range.getClientRects(), (r) => Math.round(r.top)))
      if (tops.size > 1) split.push(match[0])
    }
    return split
  })
}

/**
 * `fits`: every word must show in full — the title shrinks to its widest word rather than cut it. A
 * word too wide even at the fit floor may be cut with an ellipsis, so the one-word collection name
 * is checked only for staying whole-word and inside the viewport.
 */
async function expectWholeWords(page: Page, title: Locator, where: string, fits: boolean) {
  await expect(title).toBeVisible({ timeout: 30_000 })
  await page.evaluate(() => document.fonts.ready)
  expect(await splitWords(title), `words split across lines: ${where}`).toEqual([])
  if (fits) {
    const overflow = await title.evaluate((el) => el.scrollWidth - el.clientWidth)
    expect(overflow, `a word is cut: ${where}`).toBeLessThanOrEqual(1)
  }
  const box = await title.boundingBox()
  const viewport = page.viewportSize()
  expect(
    box && viewport && box.x + box.width <= viewport.width + 1,
    `inside viewport: ${where}`,
  ).toBe(true)
  await test.info().attach(where, { body: await title.screenshot(), contentType: 'image/png' })
}

test('collection and edition titles wrap only between words @fork', async ({ page }) => {
  test.setTimeout(180_000)
  await page.goto('/launch')
  await connectWallet(page)
  const slug = await launchErc1155(page, {
    name: `godzamnimisstherageeverysingleday${Date.now()}`,
    firstEdition: async (p) => {
      await p.getByRole('textbox', { name: 'Title', exact: true }).fill(EDITION_TITLE)
      await p.getByRole('spinbutton', { name: 'Base price ETH' }).fill('0.001')
      await p.getByRole('textbox', { name: 'Edition metadata URI' }).fill('ipfs://godzamn')
      await sends(p.getByRole('button', { name: 'Add edition', exact: true }))
    },
  })

  for (const size of WIDTHS) {
    await page.setViewportSize(size)

    await page.goto(`/1337/${slug}`)
    await expectWholeWords(
      page,
      page.locator('h1').first(),
      `collection title, ${size.name}`,
      false,
    )
    await test.info().attach(`collection page, ${size.name}`, {
      body: await page.screenshot(),
      contentType: 'image/png',
    })
    const card = page.getByRole('heading', { level: 3, name: EDITION_TITLE })
    await expect(card).toBeVisible({ timeout: 30_000 })
    await test.info().attach(`edition card, ${size.name}`, {
      body: await card.screenshot(),
      contentType: 'image/png',
    })

    await page.goto(`/1337/${slug}/edition/1`)
    const edition = page.getByRole('heading', { level: 1, name: EDITION_TITLE })
    await expectWholeWords(page, edition, `edition title, ${size.name}`, true)
    await test.info().attach(`edition page, ${size.name}`, {
      body: await page.screenshot(),
      contentType: 'image/png',
    })
  }
})
