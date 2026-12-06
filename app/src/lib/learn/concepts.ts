/**
 * Concept registry (spec-launchpad-docs-and-explainers §2.1). One entry per load-bearing wizard
 * concept, keyed by a stable slug. Content is authored as Markdown strings so it ships bundled,
 * greppable, and reviewable in PRs — no external docs host (ADR-0010: the docs are part of the app
 * read path and must stand alone with the static bundle).
 *
 * The schema carries only a `learnMore` slug; the prose lives here. A unit test walks every schema
 * `learnMore` and asserts it resolves (dead-link guard), so a typo fails CI, not production.
 */
export interface LearnConcept {
  /** Stable; used in `/learn/:slug` URLs and schema `learnMore` refs. */
  slug: string
  title: string
  /** One sentence; the docs-page lede. Inline field `help` stays hand-written (may differ). */
  summary: string
  /** Markdown, rendered read-only by lib/learn/markdown. Never rendered as raw HTML. */
  body: string
  /** Other slugs, for "see also". */
  related?: string[]
}

const RAW: Record<string, Omit<LearnConcept, 'slug'>> = {
  'token-standard': {
    title: 'Choosing a token standard',
    summary:
      'ERC-404, ERC-1155, and ERC-721 are three different shapes of collection — what each is for, and what you give up.',
    body: `
The contract you pick is **fixed on deploy** — it decides how your collection is minted, priced, and traded, and you can't change it later. Three choices:

## ERC-404 — bonding-curve collection
A hybrid token: every piece is both an NFT and a slice of a fungible token. Buyers mint along a **bonding curve** (price rises as supply sells), and at a funding target the collection **graduates** — liquidity is deployed to a DEX and it trades like any token. Best when you want price discovery and a liquid market, not a fixed edition.

## ERC-1155 — edition collection
Classic editions: you define pieces, each with its own supply and price. Buyers mint the edition they want at a set price. Best for straightforward drops where you know the pieces up front.

## ERC-721 — auction collection
One-of-one pieces sold by timed auction. Best for scarce, individually-valued work.

Every standard routes the same **fixed 19%** to an alignment vault, but each takes it at its own moment — a graduating raise, a withdrawal of mint proceeds, a settled auction — and only ERC-404 carries anything at all after the primary sale. None of the three takes a secondary royalty.
`,
    related: ['erc404', 'erc1155', 'erc721', 'alignment-vault', 'bonding-curve-graduation'],
  },
  erc404: {
    title: 'ERC-404 — bonding-curve collection',
    summary:
      'A hybrid NFT/fungible token that mints along a bonding curve and graduates to a live DEX market.',
    body: `
**What it is.** ERC-404 is a hybrid: every piece is at once an NFT and a slice of a fungible token. Buyers mint along a **bonding curve** — the price of the next mint rises as supply sells — and there is no fixed edition price. When the curve reaches its funding target the collection **graduates**: liquidity is deployed to the DEX you chose and the token trades openly. It also supports an optional **free-mint reserve**.

**Who it's for.** Creators who want **price discovery and a liquid market** rather than a fixed-price drop — a launch that funds itself as it fills and then trades like any token.

**What you gain.** A market-driven price, automatic DEX liquidity at graduation, and one token that is both collectible and tradable.

**What you give up.** Predictability. There is no set price per piece, nothing can be minted or claimed until the curve opens, and a curve that never reaches its target never graduates — so it only works with real demand.

**This is fixed on deploy.** The standard is chosen when you create the collection and **cannot be changed later** — you can't convert an ERC-404 into editions or an auction after the fact.
`,
    related: ['token-standard', 'bonding-curve-graduation', 'free-mint-reserve', 'alignment-vault'],
  },
  erc1155: {
    title: 'ERC-1155 — edition collection',
    summary:
      'Classic open editions: you define pieces up front, each with its own supply and fixed price.',
    body: `
**What it is.** ERC-1155 is a straightforward **edition** collection. You define pieces up front, each with its own **supply** (unlimited or a fixed limit) and its own **price** (fixed, or dynamic within rules you set). Buyers mint the edition they want at that price — no curve, no auction. Gating and an optional free mint work the same as the other standards.

**Who it's for.** Creators running a **clear, known drop** — you already know the pieces and what each should cost, and you want buyers to mint them directly.

**What you gain.** Control and simplicity: set prices, per-edition supply caps, and a mint that behaves exactly as configured, with no market mechanics to reason about.

**What you give up.** The market machinery of ERC-404 — there is no bonding-curve price discovery and no automatic graduation to a DEX pool. Price is what you set, not what a curve finds.

**This is fixed on deploy.** The standard is chosen when you create the collection and **cannot be changed later** — editions can't be converted into a bonding curve or an auction afterward.
`,
    related: ['token-standard', 'alignment-vault'],
  },
  erc721: {
    title: 'ERC-721 — auction collection',
    summary:
      'One-of-one pieces sold by timed English auction, with 1–3 parallel lines and an anti-snipe buffer.',
    body: `
**What it is.** ERC-721 here is a **1/1 auction** collection. You queue individual pieces, each with metadata and a starting deposit (its minimum bid), and buyers compete in a **timed English auction** — the high bid wins when the clock runs out. It runs **1–3 parallel auction lines** at once, assigning tokens round-robin, and an **anti-snipe buffer** extends the clock when a late bid lands. The auction parameters are immutable after creation.

**Who it's for.** Creators of **scarce, individually-valued work** — one-of-ones where each piece should find its own price through open bidding rather than a set list price.

**What you gain.** True per-piece price discovery via competitive bidding, and anti-snipe protection so a last-second bid can't steal a lot without giving others a chance to respond.

**What you give up.** Instant, fixed-price buying and fungible liquidity. Buyers must bid and wait for settlement; there is no bonding curve and no shared tradable token.

**This is fixed on deploy.** The standard is chosen when you create the collection and **cannot be changed later** — an auction collection can't become editions or a bonding curve afterward.
`,
    related: ['token-standard', 'alignment-vault'],
  },
  'alignment-vault': {
    title: 'Alignment vaults',
    summary:
      'Every collection pays an established community 19% of what it sells, taken at settlement by the contract that moves the money — the thing that makes it not a grift.',
    body: `
Every launch here is **bound to an alignment vault**, which holds or LPs the target community's token. You pick the community you're aligning to, then one of its vaults. The share is **19%**, and it is taken at **settlement** — inside the contract that is already moving the money, out of the sale itself rather than a fee added on top of it.

This is the core idea of the launchpad: a derivative collection that **materially supports** the community it draws from, instead of extracting from it.

**Where the 19% is taken depends on the standard, and only one standard has an after.**

- **ERC-404** — taken at **graduation**, on the whole raise, before a single wei reaches the pool. Buying along the curve is fee-free. After graduation the token trades in a real pool, and on the **Uniswap V4** venue that pool can carry an **alignment hook** that taxes the ETH side of every swap — buys and sells alike — straight into the vault. ZAMM graduates into an untaxed pool, where the graduation 19% is the whole of it. The hook is a protocol-level switch, not a creator setting.
- **ERC-1155 editions** — taken on **every withdrawal of mint proceeds**. Nothing is taken after that: an edition pays on the way out of the primary sale and never again.
- **ERC-721 auctions** — taken at **settlement of each auction**, on the winning bid, after your reserve is refunded to you. Nothing is taken after that either.

**There is no secondary royalty here, on any standard, and that is a position rather than a gap.** A royalty written into NFT metadata is a request a marketplace is free to decline, and most now do; it moves no money on its own. So this protocol does not ask. It takes its share where it cannot be declined — at settlement — and the perpetual earn, where a collection has one, is a **pool charging its own traders**, not a marketplace being asked nicely.

- The **share is a contract constant** — \`RevenueSplitLib.split\` hardcodes 1/19/80 with no setter, and the vaults' own \`TARGET_CUT_BPS\` is \`constant\` too, so no creator, deployer, or protocol owner can call anything to move what a settlement pays out. Changing the ratio itself would take a new contract version.
- The **destination is curation, not code** — the protocol owner can repoint a target's payout address or retire the target. The ratio is the promise; the payee is a listing decision you can watch and leave over. If a target is retired after you bind, the share taken at **settlement** is **returned to you**, never to the protocol. The ERC-404 pool's swap charge is the one exception, and it goes the other way: retiring the target lets anyone switch that charge off, and the ETH then stays with the trader rather than coming to you.
- The capital is **not custodial to us** — it lives in the vault contract.
- Ongoing LP yield is split by the same **1% protocol · 19% aligned community · 80% benefactors** law as the graduation carve: the 19% flows to that target's own alignment sink, and benefactor collections earn a proportional share of the remaining 80% — so what your collection tithed keeps working, and most of what it earns comes back to you.

If the community you want isn't listed, you can request a new alignment target.
`,
    related: ['bonding-curve-graduation', 'token-standard'],
  },
  'bonding-curve-graduation': {
    title: 'Bonding curves & graduation',
    summary:
      'ERC-404 only: how the curve prices mints, and what "graduation" deploys when the funding target is hit.',
    body: `
An ERC-404 collection sells along a **bonding curve**: the price of the next mint rises as supply is bought. There's no fixed edition price — early buyers pay less, and the curve funds the collection as it fills.

When the curve reaches its **funding target**, the collection **graduates**:

- Liquidity is deployed into the DEX you chose, so the token trades openly.
- The revenue split settles: **1% protocol · 19% alignment vault · 80% liquidity/creator** — on the whole raise, before the pool is funded.
- A creator carve-out is tithed at graduation, within the allowance you declared at create.

**The venue decides whether the community keeps earning.** Only a **Uniswap V4** pool can carry an alignment hook, which taxes the ETH side of every swap — buys and sells alike — into the vault for as long as that vault stays curated. If the protocol retires the vault, anyone can halt the charge and swaps stop paying it; anyone can start it back up if the vault is curated again. ZAMM graduates into an untaxed pool: there the graduation 19% is the whole of the community's take, and seeding depth on a venue the community does not already depend on is the service instead. The hook is a protocol-level switch rather than a creator setting.

Before the curve opens, nothing can be minted or claimed — including free mints. After graduation, the bonding phase is over and the token trades on its pool.
`,
    related: ['alignment-vault', 'free-mint-reserve'],
  },
  'free-mint-reserve': {
    title: 'Free-mint allocation',
    summary:
      'Hand out a slice of supply at zero cost — claimable once the mint opens, never before. What it costs you, and how it interacts with paid supply, differs by token type.',
    body: `
A free-mint allocation sets aside part of your supply to be claimed at **zero ETH cost**. Set the allocation to **0 to disable** it.

- Free mints are part of the launch, not a pre-sale: they are **claimable only once the mint opens**, never before.
- Each wallet may claim once per edition/collection.
- The gating **scope** decides whether your allowlist applies to free claims, paid buys, or both.

**How the allocation is protected differs by token type:**

- **ERC-404** — the allocation is genuinely **held back**. The buyable ceiling on the curve is \`max supply − liquidity reserve − free-mint allocation\`, so paid buyers cannot eat into the free allocation.
- **ERC-1155 (per edition)** — the allocation is a **cap, not a hold-back**. Free claims and paid mints draw from the **same shared supply**, first-come: if paid buyers take an edition to its supply limit first, remaining free claims will revert as sold out.
- **ERC-1155 Limited dynamic pricing** — each free claim advances the price curve exactly like a paid mint. Free claims **raise the price** later paid buyers pay.

**On ERC-404, holding the supply back is not the same as holding the ETH back.** A claimed free mint is an ordinary position: the holder can sell it straight back down the curve. Claiming pays nothing in and does not advance the curve, but selling refunds at the curve's live price — so a claimant exits against ETH that paid buyers put in.

That costs far more than the headline percentage, because the curve is steep on purpose: late buyers pay much more than early ones, so the top of the curve holds most of the money. On the current presets, if every claimant sells near the top:

- Allocate **5%** of supply — free claims can take **~27% of the raise**.
- Allocate **10%** of supply — free claims can take **~43% of the raise**.
- Allocate **25%** of supply — free claims can take **~72% of the raise**.

**And the curve cannot buy back more than it sold.** A free claim adds coin without advancing the curve's supply counter, so from the moment it is claimed there is more coin in circulation than the curve can redeem — by exactly the amount claimed. The curve refuses those sells rather than paying out ETH it does not have, which is what keeps it solvent, but it means the last holders in the queue **cannot sell at any price**, and those can be paid buyers. Exit is first-come: whoever sells earliest gets the curve's price, and the shortfall lands on whoever is still holding when the counter runs out.

Use it for a community round, contributors, or a giveaway — sized against that cost, not against the percentage. What you give away in ETH is several times what you give away in supply, it comes out of the raise your collection graduates with, and it can leave paid buyers unable to exit. **Set the allocation to 0 unless you specifically want that trade.** On ERC-1155 editions the shared-supply and price-curve effects above apply instead.
`,
    related: ['gating-overview', 'bonding-curve-graduation'],
  },
  'mint-fee-and-supply': {
    title: 'Supply & presets',
    summary: 'How supply and the funding target are sized, and who each preset suits.',
    body: `
Your **supply** is the number of pieces the collection can ever mint. For ERC-404 the **preset** sets the curve's funding target:

- **NICHE — 5 ETH target** — the smallest target, with high supply per NFT (low volume). Good for a first drop or a tight community.
- **STANDARD — 25 ETH target** — a balanced, mid-sized target for a typical public launch.
- **HYPE — 50 ETH target** — the largest target, with low supply per NFT (high volume). For an established audience expecting real depth.

Bigger targets need more demand to graduate. Size to the audience you actually have, not the one you hope for — a curve that never fills never graduates.
`,
    related: ['bonding-curve-graduation'],
  },
  'gating-overview': {
    title: 'Gating the mint',
    summary: 'What gating does, and how a wrong choice can brick minting — so choose deliberately.',
    body: `
Gating restricts **who** can mint. You can leave the mint **open**, or gate it behind:

- **A merkle allowlist** — only wallets on a list you publish can mint.

Gating is applied at create and stored on the collection. Choose deliberately: a gate that no one can satisfy means **no one can mint**, including you. If you just want an open launch, leave gating off.
`,
    related: ['merkle-allowlist', 'free-mint-reserve'],
  },
  'merkle-allowlist': {
    title: 'Allowlist minting',
    summary:
      'Host your address list and give us the link — we store only its fingerprint on-chain.',
    body: `
An allowlist restricts minting to a set of wallets you choose. Because the list can be huge, you don't type it in — you **host it** (IPFS, Arweave, or any URL you control) and give us the **link**. We read the list, compute its cryptographic fingerprint (the *merkle root*), and store only that root on-chain — tiny and tamper-proof.

**Keep the file hosted.** When someone on your list mints, their browser fetches the list, finds their entry, and builds a short proof of membership that's checked against the on-chain root. If the file disappears, allowlisted buyers can't prove membership — so host it somewhere **permanent**.

The list is a simple JSON array of \`{ address, maxQuantity }\`. Re-host an updated file and point a new tier at it to change the allowlist.
`,
    related: ['gating-overview'],
  },
  'tier-upgrade': {
    title: 'Tier upgrades',
    summary:
      'Reach a higher tier two ways: mint into it directly, or trade up by burning several lower-tier pieces.',
    body: `
Your collection can define tiers, and there are **two ways to hold a higher-tier piece**:

- **Mint it directly.** You can mint straight into a higher tier — burning lower pieces is not required.
- **Trade up.** A holder can exchange several ordinary pieces for one higher-tier piece — say, **10** tier-0 for **1** tier-1. This is a convenience path for someone who already holds the lower pieces, not the only way in.

When pieces are burned to trade up, they are **not destroyed**. This is an ERC-404 collection: the burned pieces return to the collection's **mintable pool** and can be minted again. Total supply is conserved — the mechanic is **not deflationary**; it moves pieces between tiers and back into circulation, rather than shrinking the supply.

A tier-1 can itself be a stepping stone to tier-2 under the same rule.
`,
    related: ['token-standard', 'id-persistence'],
  },
  'id-persistence': {
    title: 'Which ids you hold',
    summary:
      'On a tiered ERC-404 collection your coin is yours, but the specific piece ids are not pinned — any coin-path move can change them.',
    body: `
An ERC-404 collection is coin and art in one balance. **The coin is what you own**; the specific piece ids you are holding are the collection's current way of representing that balance. On a **tiered** collection those ids can change under you.

## Any coin-path move can take ids off the end of your holdings
Sending coin, selling into the curve, or staking is a **debit of your balance**, and a debit removes whole pieces from the **tail** of your holdings to match. Which ids leave is decided by that ordering, not by which ones you like — so a piece you meant to keep can go out with a coin transfer you thought was unrelated.

**This is true of ordinary pieces too, not only tier NFTs.** If a particular id matters to you, it is not protected simply because your collection has tiers.

## What is guaranteed
- **Your coin is conserved.** A move debits exactly what you moved; nothing is lost in the id reshuffle.
- **A burned tier NFT returns its escrow.** If a coin-path debit consumes a tier NFT, its denomination comes back to you as a **claim** you can collect. The tier itself is **re-attainable** — you claim, then mint back up — rather than carried through the move.
- **A reroll never touches a tier NFT.** Reroll exempts every tier NFT you hold automatically. That protection is in the contract, not a promise this interface makes. Deliberately converting one back to ordinary pieces is what **mintDown** is for.

## How to protect an id you care about
Move it **deliberately** as a piece — an ERC-721 transfer of that id — rather than assuming it survives a coin transfer. Holding it in a wallet you are **not spending coin from** has the same effect: no debit, no tail to take from.
`,
    related: ['tier-upgrade', 'token-tiers', 'token-standard'],
  },
  'metadata-overlay': {
    title: 'Artist overlay',
    summary:
      'An augmentation layer added after launch: cohort event waves and paid per-piece commissions, layered over the base art.',
    body: `
The artist overlay is a metadata module you **wire in at create** and then author over the life of the collection. The wiring is frozen at deploy; the *content* — event waves and commissions — is added later from the creator-admin panel, never in the create transaction. Only **two policy flags** are set at create:

- **Auto-apply latest wave** — when on, the newest eligible event wave shows automatically until a holder pins a specific version. When off, holders opt in.
- **Default commission payout** — where a paid commission's revenue goes by default: entirely to the **artist**, or **split** across protocol, alignment vault, and artist.

Two kinds of overlay content:

- **Event waves** — cohort-wide art drops. Waves are **append-only**: once published, a wave's terms are immutable, and a piece's event art is that wave's art for its id. You add waves over time; you don't edit or delete them.
- **Per-piece commissions** — bespoke art for a single token id. A commission can be free or paid; once a buyer **pays**, that commission **locks** (buyer protection — it can't be changed out from under them).

The collection's **base art is never overwritten** — the overlay augments it, and a holder can always fall back to the base.
`,
    related: ['token-tiers', 'token-standard'],
  },
  'token-tiers': {
    title: 'Token Tiers',
    summary:
      'A tier NFT is a coin denomination, not a rank — convert coin into a band and back, reversibly, with per-id art.',
    body: `
Token Tiers turns pieces of your collection into **coin denominations**. A tier of weight \`w\` is one NFT worth \`w\` coin units — the same coin your collection already trades, just held as a single larger piece instead of \`w\` ordinary ones.

Tiers are **not price levels**. The bonding curve prices every token, tiered or not; a tier only decides how many tokens one piece bundles. With a weight of 10, a holder of 10 base pieces' worth of coin can hold them as one tier piece instead — same coin, same price, one bigger piece.

## Converting up and down
- **Mint up** converts coin into a tier NFT: it escrows \`(weight − 1) × unitSize\` and hands you the band piece.
- **Mint down** reverses it: the band piece is returned and the escrow releases back to coin.

Nothing is created or destroyed by moving between them — it's the same coin, repackaged. A holder can go up when it suits them and back down later.

## Why band ids sit above the ceiling
Every instance has an ordinary id ceiling (the ids the auto-mint can ever emit). Tier bands are id ranges placed **above** that ceiling, so they are never reachable by ordinary minting — the only way to hold one is to convert up. The creator supplies a **ladder** — for each tier, a denomination (weight), how many (count, optional), and an art prefix (base URI) — and the factory derives every band's id range from it; you never type an id yourself.

## Scarcity is optional, and reversible
A band's count can be capped below what the supply could fill, making it **deliberately scarce** — reachable only by early converters. A capped band that fills reverts \`BandExhausted\`, but it isn't final: minting a piece back down out of that band reopens a slot for the next converter.

## Art is per-id
Each id in a band resolves its own metadata via its band's base URI plus the id — a tier is a set of uniques, not one shared image.

## Metadata must state the denomination
A tier NFT looks like an ordinary ERC-721 to anything that doesn't know the ladder — the contract has no way to mark a band piece as worth more, and \`holder\` plays no part in how its art resolves. That means the JSON you publish at each id is the only place a viewer can learn what a piece is worth: state the denomination in the metadata (a trait is enough) for every id in every band. Nothing on-chain checks this — it's on you to keep it visible, or a band piece can trade at an ordinary piece's price.
`,
    related: ['tier-upgrade', 'id-persistence', 'token-standard'],
  },
  'agent-delegation': {
    title: 'Agent delegation',
    summary:
      'An authorized agent can create AND configure a collection on your behalf, but can never move your money — value-extraction stays owner-only.',
    body: `
An **agent** is a wallet the protocol has registered as authorized to act for creators. An agent can deploy a collection **on your behalf**: the **creator is set to you**, not the agent, regardless of who sent the transaction — so you are the owner from the start.

While **delegation is enabled** (it starts on for an agent-created collection, and you can toggle it **off at any time**), the boundary is the same across every standard — **config, not custody**:

- **The agent can create and configure.** Non-custodial config and lifecycle actions are delegated: for **ERC-404**, opening the curve, setting the bonding open/maturity times, activating/pausing bonding, setting style and metadata, activating staking, and triggering graduation (**deployLiquidity** moves the raise into the pool at the fixed split — the agent chooses **when** to graduate, never how much or to whom: an agent's graduation always takes the full carve you declared at create, and the carve is only ever paid to you). For **ERC-1155**, adding editions, updating edition metadata, and setting style. For **ERC-721**, queuing auction pieces.
- **The agent can never move your money.** Withdrawing funds or dust, claiming fees, migrating the alignment vault, and reclaiming unsold pieces are **owner-only on every standard** — an agent is blocked even with delegation on. It can run the collection end-to-end but never touch the creator's money or re-point where alignment funds go.

Authority is checked **live**: if the protocol revokes an agent, it is blocked immediately, even before you toggle delegation off. In every case the **owner keeps ultimate control** — an agent never becomes the owner, and its authority is a delegation you can withdraw at any time.
`,
    related: ['token-standard'],
  },
  'onchain-image-cost': {
    title: 'Hosting your art',
    summary: 'Where to put your cover and banner art, and how to get a link the wizard can use.',
    body: `
The wizard's image fields take a **link**, not a file — host the art somewhere permanent, then paste the URL:

- **IPFS** — pin the file with a pinning service (e.g. Pinata, nft.storage, web3.storage) and copy the \`ipfs://CID\` it gives you. Content-addressed, so the link never breaks as long as it stays pinned.
- **Arweave** — upload once and pay for permanent storage; copy the \`ar://\` link.
- **Any HTTPS link you control** — a link to a file you host yourself works too, as long as it stays up.

Paste whichever link you end up with into the field — the wizard shows a live preview so you can confirm it resolves before you deploy.

For an ERC-404 collection's piece art you can also upload the files instead — see "Preparing your files".
`,
    related: ['preparing-your-files', 'cover-vs-banner', 'withholding-art'],
  },
  'preparing-your-files': {
    title: 'Preparing your files',
    summary:
      'How to lay out a collection for upload: images with your own metadata as JSON or a spreadsheet, or images alone.',
    body: `
Drop a **zip**, a **folder**, or the **files themselves** on the upload panel. Nothing is sent until you have reviewed every piece, its traits, and anything that needs fixing.

## What it accepts

- **Images and one JSON per piece** — \`1.png\` beside \`1.json\`, or an \`images/\` folder beside a \`json/\` or \`metadata/\` folder. This is what HashLips and most generators produce.
- **Images and one metadata list** — a \`_metadata.json\` (or \`metadata.json\`) holding every piece's JSON in a list.
- **Images and a spreadsheet** — a CSV with a \`file\` column naming each image, then \`name\`, \`description\`, and one column per trait. An \`id\` column numbers the pieces; without one they follow the row order.
- **Images alone** — type a name pattern such as \`Sprite #{n}\` and, if you like, a description, and the metadata is written for you.

Images are PNG, JPEG, WebP or GIF. Each piece's metadata is matched to its image by the file name its \`image\` field ends in, then by its number, then by its base name (\`dragon.json\` with \`dragon.png\`). Placeholder links like \`ipfs://NewUriToReplace/1.png\` are expected: the link is replaced with the hosted copy.

**Your metadata is kept exactly as you wrote it** — every field, in your order. Only \`image\` changes. A piece whose image has no metadata gets it from the name pattern, and the review says which.

## Downloads

- [Example collection (zip)](asset:art-examples/example-collection.zip) — four tiny images with one JSON each.
- [CSV template](asset:art-examples/metadata-template.csv) — the spreadsheet layout, ready to fill in.

## Numbering

The first NFT is **token #1**, and piece N is the art for token N. Files numbered from 0 are moved up by one for you, with a notice; names inside your metadata (such as \`#0\`) are kept as you wrote them. The number of pieces must match the NFT supply — the review names any token that would have no art.

## What marketplaces show

- \`name\` — the piece's title.
- \`description\` — the text under it.
- \`attributes\` — the traits, as a list of \`{"trait_type": "Eyes", "value": "Laser"}\`; marketplaces use them for filters and rarity.
- \`external_url\` — a "website" link on the piece.
- \`animation_url\` — video or interactive art. It is **not** hosted here and is kept pointing wherever you put it.

## Limits

- 10 MiB per image, up to 10,000 pieces, and 2 GiB in all.
- 512 KiB of metadata per piece.
- The upload goes up in parts and resumes after a dropped connection or a reload: choose the same files again and it carries on.
- An upload no launched collection uses is deleted after 7 days.

## Already on IPFS?

If every piece's \`image\` already links your art on IPFS, nothing needs hosting. The panel packs your metadata into one folder named by token id, gives you its CAR to pin, and fills the piece-art link with its \`ipfs://\` address.
`,
    related: ['onchain-image-cost', 'withholding-art'],
  },
  'keeping-a-collection-alive': {
    title: 'Keeping a collection alive',
    summary:
      'How any holder can keep a copy of a collection on IPFS, so its art outlives any one website.',
    body: `
A collection's art is named on chain by its **content address** — a CID, worked out from the bytes themselves. Anyone who has the bytes can serve them under that address, and anyone who asks for the address can check they got the right bytes. So the art lasts as long as somebody keeps a copy on IPFS, whoever that is.

The panel at the foot of an ERC-404 collection's page, **Keep this collection alive**, makes keeping a copy one click for anyone who wants the collection to outlive any one website.

## Three ways to keep a copy

- **Pin to my IPFS node.** For [IPFS Desktop](https://docs.ipfs.tech/install/ipfs-desktop/) or a kubo node on your computer. The page fetches the collection, checks every block against its CID in your browser, sends it to your node, and asks the node to confirm the pins. Your node serves it to the network while it is running.
- **Pin with my pinning service.** For an account you already have with a service that speaks the IPFS Pinning Service API — Pinata and Filebase are filled in for you. The service fetches the collection from IPFS by CID, so this opens up once the collection is on public IPFS. Your token goes from your browser straight to your service and is forgotten when you close the tab.
- **Download the CAR, or copy the CIDs.** A CAR file holds the whole collection in one file, under the same CIDs. Keep it on a disk, run \`ipfs dag import\` on it, or upload it to a service that imports CAR files.

## The one-time node setup

A node does not answer web pages until you allow them. If the panel cannot reach yours, it shows two \`ipfs config\` commands for this site; run them once, restart IPFS, and press the button again. If your browser asks whether the site may reach devices on your local network, that is the request to your own node.

## What the status line means

For the images and the metadata, the panel asks public IPFS gateways — never this site's own host — for a small sample. A ✓ means somebody else is serving it right now. A ✗ on a collection whose art was uploaded here is expected until a copy is pinned somewhere online.

## What this site does and does not do

Art uploaded here is hosted as a convenience for launching, and it belongs on IPFS; its creator can move it there from the collection page. This site does not pin collections into an account of its own, and nothing here promises how long anything will be hosted. A copy you keep is yours.
`,
    related: ['preparing-your-files'],
  },
  'cover-vs-banner': {
    title: 'Cover vs banner',
    summary: 'The cover is your collection image; the banner is the wide image DEX charts read.',
    body: `
Two images, two jobs:

- **Cover** — the square-ish image shown on cards and the collection header. This is your collection's face.
- **Banner** — a wide image whose main purpose is to populate the on-chain metadata that **DEX charts** (DEXScreener, DEXtools) read. A banner there means your chart shows artwork without paying for a listing upgrade.

Both are optional, and both are hosted links you paste in — see "Hosting your art" for how to get one.
`,
    related: ['onchain-image-cost', 'withholding-art'],
  },
  'withholding-art': {
    title: 'Launching without art',
    summary:
      'You can launch with no art and add or reveal it anytime — art is never required to deploy.',
    body: `
Art is **not required** to launch. You can deploy a collection with no cover image and **add or reveal it anytime after**.

A collection with art ready tends to do better — but that's your call as the creator, not a gate we impose. Some launches deliberately withhold art and reveal later as part of the drop.

Nothing about deploying without art is second-class: the contract, the alignment, and the mint all work identically. Add the art when you're ready.
`,
    related: ['onchain-image-cost'],
  },
  support: {
    title: 'Reporting a problem',
    summary: 'Where to report a defect in the launchpad, or ask about something that looks wrong.',
    body: `
Found a bug, or something in the app that doesn't match what the contracts do? **DM [@miladystation](https://x.com/miladystation) on x.com.**
`,
  },
}

