/**
 * LAUNCH MATRIX (@fork) — walk the real wizard UI once per project-type × module combination and
 * assert each combination actually deploys.
 *
 * This is the "does every launch work" gate: every case drives `/launch` through all applicable
 * steps with the injected anvil wallet, clicks Deploy, and asserts the wizard redirects to the new
 * collection page (which only happens once `InstanceCreated` is mined). A revert, a stuck deploy
 * button, or a blocker line fails the case that produced it — so a broken combination names itself.
 *
 * Combination axes (all live on the seeded fork):
 *   - project type: erc404 | erc1155 | erc721
 *   - erc404 liquidity deployer: Uniswap V4 | ZAMM (required slot)
 *   - optional module slots: gating (Merkle) · staking · resolver (router) · overlay · tier
 *   - alignment: community (target) × venue (Aave yield / Uni V4 LP / ZAMM LP)
 *   - erc404 launch preset 0/1/2, free-mint allocation + gating scope
 *   - erc721 auction lines 1..3, erc1155 gating scope 0/1/2
 *
 * Each case needs a UNIQUE collection name — the registry claims names globally and
 * case-insensitively — so names are suffixed with a per-run token.
 */
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createPublicClient, http, type Address } from 'viem'
import { test, expect, connectWallet, ANVIL_RPC } from './fixtures/anvilWallet'
import type { Page } from '@playwright/test'

/** Per-run suffix so re-running against a live fork never collides on a claimed name. */
const RUN = `${Date.now().toString(36)}`

// ── On-chain readback (tiered case only) ────────────────────────────────────────
// Everything else in this spec asserts purely off the UI. The tiered case additionally reads the
// deployed instance's ladder on-chain — a create that "succeeds" with an empty ladder is exactly the
// state the factory guards against, so the UI redirect alone doesn't prove the fix.
const forkChain = {
  id: 1337,
  name: 'anvil-fork',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [ANVIL_RPC] } },
} as const

const deployment = JSON.parse(
  readFileSync(
    fileURLToPath(new URL('../src/config/local-deployment.json', import.meta.url)),
    'utf8',
  ),
) as { contracts: { MasterRegistryV1: Address } }
const MASTER_REGISTRY = deployment.contracts.MasterRegistryV1

const REGISTRY_ABI = [
  {
    type: 'function',
    name: 'resolveName',
    stateMutability: 'view',
    inputs: [{ type: 'string' }],
    outputs: [{ type: 'address' }],
  },
] as const
const INSTANCE_ABI = [
  {
    type: 'function',
    name: 'tierBands',
    stateMutability: 'view',
    inputs: [{ type: 'uint256' }],
    outputs: [
      { name: 'idStart', type: 'uint32' },
      { name: 'idEnd', type: 'uint32' },
      { name: 'weight', type: 'uint32' },
    ],
  },
] as const

const client = createPublicClient({ chain: forkChain, transport: http(ANVIL_RPC) })

type TypeKey = 'erc404' | 'erc1155' | 'erc721'

interface LaunchCase {
  /** Case id — also the collection-name stem (must be [0-9A-Za-z_-]). */
  id: string
  type: TypeKey
  /** Contract-step field values, keyed by visible label. */
  fields?: Record<string, string>
  /** Contract-step <select> values, keyed by visible label → option label substring. */
  selects?: Record<string, string>
  /** Module-step / gating-step / liquidity-step selections, keyed by slot label → option name.
   *  Omit a slot to leave it at its default ("None" for optional slots). */
  modules?: Partial<
    Record<
      | 'Liquidity deployer'
      | 'Gating'
      | 'Staking'
      | 'Metadata resolver'
      | 'Artist overlay'
      | 'Token Tiers',
      string
    >
  >
  /** Tier-ladder rows (weight, count, baseURI) — only when the tier slot is selected. */
  tiers?: { weight: string; count?: string; baseURI?: string }[]
  /** Overlay policy inputs, when the overlay slot is selected. */
  overlay?: { autoLatest?: boolean; payout?: 'Artist' | 'Split' }
  /** Alignment: community card title substring + venue card label. */
  align: { community: string; venue: 'Aave' | 'Uniswap V4' | 'ZAMM' }
}

