# noesis's fourth standard: a Tacit-backed privacy edition (design spike)

Goal: `noesis/tacit-privacy-launch-standard`. This is the design spike clause 5 of that goal calls
for — not a production-ready, registry-wired standard. It cannot be: Tacit's ConfidentialPool has no
testnet deployment on any chain (Sourcify, checked 2026-12-05 — full match on chain 1 only), and this
standard "ships no earlier than noesis's own mainnet launch" (clause 5). What follows is grounded in
the real, verified mainnet contract and in a real external reference implementation — not invented —
and says explicitly where a claim is unverifiable before mainnet launch.

## What this is modeled on, and how it was verified (not assumed)

- **Tacit's ConfidentialPool**, live and Etherscan-"Exact Match"-verified at
  `0x000000000Ed1eabD231Be41d93b719056F7febFC` (chain 1 only). Source cross-checked against
  `github.com/z0r0z/tacit` (`contracts/src/ConfidentialPool.sol`, `ReflectionLib.sol`) — the same
  z0r0z who created ZAMM and TAC, noesis's own existing alignment targets (decisions.log,
  2026-12-05). `controller.code.length == 0` reverting `BadCdpController` (ConfidentialPool.sol
  line 1435) is the pool's *only* gate on a CDP-controller address — confirmed by reading the
  deployed, verified source directly, not by trusting Tacit's docs.
- **`ICdpController`** (`onCdpMint`/`onCdpClose`/`onCdpLiquidate`/`onCdpTopup`) and the `CdpLeg`
  struct are vendored verbatim from that source into
  `src/interfaces/privacy/ITacitConfidentialPool.sol`, with the pool's `pools()` getter shape
  (`bool,bytes32,bytes32,uint256,uint256,uint32,uint256`) checked against `ReflectionLib.Pool`'s
  real field order — and, in the fork test, by actually calling the live `pools()` getter on
  mainnet and confirming it decodes cleanly.
