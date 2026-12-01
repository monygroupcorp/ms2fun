/**
 * The shortest real launch: an ERC-1155 collection through the stepped wizard, for specs whose
 * subject is what happens to a collection after it exists. Every write still goes through the page.
 *
 * ERC-1155 is the wizard's default type and its Contract step carries only optional fields (Creator
 * defaults to the connected wallet), so the walk is: Contract → Gating (left open) → Alignment
 * (community, then venue) → Collection page (name) → Review → Deploy. After create the wizard offers
 * an "add first edition" step against the new instance; `firstEdition` drives it, otherwise it is
 * skipped and the wizard redirects to the collection.
 */
import type { Page } from '@playwright/test'
import { expect } from './anvilWallet'

export type QuickLaunch = {
  name: string
  /** Community card, matched on its leading title. */
  community?: RegExp
  /** Venue button, matched on its leading venue name ("Aave ", "Uniswap V4 ", "ZAMM "). */
  venue?: RegExp
  /** Collection-page Style URI. */
  styleUri?: string
  /** Drive the post-create "add first edition" step instead of skipping it. */
  firstEdition?: (page: Page) => Promise<void>
}

/** Launch, land on the collection page, and return its slug. Assumes a connected wallet on /launch. */
export async function launchErc1155(page: Page, opts: QuickLaunch): Promise<string> {
  await page.getByRole('button', { name: /Continue/ }).click() // → Gating
  await page.getByRole('button', { name: /Continue/ }).click() // → Alignment

  // Venue buttons open with the venue's name and community cards with the community's, so anchored
  // matches cannot pick a card whose description happens to mention a venue.
  await page.getByRole('button', { name: opts.community ?? /^Milady-Station-2/ }).click()
  await page.getByRole('button', { name: opts.venue ?? /^Aave / }).click()
  await page.getByRole('button', { name: /Continue/ }).click() // → Collection page

  await page.locator('#cmf-name').fill(opts.name)
  if (opts.styleUri) await page.getByLabel(/^Style URI/).fill(opts.styleUri)
  await page.getByRole('button', { name: /Continue/ }).click() // → Review & deploy

  await page.getByRole('button', { name: 'Deploy collection' }).click()
  if (opts.firstEdition) await opts.firstEdition(page)
  else await page.getByRole('button', { name: 'Skip for now' }).click({ timeout: 30_000 })

  const slug = opts.name.toLowerCase()
  await expect(page).toHaveURL(new RegExp(`/1337/${slug}$`), { timeout: 30_000 })
  return slug
}