/** Which step owns a free-mint input depends on the TYPE. ERC-404 carries `freeMint` as a group, and
 *  WizardPage renders that group (allocation + its scope select) on the Gating step. ERC-1155 has no
 *  allocation field at all — its standalone `freeMint.scope` is an ordinary core field and renders on
 *  the Contract step. So only ERC-404's free-mint inputs are deferred past Contract. */
function isGatingField(label: string, type: TypeKey): boolean {
  return type === 'erc404' && /allocation|gating scope/i.test(label)
}

/** ERC-404's resolver/overlay/tier module slots and its "Creator carve — declared max" field are
 *  hidden behind the wizard's Advanced settings switch (only ERC-404 offers one). A case that drives
 *  any of them needs that switch flipped on before Contract-step fields and Modules-step cards even
 *  exist in the DOM. */
function needsAdvanced(c: LaunchCase): boolean {
  if (Object.keys(c.fields ?? {}).some((l) => /creator carve/i.test(l))) return true
  return (['Metadata resolver', 'Artist overlay', 'Token Tiers'] as const).some(
    (k) => c.modules?.[k],
  )
}

/** Fill a labelled text/number input on the current step. */
async function setField(page: Page, label: string, value: string): Promise<void> {
  const input = page.getByLabel(label, { exact: false }).first()
  await input.waitFor({ state: 'visible' })
  await input.fill(value)
}

/** Select a module option by its card name. Every approved module's display name is unique across
 *  the slots rendered on one step (Uniswap V4 Deployer / Merkle Allowlist Gating / ERC404 Staking /
 *  Metadata Resolver / Artist Overlay / Token Tiers), so a page-wide match is unambiguous — and the
 *  slot header ("Liquidity deployer*") is not a reliable scoping anchor. Asserts the card latched. */
async function pickModule(page: Page, slotLabel: string, optionName: string): Promise<void> {
  const card = page.getByRole('button', { name: new RegExp(optionName, 'i') }).first()
  await card.waitFor({ state: 'visible', timeout: 30_000 })
  await card.click()
  await expect(card).toHaveAttribute('aria-pressed', 'true', { timeout: 5_000 })
}

/** The stepper button for a step label — used to jump directly and to read applicability. */
function stepButton(page: Page, label: string) {
  return page.locator('.noesis-stepper button', { hasText: label }).first()
}

async function stepIsApplicable(page: Page, label: string): Promise<boolean> {
  return !(await stepButton(page, label).isDisabled())
}

