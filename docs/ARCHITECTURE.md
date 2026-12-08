# Architecture — the frontend

**Read this before changing `app/`.** It is prescriptive: where things go, what may import what,
and the invariants that must always hold. A change that needs to break one of these rules changes
this document first, in the same pull request.

Companions: `OPERATIONS.md` (how changes land), `decisions/` (the ADRs, notably
`0001-web3-stack.md` and `0002-router.md`), `design/` (feature design notes),
`KNOWLEDGE_GRAPH.md` (the component graph across `app/`/`contracts/`/`services/`, and which
families have to be changed together), and `../contracts/README.md` for the contract side.

---

## 1. Stack (locked — see ADRs)

- **React 19 + Vite + TypeScript (strict).**
- **viem + wagmi** for all chain access (injected-only, no vendor). *(ADR-0001)*
- **@tanstack/react-query** — comes with wagmi; the single read-cache layer.
- **wouter** + a validated-param helper for routing. *(ADR-0002)*
- **CSS Modules + CSS-variable design tokens** for styling.
- **@wagmi/cli** generates typed contract bindings from the Foundry ABIs.
- **pnpm**, Vitest + Playwright, GitHub Actions.

---

## 2. Repository layout (monorepo)

```
/app          the frontend (React + Vite + TypeScript)
/contracts    Foundry project (Solidity, tests, deploy scripts, ABIs in out/)
/services     optional off-chain services (the art cache Worker)
/data         alignment census records and walk fixtures
/tools        repository checks and data tooling (see tools/README.md)
/docs         architecture, operations, decisions (ADRs), design notes, runbooks
```

`app/` and `contracts/` are one domain (monorepo) but distinct trees. The previous frontend was
removed once this one reached parity; the G6 gate keeps any import of it from returning.

## 3. `app/` internal layout

```
app/src/
  generated/   wagmi-CLI output (typed contract hooks). GENERATED ONLY — never hand-edit.
  lib/         framework-agnostic logic: wagmi config, chains, domain helpers, validators.
  components/  reusable view units (brutalist). No route/data orchestration.
  routes/      route-level views; compose components + lib; own data orchestration.
  styles/      tokens.css, reset.css, shared CSS Modules.
  main.tsx     entry: providers (Wagmi, QueryClient) + router shell.
```

## 4. Import rules (the dependency direction — enforced by lint)