export const CONCEPTS: Record<string, LearnConcept> = Object.fromEntries(
  Object.entries(RAW).map(([slug, c]) => [slug, { slug, ...c }]),
)

export function getConcept(slug: string): LearnConcept | undefined {
  return CONCEPTS[slug]
}

/** Grouped for the /learn index. Order is authored, not alphabetical. */
export const CONCEPT_GROUPS: { title: string; slugs: string[] }[] = [
  {
    title: 'Getting started',
    slugs: ['token-standard', 'erc404', 'erc1155', 'erc721', 'alignment-vault'],
  },
  {
    title: 'ERC-404 mechanics',
    slugs: ['bonding-curve-graduation', 'mint-fee-and-supply', 'free-mint-reserve'],
  },
  { title: 'Gating', slugs: ['gating-overview', 'merkle-allowlist'] },
  {
    title: 'Modules',
    slugs: [
      'tier-upgrade',
      'token-tiers',
      'id-persistence',
      'metadata-overlay',
      'agent-delegation',
    ],
  },
  {
    title: 'Collection page',
    slugs: [
      'onchain-image-cost',
      'preparing-your-files',
      'cover-vs-banner',
      'withholding-art',
      'keeping-a-collection-alive',
    ],
  },
  { title: 'Support', slugs: ['support'] },
]