/** Walk one case end-to-end and return the deployed collection's slug. */
async function launch(page: Page, c: LaunchCase): Promise<string> {
  const name = `${c.id}-${RUN}`

  await page.goto('/launch')
  await connectWallet(page)

  // ── 01 Contract ─────────────────────────────────────────────────────────────
  const typeLabel = { erc404: 'ERC-404', erc1155: 'ERC-1155', erc721: 'ERC-721' }[c.type]
  await page
    .getByRole('button', { name: new RegExp(`^${typeLabel}`) })
    .first()
    .click()
  if (needsAdvanced(c)) await page.getByRole('switch', { name: /Advanced settings/i }).check()
  // `styleUri` and the free-mint group are rendered on later steps (Collection page / Gating), so
  // only the Contract-step slice of `fields` is applied here — the rest are applied on their step.
  for (const [label, value] of Object.entries(c.fields ?? {})) {
    if (isGatingField(label, c.type)) continue
    await setField(page, label, value)
  }
  for (const [label, option] of Object.entries(c.selects ?? {})) {
    if (isGatingField(label, c.type)) continue
    await page.getByLabel(label, { exact: false }).first().selectOption({ label: option })
  }

  // ── 02 Modules (staking + metadata stack) ───────────────────────────────────
  await goToStep(page, 'Modules')
  if (await stepIsApplicable(page, 'Modules')) {
    if (c.modules?.Staking) await pickModule(page, 'Staking', c.modules.Staking)
    if (c.modules?.['Metadata resolver'])
      await pickModule(page, 'Metadata resolver', c.modules['Metadata resolver'])
    if (c.modules?.['Artist overlay']) {
      await pickModule(page, 'Artist overlay', c.modules['Artist overlay'])
      if (c.overlay?.autoLatest) await page.getByLabel(/Auto-apply latest wave/).check()
      if (c.overlay?.payout)
        await page
          .getByLabel(/Default commission payout/)
          .selectOption({ label: new RegExp(c.overlay.payout, 'i').source })
    }
    if (c.modules?.['Token Tiers']) {
      await pickModule(page, 'Token Tiers', c.modules['Token Tiers'])
      const rows = c.tiers ?? []
      for (let i = 0; i < rows.length; i++) {
        await page.getByRole('button', { name: '+ Add Weight' }).click()
        await page.getByRole('button', { name: '+ Add Count' }).click()
        await page.getByRole('button', { name: '+ Add Band URI' }).click()
        await setField(page, `Weight ${i + 1}`, rows[i]!.weight)
        await setField(page, `Count ${i + 1}`, rows[i]!.count ?? '0')
        await setField(page, `Band URI ${i + 1}`, rows[i]!.baseURI ?? '')
      }
    }
  }

  // ── 03 Gating (+ free mint) ─────────────────────────────────────────────────
  await goToStep(page, 'Gating')
  if (await stepIsApplicable(page, 'Gating')) {
    if (c.modules?.Gating) await pickModule(page, 'Gating', c.modules.Gating)
    // The free-mint group lives on this step. Allocation first — the scope select is `visibleWhen`
    // allocation > 0, so setting scope before allocation would target a field that isn't rendered.
    const alloc = Object.entries(c.fields ?? {}).find(([l]) => /allocation/i.test(l))
    if (alloc) await setField(page, alloc[0], alloc[1])
    // ERC-1155's scope select is a plain core field on the Contract step (already applied there); only
    // ERC-404 carries it inside the free-mint group rendered here.
    const scope =
      c.type === 'erc404'
        ? Object.entries(c.selects ?? {}).find(([l]) => /gating scope/i.test(l))
        : undefined
    if (scope)
      await page.getByLabel(scope[0], { exact: false }).first().selectOption({ label: scope[1] })
  }

  // ── 04 Liquidity ────────────────────────────────────────────────────────────
  await goToStep(page, 'Liquidity')
  if (await stepIsApplicable(page, 'Liquidity')) {
    const dep = c.modules?.['Liquidity deployer']
    if (dep) await pickModule(page, 'Liquidity deployer', dep)
  }

  // ── 05 Alignment ────────────────────────────────────────────────────────────
  await goToStep(page, 'Alignment')
  await page
    .getByRole('button', { name: new RegExp(c.align.community, 'i') })
    .first()
    .click()
  // Scoped to the Level-2 vault section, not the whole page: a Level-1 community card's own
  // description can coincidentally contain a venue word (e.g. the Aave-endowment artist targets'
  // copy says "...supplies it to Aave..."), and an unscoped page-wide match picks whichever comes
  // first in DOM — which is that Level-1 card, silently switching the chosen community instead of
  // picking a venue.
  await page
    .locator('[data-testid="alignment-venue-section"]')
    .getByRole('button', { name: new RegExp(c.align.venue, 'i') })
    .first()
    .click()

  // ── 06 Collection page ──────────────────────────────────────────────────────
  await goToStep(page, 'Collection page')
  await page.locator('#cmf-name').fill(name)
  await page.locator('#cmf-description').fill(`launch-matrix ${c.id}`)

  // ── 07 Review & deploy ──────────────────────────────────────────────────────
  await goToStep(page, 'Review')
  const blockers = page.locator('text=Before you can deploy:')
  if (await blockers.isVisible().catch(() => false)) {
    const lines = await page.locator('ul li button span').allInnerTexts()
    throw new Error(`[${c.id}] deploy blocked: ${lines.join(' | ')}`)
  }
  const deploy = page.getByRole('button', { name: /Deploy collection/ })
  await expect(deploy).toBeEnabled({ timeout: 20_000 })
  await deploy.click()

  // ERC-1155 holds the redirect for a post-create "add first edition" step (offered against the
  // instance that was just deployed) — the wizard stays on `/launch` until that step is answered or
  // skipped. Every other type redirects straight through.
  if (c.type === 'erc1155') {
    await page.getByRole('button', { name: 'Skip for now' }).click()
  }

  const slug = name.toLowerCase()
  await expect(page).toHaveURL(new RegExp(`/1337/${slug}$`), { timeout: 90_000 })
  return slug
}