- `generated/` imports **nothing** from the app (it's a leaf). *(lint: alias + relative)*
- `lib/` may import `generated/` and external deps. **Not** `components/` or `routes/`.
  *(lint: alias + relative)*
- `components/` may import `lib/`, `generated/`, `styles/`. **Not** `routes/`.
  *(lint: alias form only today — the relative form is not yet matched; see the note on that block
  in `app/eslint.config.js`.)*
- `routes/` may import everything below it.
- **Nothing** anywhere imports from `legacy/`. (Invariant **G6**, lint + CI grep.)

Direction is one-way: `routes → components → lib → generated`. No upward or cyclic imports.

`no-restricted-imports` matches its `patterns.group` globs against the **raw specifier string**, so
a rule must list both the `@/…` alias form and the relative form to see a violation. Each rule above
states which forms it currently matches; a form that is not listed is not enforced.

---

## 5. Invariants & gates (always hold; CI enforces every one of them)

G1 strict TS, 0 errors · G2 no `any`/unexplained `@ts-ignore` · G3 format clean · G4 unit tests
green · G5 build succeeds · G6 no `legacy/` imports · G7 generated code deterministic & unedited.

Each of G1–G7 is a named step in `.github/workflows/app-ci.yml`. A red gate blocks merge. A gate
that can't catch its violation is a bug in the gate — so this list carries only what CI runs.

**Not CI-enforced — run locally:** the Playwright e2e suite (`app/e2e/`, incl. the hello-chain
shell + connected-discovery specs). Most specs are tagged `@fork` and read an anvil mainnet-fork on
`:8545` with the platform contracts deployed, which needs a fork RPC endpoint; no such endpoint is
configured for CI, so the suite is a local gate:

```
cd app && pnpm chain:fork && pnpm chain:deploy && pnpm test:e2e
```

Wiring it into `app-ci.yml` requires a fork RPC available to the workflow; until that exists the
suite is not in the enforced set above.

---

## 6. TypeScript conventions

- `strict`, `noUncheckedIndexedAccess`, `exactOptionalPropertyTypes`, `noImplicitOverride`,
  `noFallthroughCasesInSwitch`, `isolatedModules`. No `any`. No non-null `!` to dodge a real check.
- Prefer `type` aliases + discriminated unions over enums. Validate external/URL/chain input at
  the boundary (e.g. `viem.isAddress`) — types are not runtime validation.
- One exported responsibility per module; colocate a `*.test.ts` beside non-trivial logic.

## 7. Chain access & data

- **All** reads/writes go through wagmi hooks built on the generated bindings. No ad-hoc `fetch`
  to RPC, no hand-rolled adapters (that was micro-web3 — gone).
- TanStack Query (via wagmi) is the only read cache. wagmi derives query keys from
  `{address, abi, functionName, args, chainId}` — we don't hand-author keys.
- **Tx-state convention (every write flow):**
  `useWriteContract` drives submit; `useWaitForTransactionReceipt({ hash })` drives confirmation.
  Surface the real transitions only — `confirm in wallet → confirming → success/error` — **no
  optimistic UI**. Quote a write before sending and apply an explicit slippage guard. On confirmed
  success, **invalidate the query cache** so dependent reads refetch. Error text prefers viem's
  `shortMessage`.
- Reads batch via multicall: prefer one `useReadContracts` over N `useReadContract` for a panel
  (one `eth_call`). No per-render RPC storms. Reads that need an argument only when ready (e.g. a
  user-address balance, a quote for a typed amount) gate with `query: { enabled }`.

## 8. Wallet rule (own the pixels, rent the plumbing, never touch the keys)

- We hand-author the brutalist connect UI on wagmi's **headless** hooks.
- wagmi owns connector logic: EIP-6963 discovery (default-on), reconnect/`rdns` persistence,
  EIP-1193 event→state, multi-tab sync. We do **not** reimplement these.
- We **never** custody keys. Users bring their own wallet via injected/EIP-6963. No embedded
  wallets / hosted enclaves. *(ADR-0001)*

## 9. Contract bindings & the fork bridge

- `wagmi.config.ts` uses the `@wagmi/cli` **foundry** plugin against `/contracts` (ABIs from
  `out/`) + the **react** plugin → typed hooks into `app/src/generated/`.
- Fork/deployment addresses flow in from `app/src/config/local-deployment.json`, **regenerated
  every deploy** by the viem dev-chain bridge (`pnpm chain:fork` + `chain:deploy`,
  `app/scripts/dev-chain/`). Addresses are non-deterministic (`DeployAnvil` salts off
  `block.timestamp`), so the committed copy is a zero-address placeholder; `pnpm wagmi:generate`
  regenerates bindings on (re)deploy so they never go stale. Generation is deterministic (G7).
- The **fossil** (EXEC404, a pre-factory genesis contract) is the exception: it carries a
  hand-curated as-const ABI in `lib/exec404.ts` (not factory bindings) and is read at its mainnet
  address — same on mainnet and fork. Dev reads/writes target the fork via `EXEC404_CHAIN_ID`.
- Bindings are the contract↔frontend seam. The richer typed **domain layer** (profiles,
  collections, the 3 metadata scopes, modules, messages) lives in `lib/` on top of the generated
  hooks.

## 10. Styling

- CSS Modules (`*.module.css`) scoped per component; shared values come only from
  `styles/tokens.css` (CSS custom properties). No utility-class soup, no inline style sprawl.
- The Gallery Brutalism demos (`docs/examples/`, `docs/DESIGN_SYSTEM_V2.md`) are the visual
  source of truth. Match structure/spacing/class-names; don't invent conventional decoration.

## 11. Naming

Follow `docs/NAMING_CONVENTIONS.md` (`*Page`/`*Route`, `*View`, `*Panel`, `*Card`, `*Form`,
`*Interface`). Files match their default export.

---

## 12. Anti-patterns

Banned outright — each one is a way a frontend decays into half-finished states:
- ❌ A stub behind a rendered control / `throw "not implemented"` on a live path.
- ❌ `any`, `@ts-ignore` without a written reason, non-null `!` to silence a real error.
- ❌ Manual DOM manipulation, `setTimeout` mount hacks, `shouldUpdate`-style re-render dodges.
- ❌ Hand-rolled RPC/ABI/connector code (use viem/wagmi/generated bindings).
- ❌ Any import from `legacy/`.
- ❌ Editing files in `generated/` by hand.

If it isn't ready, it isn't in the UI. Cut scope; never lower the bar.

---

## 13. Making a change

Before: read this document and any design note in `docs/design/` that covers the feature. During:
keep the import rules and invariants; where the design leaves a choice open, settle it in the pull
request rather than in the code alone. After: the change's tests pass and every gate in
`OPERATIONS.md`'s Definition of Done is green.
