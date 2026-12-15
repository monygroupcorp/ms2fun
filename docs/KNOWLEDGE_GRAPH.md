# Knowledge graph — the component graph, and the hand-sync risk it carries

Read this beside `ARCHITECTURE.md` (the frontend's rules), `RISK_REGISTER.md` (accepted risks and
their mitigations), `contract-facts.md` (the ABI crib sheet) and `decisions/` (the ADRs). Each of
those documents one surface. This one is the graph across surfaces: what calls what, which pieces
are independent implementations of the same idea that have to be changed together, and which
invariants are enforced by something other than the compiler.

For the contracts tree specifically, one level deeper than §1-§2 below: every file in
`contracts/src/`, what it inherits/implements, and the real call edges between them, verified
against the source rather than summarized from memory — see
[`contracts/docs/spec/CONTRACT_GRAPH.md`](../contracts/docs/spec/CONTRACT_GRAPH.md).

**Why this exists.** More than once, a correction has landed in one family and not its siblings
until a separate, later walk found the gap — the LP vaults' fee split lagged the Aave endowment's
until `spec-lp-vault-fee-split-conform` closed it; the ZAMM acquisition hint was wrong twice before
the venue was matched against live on-chain event data (`rotatable-acquisition`, 2026-12-05). Each
time, the tree compiled and every gate stayed green through the gap — nothing here failed loudly on
its own. This document exists to turn "remember to check the siblings" into something that survives
the person who noticed leaving the room: a named list of what has to move together, read before
touching any one of them.

**Keep this current.** Append a dated note to correct an entry; don't silently rewrite one, the same
rule `decisions/0008-two-vault-families.md`'s own log follows. A family added or removed changes §2's
table in the same change that adds or removes it.

---

## 1. The component graph

```
app/            React + Vite frontend. routes -> components -> lib -> generated (one-way; G6 lint).
  generated/contracts.ts   wagmi-cli output from contracts/ ABIs. Leaf; never hand-edited (G7).
contracts/src/
  master/       MasterRegistryV1 (factory/instance/vault registry) + AlignmentRegistryV1
                (alignment-target curation) — every factory and vault registers here.
  vaults/{aave,uni,zamm}/   three IAlignmentVault implementations (see §2).
  factories/erc404/         ERC404 bonding-curve instances + LiquidityDeployerModule (Uni V4) +
                             UniAlignmentV4Hook (swap-tax routing into the vault).
  factories/erc404zamm/     ZAMMLiquidityDeployerModule — the ZAMM counterpart deployer.
  factories/erc1155/        ERC1155 edition instances.
  factories/erc721/         ERC721 auction instances.
  peripherals/zRouter.sol   shared permissionless swap router; both vault families sell fee tokens
                             through it (§3, INV-1).
  query/QueryAggregator.sol read-path aggregator the frontend batches through; touches every family.
  shared/libraries/         RevenueSplitLib (fee-split math), SmartTransferLib, BestRouteAcquirer.
services/art/   standalone Cloudflare Worker (IPFS cache + hosted-upload lifecycle). Reads the chain
                read-only to confirm graduation/ownership; otherwise decoupled from app/'s build.
tools/          validate-records.mjs (alignment-census shape gate), verify-record.mjs (the
                re-harvest-and-diff that actually checks truth), validate-walk.mjs, contract-surface.mjs.
```

Key edges:

- `ERC404BondingInstance -> ILiquidityDeployerModule (LiquidityDeployerModule | ZAMMLiquidityDeployerModule) -> vaults/{uni,zamm}.receiveContribution`
  — graduation liquidity routes the target cut into whichever vault the instance was wired to.
- `vaults/uni.{_convertVaultFeesToEth} / vaults/zamm.{_removeFeeLP} -> peripherals/zRouter` — the
  one shared allowance surface both LP vaults sell through (§3).
- `factories/* -> master/MasterRegistryV1` — every factory self-registers on deploy; the registry is
  the one place that knows the full set of live families.
- `app/src/generated/contracts.ts <- forge build` — CI (`app-ci.yml` G7) rebuilds contracts and
  diffs this file on every PR, so a contract ABI change that isn't re-generated reds the app build
  rather than drifting silently.

## 2. Families that must be changed together

Three places in this codebase hold more than one independent implementation of the same interface.
Nothing forces a change to one to touch the others — that's a design choice (each venue's mechanics
genuinely differ), not an oversight — but it is exactly where a fix has landed in one sibling and not
the rest before.

| interface | implementations | shared law that must match across them |
|---|---|---|
| `IAlignmentVault` | `AlignmentEndowmentVault` (Aave yield), `UniAlignmentVault` (Uniswap V4 LP), `ZAMMAlignmentVault` (ZAMM LP) | the benefactor/target/protocol fee split. Currently 1% protocol / 19% target / 80% benefactor on all three (`PROTOCOL_CUT_BPS` / `TARGET_CUT_BPS`, `UniAlignmentVault.sol:155-157`, `ZAMMAlignmentVault.sol:139-141`; the Aave endowment runs the equivalent split on its escrowed/vested tranches per `decisions/0008-two-vault-families.md` D3). A change to the split law in one file is a change to the other two, and to `RevenueSplitLib` if the law moves there. |
| `ILiquidityDeployerModule` | `LiquidityDeployerModule` (Uni V4 graduation), `ZAMMLiquidityDeployerModule` (ZAMM graduation) | the tithe/residue math on the graduation-time liquidity deploy. A rule change here (e.g. how parity-clamp leftover ETH is handled) must be read against both files; see `goals.yml`'s `erc404-fee-residue-parity` history for a prior case where only one side was fixed first and caught later by test. |
| `IInstanceLifecycle` | `ERC404BondingInstance`, `ERC1155Instance`, `ERC721AuctionInstance` | graduation/fee-split entry points and owner-gating. A setter-reachability gap (an `Ownable` factory missing a setter its vault exposes) has previously existed identically across more than one of these; check all three whenever one gets a new owner-settable knob. |