/** Click a stepper entry directly (steps are freely navigable; Continue skips N/A steps). */
async function goToStep(page: Page, label: string): Promise<void> {
  const btn = stepButton(page, label)
  if (await btn.isEnabled()) await btn.click()
}

// ── The matrix ────────────────────────────────────────────────────────────────

/**
 * ERC-404 supply is NOT free of the launch preset: the instance mints `nftCount * unitPerNFT * 1e18`
 * coin units at create, and DN404 reverts `TotalSupplyOverflow()` once that passes `type(uint96).max`
 * (~7.92e28). With the deployed presets (unitPerNFT 1e6 / 1e5 / 1e3) the ceilings are:
 *   NICHE ≈ 79,228 NFTs · STANDARD ≈ 792,281 · HYPE ≈ 79,228,162.
 * Each case below stays inside its preset's ceiling. (See the preset-ceiling tests at the end of the
 * matrix for the over/at-ceiling boundary itself.)
 */
const ERC404_BASE = {
  Symbol: 'LM',
  'NFT supply': '50',
  'Piece art': 'ipfs://lm/',
}

const CASES: LaunchCase[] = [
  // ERC-404 — one case per liquidity venue, bare otherwise.
  {
    id: 'lm404-uni-bare',
    type: 'erc404',
    fields: ERC404_BASE,
    modules: { 'Liquidity deployer': 'Uniswap V4' },
    align: { community: 'MS2|Milady', venue: 'Uniswap V4' },
  },
  {
    id: 'lm404-zamm-bare',
    type: 'erc404',
    fields: ERC404_BASE,
    modules: { 'Liquidity deployer': 'ZAMM' },
    align: { community: 'MS2|Milady', venue: 'ZAMM' },
  },
  // ERC-404 — every slot except tier, on at once (tier needs its own ladder + resolver — see the
  // dedicated tiered case below), free mint on with a narrowed gating scope, HYPE preset, largest supply.
  {
    id: 'lm404-full-stack',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'NFT supply': '1000', 'Free allocation': '10' },
    selects: { 'Launch preset': 'HYPE — 50 ETH target', 'Gating scope': 'Free-mint only' },
    modules: {
      'Liquidity deployer': 'Uniswap V4',
      Gating: 'Merkle',
      Staking: 'Staking',
      'Metadata resolver': 'Metadata Resolver',
      'Artist overlay': 'Artist Overlay',
    },
    overlay: { autoLatest: true, payout: 'Split' },
    align: { community: 'MS2|Milady', venue: 'Uniswap V4' },
  },
  // ERC-404 — overlay as the SINGLE metadata child, no router (the direct-resolver encode path).
  {
    id: 'lm404-overlay-no-router',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'NFT supply': '500' },
    selects: { 'Launch preset': 'STANDARD — 25 ETH target' },
    modules: { 'Liquidity deployer': 'ZAMM', 'Artist overlay': 'Artist Overlay' },
    overlay: { payout: 'Artist' },
    align: { community: 'CULT', venue: 'ZAMM' },
  },
  // ERC-404 — staking + gating, paid-only scope, no metadata stack, on the other target. This is the
  // only case that exercises staking, gating and the paid-only scope together, so it keeps its shape
  // and moves to another venue rather than being dropped with the one it used to name.
  {
    id: 'lm404-stake-gate-zamm',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'Free allocation': '5' },
    selects: { 'Gating scope': 'Paid only' },
    modules: { 'Liquidity deployer': 'ZAMM', Gating: 'Merkle', Staking: 'Staking' },
    align: { community: 'CULT', venue: 'ZAMM' },
  },
  // ERC-404 — carve rights waived forever (declared max 0), the other end of the disclosure range.
  {
    id: 'lm404-carve-waived',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'Creator carve — declared max': '0' },
    modules: { 'Liquidity deployer': 'Uniswap V4' },
    align: { community: 'CULT', venue: 'Uniswap V4' },
  },
  // ERC-1155 — bare, and gated. Yield (Aave) family is selectable for non-ERC404 types.
  {
    id: 'lm1155-bare-aave',
    type: 'erc1155',
    fields: { Symbol: 'LM11' },
    align: { community: 'MS2|Milady', venue: 'Aave' },
  },
  {
    // Empty symbol is accepted end-to-end for ERC1155 — asserted here, not just in unit tests.
    id: 'lm1155-gated-lp',
    type: 'erc1155',
    fields: { Symbol: '' },
    selects: { 'Gating scope': 'Free-mint only' },
    modules: { Gating: 'Merkle' },
    align: { community: 'CULT', venue: 'Uniswap V4' },
  },
  {
    id: 'lm1155-scope-paid',
    type: 'erc1155',
    fields: { Symbol: 'LM11P' },
    selects: { 'Gating scope': 'Paid only' },
    modules: { Gating: 'Merkle' },
    align: { community: 'MS2|Milady', venue: 'ZAMM' },
  },
  // ERC-721 auction — min and max auction lines.
  {
    id: 'lm721-1line',
    type: 'erc721',
    fields: {
      Symbol: 'LM721',
      'Auction lines': '1',
      'Base duration': '86400',
      'Anti-snipe buffer': '300',
      'Min bid increment': '0.001',
    },
    align: { community: 'MS2|Milady', venue: 'Aave' },
  },
  {
    id: 'lm721-3lines',
    type: 'erc721',
    fields: {
      Symbol: 'LM723',
      'Auction lines': '3',
      'Base duration': '3600',
      'Anti-snipe buffer': '60',
      'Min bid increment': '0.01',
    },
    align: { community: 'CULT', venue: 'Uniswap V4' },
  },
]