- **`ShieldedEdition`/`ArchiveEdition`** (`github.com/mylesdaughtry/archive-contracts`, "Archive: 512
  generative 1-of-1s inside Tacit's private pool. Contracts and audit brief (under audit, not
  deployed)") are the "Archive" clause 1 names. Fetched and read directly: `ShieldedEdition.sol` is
  the CDP-controller mint/redeem hook noesis's new instance is modeled on; `ArchiveEdition.sol` adds
  LP-backed fee-growth tiering (`feeIndex`, `growthBps`, `filesEarned`) and `MIN_HOLD` (a lower bound
  on redeem, separate from `ShieldedEdition`'s own `REDEEM_WINDOW`, an upper bound) — clause 1's
  "configurable hold window" is `MIN_HOLD`, not `REDEEM_WINDOW`.

## Design decisions this spike had to make, and why

**1. Mint locks collateral as a CDP-controller position (clause 1).**
`src/factories/privacy/NoesisPrivacyEditionInstance.sol` implements `ICdpController` directly,
following `ShieldedEdition`: `onCdpMint` accepts a basket of exactly one `CdpLeg` in the configured
`COLLATERAL_ASSET`, worth at least `COLLATERAL_PER_UNIT` per unit; `onCdpClose` returns it in full on
redeem; `onCdpLiquidate` always reverts (the collateral is the holder's own backing, never a loan);
`onCdpTopup` always reverts (fixed at mint). This is unchanged from `ShieldedEdition` because nothing
about noesis's own standard needs it to differ, and departing from a reference this carefully
verified against live bytecode, without a reason, would just be new surface to get wrong.

**2. The 1/19/80 split is taken from the ticket price, not the collateral (clauses 2 and 6).**
Clause 2's "out of the mint-time collateral lock" and clause 6's "ticket price split 80/19/1, backing
collateral untouched and fully redeemable" describe the same mechanism from two angles; clause 6 is
the operative one. `ArchiveSale.sol` establishes the pattern this borrows: ticket ETH is a *separate*
flow from the LP-share collateral a mint locks, and 100% of the collateral is always redeemable (see
`ShieldedEdition`'s own module doc: "a controller asset is not one \[of the withdrawable kind]" and
`ArchiveEdition`'s `MIN_HOLD`-gated-but-otherwise-untouched `onCdpClose`). This standard's `buy()`
takes noesis's own `RevenueSplitLib.split()` (1% protocol / 19% vault / 80% artist, hardcoded, the
exact library and ratio `ERC721AuctionInstance.sol` and every noesis vault already use for mint/sale
settlement) on the ETH ticket payment at `buy()` time. `onCdpMint`/`onCdpClose` never touch the
collateral's amount beyond checking it — so a position's redeemer always gets back exactly what was
locked, consistent with "backing collateral untouched and fully redeemable." There is no setter for
the split anywhere in this contract, per the ruling clause 2 cites.

**3. Pinned IPFS CIDs per fee-growth tier, instead of an on-chain renderer (clause 3).**
`ArchiveEdition` prices its tiers off `feeIndex()` — `sqrt(reserveA·reserveB)/totalShares` of a Tacit
AMM pool backing the piece, rising only with fees/off-ratio donations, flat under price moves. This
standard keeps that exact derivation (`feeIndex`, `growthBps`) but resolves a tier to a `string`
mapping of pinned CIDs (`_tierCID`, one per `BPS_PER_TIER` of growth, capped at the configured tier
count) rather than calling an on-chain SVG renderer. `tokenURI(nullifier)` serves
`ipfs://<tier CID>` directly. This only applies when the edition backs with LP shares of a real Tacit
AMM pool (`BPS_PER_TIER != 0`, `FEE_POOL_ID` set); a flat-collateral edition with no pool to grow
against stays on tier 0 (the seed art) by design, not as an oversight.

**4. Holder-gated art drops are out of scope (clause 4) — no code added for this.**
A shielded position has no `ownerOf`; the pool tells a controller only that a position opened or
closed, never who holds it. noesis's `MetadataOverlayModule` gates on `_onlyHolder`
(`IOverlayInstance.ownerOf`), which has no equivalent here. This standard's `tokenURI` resolves
purely from the position's own public state (tier earned), never from a caller's identity, and this
file does not import or reference `MetadataOverlayModule` at all.

**5. The pre-mainnet proof, and its real limit (clause 5).**
`test/fork/privacy/NoesisPrivacyEditionConfidentialPoolFork.t.sol` is a `MAINNET_RPC_URL`-gated fork
test, pinned block `26_598_000` — chosen by querying the configured RPC directly (not guessed), after
confirming the pool has real code there. It proves, against the real deployed bytecode: the pool has
code; `pools()` decodes cleanly (the real ABI-shape risk); asset registration and pair creation are
genuinely permissionless there; this standard's own instance is immediately a valid controller
address by the pool's only gate (`code.length > 0`); and the controller's own mint/split/hold-
window/redeem accounting holds when called exactly as the real pool's bytecode calls a controller
(`vm.prank(POOL)`, same call shapes as `ConfidentialPool.sol`'s `_applySettle`-adjacent call sites).

It does **not** prove an end-to-end mint through Tacit's real settle path, and no forge test can:
every `onCdpMint`/`onCdpClose`/funded-pool-reserve call from the real pool happens only from inside a
settle carrying a SP1 zero-knowledge proof over the caller's shielded notes, and there is no way to
construct a valid one without Tacit's off-chain proving toolchain. `feeIndex()` against a real,
freshly-created-but-unfunded pair is asserted to revert `PoolNotLive` — the honest real behavior,
since funding one also requires a proof-gated settle. This is the ceiling of what "cannot be
built/tested earlier than a design spike" can mean before mainnet: everything reachable from Solidity
alone is proved against live bytecode; the proof-gated remainder waits for noesis's own launch, same
as clause 5 says.

**6. Security review (clause 6) — the manual half ran against this spike; the gate half runs in CI.**
A manual pass against this spike's own code found and fixed one real gap before it could ship as
anything more than a spike: `buy()` took ETH for units past what `MAX_SUPPLY` could ever mint, with
no refund path — a sold-out (or near-sold-out) edition could keep charging for tickets that would
always fail at mint. Fixed by tracking `totalReserved` (units bought but not yet minted, across every
buyer) and checking `totalMinted + totalReserved + units <= MAX_SUPPLY` in `buy()` itself, mirroring
`ArchiveSale`'s own `SoldOut` check on ticket purchase (`_tickets.length + n > SIZE`). Covered by
`test_buy_pastRemainingSupply_reverts`.

The same pass also caught a second deviation: `buy()` originally credited the vault contribution to
`msg.sender` (the buyer). Every existing noesis standard that calls `receiveContribution`
(`ERC721AuctionInstance.sol`, `ERC1155Instance.sol`, `LiquidityDeployerModule.sol`) credits
`address(this)` instead — the vault's "benefactor" tracks the contributing *instance*, not its
end buyers. Fixed to match; a buyer-credited vault would have scattered shares across one-off
addresses with no claim relationship to this edition instead of consolidating them where the rest
of noesis expects them.

The full clause-6 pass this standard needs before being
*advertised or opened to real mints* (noesis's existing contract gates plus a second manual review)
still belongs later, once the de-curation retry, factory/registry wiring, and multi-unit-pricing edges
below are settled — running it against this spike's code now would mean running it twice.

## Deliberately deferred past this spike (not gaps in the goal, scope for the build-out)

- **Factory/`MasterRegistry` wiring.** This instance takes `masterRegistry` only to check
  `isVaultRegistered` on the one vault it was given (the fallback `ERC721AuctionInstance.sol` uses);
  it does not register itself, support vault migration, or integrate agent delegation / the global
  message registry the way the other three standards' production instances do. Mechanical, and
  templated directly off those three — not where this goal's novelty or risk lives.
- **A real `buy()` eligibility story under gas-sponsored (relayed) settles.** Like `ArchiveSale`, this
  standard's buyer-to-mint binding is a `tx.origin` check, which only holds for a self-relayed settle.
  This is `ShieldedEdition`/`ArchiveSale`'s own documented limit (see `ArchiveSale.sol`'s module doc
  on `tx.origin`/builder influence), carried over rather than re-solved, since re-solving it would be
  new design, not modeling on Archive.
- **Multiple fee-growth-backed series sharing one `BPS_PER_TIER` config across many artists** — this
  spike is one `Config` per deployed instance (one artist, one edition), matching how noesis's other
  three standards' instances are also one-per-deployment.