When touching any row's law in one implementation, the check is: open the other implementation(s)
in the same row and confirm the same change applies, is already true, or is deliberately out of
scope — and say which, in the PR. That sentence is the whole fix for this class of gap; nothing
automated currently enforces it (see §3 for what *is* automated).

## 3. Invariants enforced outside the compiler

A green gate here does not always mean the property it's named for actually holds — some of these
are lexical scans or shape checks, not proofs. Know which is which before trusting a green run as
the whole answer.

- **INV-1 (zRouter allowance sizing)** — `RISK_REGISTER.md` §P1-12. Enforced by
  `contracts/scripts/zrouter-approval-gate.sh`, a lexical scan over `src/`/`script/` that reads an
  approval and the swap that follows it in the same function body. It does not follow a value
  through a helper, assembly, or a low-level `call`. Re-read the register entry before adding any
  new zRouter call site.
- **Alignment-census truth vs. shape** — `tools/validate-records.mjs` (the CI gate) checks schema
  shape, provenance presence and `free + paid == total` arithmetic; it does **not** check that the
  numbers are real. `tools/verify-record.mjs` re-harvests and diffs for that, and is not wired into
  CI — it has to be run by hand. A record can pass the gate and still be wrong.
- **`expect-revert-gate.sh`** — guards the `vm.expectRevert` argument-evaluation-order footgun in
  Solidity tests. It exists because that mistake already reached `main` once past a green suite, in
  a test that lived in a fork-only (non-CI) suite rather than the gated one.
- **Fork-only suites** — `app/e2e/` (Playwright, tagged `@fork`) and any Foundry test that needs a
  seeded mainnet fork are **not** run by CI; they're a local gate (`ARCHITECTURE.md` §5). A defect
  only these suites would catch does not block a merge by itself.

- **Source vs. chain** — `contracts/src/` describes the next deployment; `contracts/deployments/mainnet.json`
  describes the one that is live (deployed 2026-12-13). A fix to a factory or registry in `src/`
  changes nothing on chain until a redeploy (factory) or UUPS upgrade (registry) that only the
  Timelock can execute, and no gate compares the two. The first instance is already on record: the
  self-registering vault factories and the one-vault-per-target guard are in `src/`, while mainnet
  runs the earlier factories and relies on the deploy script having registered each vault by hand
  (`contracts/docs/spec/CONTRACT_GRAPH.md` §2, 2026-12-14 note). Before describing what "the
  factory does", say which of the two you mean.

None of these are wrong to have — a lexical gate that's explicit about its blind spot is better than
no gate — but each is a place where "CI is green" needs a second sentence about what CI actually
checked.

## 4. Open thread to watch: the MS2/ZAMM reference-pool sweep

The most recent instance of the pattern this document is for, still in motion as of this writing:

`rotatable-acquisition` (merged 2026-12-05/06) rewired vault/factory liquidity acquisition through a
`RouteAcquirer` with a per-target "known-venue hint," so a vault doesn't fall through to the generic
best-route sweep for a venue that's already known. The ZAMM hint was wrong twice on the same day
before it was corrected by matching live on-chain `Initialize`/`Swap` event data rather than a
computed pool address — a concrete case of the §2 pattern (a value that looks derived but was
actually asserted needs an on-chain check, not a second read of the same formula).

The live follow-on is `ms2-v4-reference-self-poke`: the MS2/CULT V4 reference pool's price
checkpoint currently needs an external `mark-v4-reference.sh` call kept fresh by a human or a
keeper service before a sweep can use it (`v4-reference-sweep-no-keeper`, merged 2026-12-07). The
accepted design has the sweep call pay that marking transaction itself, with a ~30-minute
freshness window, so nobody has to remember to run the script — but as filed, `goals.yml`'s
`ms2-v4-reference-self-poke` exit clauses cover only the contract mechanism and its fork proof. The
operator's own follow-up request (an app-side UI that walks a benefactor through performing the
sweep, including the timing) is not yet one of this goal's exit clauses. If that goal is marked done
on the contract clauses alone, the UI half of what was asked for can ship nowhere and the gap
surfaces the same way the others in this document did: after the fact, by someone trying to use it.

**2026-12-14 note.** Both halves landed before launch: the contract side merged as PR #615
(`bdc393a4`, a convert against a cold or stale V4 reference marks it and warms instead of
reverting; the marking script reduced to a read-only status diagnostic), and the UI half shipped
as the vault page's sweep panel (`543ef5a4`) plus the claim-side warm-up notice
(`ms2-v4-claim-ui-guidance`, retired 2026-12-11). The goal's exit clauses were retired against the
contract proof, as written; the UI half was carried by a separate board ruling rather than a
clause. The pattern this section warned about did not bite this time, but the mechanism that would
have let it (a goal whose clauses name half of what was asked) was real and is the thing to look
for next time.