for (const c of CASES) {
  test(`@fork launch ${c.id}`, async ({ page }) => {
    test.setTimeout(180_000)
    const slug = await launch(page, c)
    // The collection page renders for the freshly deployed instance (not an error/404 shell).
    await expect(page.locator('body')).toContainText(new RegExp(slug, 'i'), { timeout: 30_000 })
  })
}

/**
 * A tiered ERC-404 launches end-to-end: the Modules step offers Token Tiers, a two-rung ladder wired
 * through a resolver deploys, and the instance's `tierBands` is non-empty on chain — proving the
 * create actually wired a ladder rather than an empty one slipping past the factory's guard.
 */
test('@fork launch a tiered ERC-404 deploys with a non-empty on-chain ladder', async ({ page }) => {
  test.setTimeout(180_000)
  const slug = await launch(page, {
    id: 'lm404-tiered',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'NFT supply': '1000' },
    selects: { 'Launch preset': 'HYPE — 50 ETH target' },
    modules: {
      'Liquidity deployer': 'Uniswap V4',
      'Metadata resolver': 'Metadata Resolver',
      'Token Tiers': 'Token Tiers',
    },
    tiers: [
      { weight: '2', count: '10', baseURI: 'lo-' },
      { weight: '10', count: '5', baseURI: 'hi-' },
    ],
    align: { community: 'MS2|Milady', venue: 'Uniswap V4' },
  })
  await expect(page.locator('body')).toContainText(new RegExp(slug, 'i'), { timeout: 30_000 })

  const instance = await client.readContract({
    address: MASTER_REGISTRY,
    abi: REGISTRY_ABI,
    functionName: 'resolveName',
    args: [slug],
  })
  expect(instance, 'registry should resolve the deployed slug to the new instance').not.toBe(
    '0x0000000000000000000000000000000000000000',
  )

  // A ladder-less tier module reverts `InvalidBand` at create, so the instance existing at all
  // already implies a ladder — this reads it back directly rather than inferring it.
  // `tierBands` is a public array of a 3-field struct, so its getter has THREE outputs and viem
  // returns a positional tuple `[idStart, idEnd, weight]` — not an object. Naming the outputs in
  // the ABI above does not change that; `band.weight` reads `undefined` and the assertion passes
  // nothing.
  const band = await client.readContract({
    address: instance,
    abi: INSTANCE_ABI,
    functionName: 'tierBands',
    args: [0n],
  })
  const [idStart, idEnd, weight] = band
  expect(weight, 'first band carries the ladder its creator authored').toBe(2)
  // A sealed band spans a real id range above the ordinary ceiling; a zero-width one is the
  // degenerate state the factory's derivation exists to prevent.
  expect(idEnd).toBeGreaterThanOrEqual(idStart)
})

