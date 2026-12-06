/**
 * The shortest real launch through the stepped wizard, for specs whose subject is what happens to a
 * collection after it exists. Every write still goes through the page.
 *
 * The walk is: Contract (type, plus whatever `contract` fills) → Alignment (community, then venue)
 * → Collection page (name) → Review → Deploy, moving by the stepper, which lets any step be opened
 * directly. Steps a case does not touch keep their defaults. After create an ERC-1155 offers an "add
 * first edition" step against the new instance; `firstEdition` drives it, otherwise it is skipped.
 * Every type then redirects to the collection's page.
 */
import type { Page } from '@playwright/test'
import { expect } from './anvilWallet'

export type QuickLaunch = {
  name: string
  type?: 'ERC-404' | 'ERC-1155' | 'ERC-721'
  /** Fill the Contract step after the type is picked. */
  contract?: (page: Page) => Promise<void>
  /** Community card, matched on its leading title. */
  community?: RegExp
  /** Venue button, matched on its leading venue name ("Aave ", "Uniswap V4 ", "ZAMM "). */
  venue?: RegExp
  /** Steps between Contract and Alignment (Modules, Gating, Liquidity), opened in that order. */
  between?: (page: Page) => Promise<void>
  /** Collection-page Style URI. */
  styleUri?: string
  /** ERC-1155 only: drive the post-create "add first edition" step instead of skipping it. */
  firstEdition?: (page: Page) => Promise<void>
}

/** Open a step from the stepper by its label ("Alignment", "Collection page" …). */
export async function goToStep(page: Page, label: string): Promise<void> {
  await page.getByRole('button', { name: new RegExp(`^0\\d ${label}`) }).click()
}

/** Launch, land on the collection page, and return its slug. Assumes a connected wallet on /launch. */
export async function launchCollection(page: Page, opts: QuickLaunch): Promise<string> {
  const type = opts.type ?? 'ERC-1155'
  await page
    .getByRole('button', { name: new RegExp(`^${type}`) })
    .first()
    .click()
  if (opts.contract) await opts.contract(page)
  if (opts.between) await opts.between(page)

  // Venue buttons open with the venue's name and community cards with the community's, so anchored
  // matches cannot pick a card whose description happens to mention a venue.
  await goToStep(page, 'Alignment')
  await page.getByRole('button', { name: opts.community ?? /^Milady-Station-2/ }).click()
  await page.getByRole('button', { name: opts.venue ?? /^Aave / }).click()

  await goToStep(page, 'Collection page')
  await page.locator('#cmf-name').fill(opts.name)
  if (opts.styleUri) await page.getByLabel(/^Style URI/).fill(opts.styleUri)

  await goToStep(page, 'Review')
  const blockers = page.getByText('Before you can deploy:')
  if (await blockers.isVisible().catch(() => false)) {
    throw new Error(`deploy blocked: ${await blockers.locator('..').innerText()}`)
  }
  await page.getByRole('button', { name: 'Deploy collection' }).click()
  if (type === 'ERC-1155') {
    if (opts.firstEdition) await opts.firstEdition(page)
    else await page.getByRole('button', { name: 'Skip for now' }).click({ timeout: 30_000 })
  }

  const slug = opts.name.toLowerCase()
  await expect(page).toHaveURL(new RegExp(`/1337/${slug}$`), { timeout: 30_000 })
  return slug
}

/** An ERC-1155 launch — the wizard's default type, whose Contract step is all optional. */
export async function launchErc1155(
  page: Page,
  opts: Omit<QuickLaunch, 'type' | 'contract'>,
): Promise<string> {
  return launchCollection(page, { ...opts, type: 'ERC-1155' })
}