/**
 * The preset supply ceiling, from both sides.
 *
 * `nftCount * unitPerNFT * 1e18` must stay under `type(uint96).max` or DN404 reverts
 * `TotalSupplyOverflow()` (0xe5cfe957) inside create — NICHE (unitPerNFT 1e6, the presets having
 * since been re-spaced a decade apart, see `lib/wizard/supplyCeiling.ts`) admits at most 79,228 NFTs.
 * The wizard used to accept any supply, price a gas estimate for it, and fail as "transaction failed
 * — try again"; it now reads the ceiling from the selected preset and blocks with a named line.
 *
 * Two assertions, because a bound that only ever refuses is indistinguishable from a broken form:
 * over the ceiling must be REFUSED before any transaction, and exactly AT the ceiling must still
 * launch. The second is what would catch an off-by-one that quietly costs creators a whole NFT.
 */
test('@fork launch preset ceiling refuses an over-ceiling supply before any tx', async ({
  page,
}) => {
  test.setTimeout(180_000)
  const blockers = await launchBlockers(page, {
    id: 'lm404-niche-over-ceiling',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'NFT supply': '79229' },
    modules: { 'Liquidity deployer': 'Uniswap V4' },
    align: { community: 'MS2|Milady', venue: 'Uniswap V4' },
  })
  // Refused FOR THIS REASON — a bare "was blocked" would also pass on an unrelated missing field.
  expect(
    blockers,
    'wizard should refuse an over-ceiling supply instead of reverting on-chain',
  ).not.toBeNull()
  expect(blockers).toMatch(/NICHE/)
  expect(blockers).toMatch(/79,228/)
  expect(blockers).toMatch(/79,229/)
})

test('@fork launch preset ceiling admits a supply exactly AT the ceiling (79,228 @ NICHE)', async ({
  page,
}) => {
  test.setTimeout(180_000)
  const slug = await launch(page, {
    id: 'lm404-niche-at-ceiling',
    type: 'erc404',
    fields: { ...ERC404_BASE, 'NFT supply': '79228' },
    modules: { 'Liquidity deployer': 'Uniswap V4' },
    align: { community: 'MS2|Milady', venue: 'Uniswap V4' },
  })
  await expect(page.locator('body')).toContainText(new RegExp(slug, 'i'), { timeout: 30_000 })
})

/** Walk a case to Review and return the wizard's blocker lines if it REFUSES to deploy, else null.
 *  Never sends a transaction on the refused path. Returning the text (not a boolean) is what lets a
 *  caller assert the refusal names the right reason. */
async function launchBlockers(page: Page, c: LaunchCase): Promise<string | null> {
  try {
    await launch(page, c)
    return null
  } catch (err) {
    // `launch` throws its own "[id] deploy blocked: <lines>" when the wizard surfaced blocker lines.
    const message = String(err)
    return /deploy blocked/.test(message) ? message : null
  }
}
