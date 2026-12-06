# Operations — how changes land

How a change moves from a branch to `main`, what it must pass on the way, and where its
documentation goes. `ARCHITECTURE.md` covers how the frontend is built; `../contracts/README.md`
covers the contracts.

---

## Design before implementation

A change that adds a feature or moves a boundary starts from a written design: a note in
`docs/design/` for a feature, an ADR in `docs/decisions/` for an architectural choice. The design
states the goal, the decisions with their reasons, and how the result is verified. Implementation
starts once no load-bearing decision is left open, and the note is updated as decisions land.

---

## Definition of Done

Nothing merges unless all of these hold:

- **TypeScript strict, zero errors.** No `any`, no `@ts-ignore` without a written reason.
- **Lint and format clean** (ESLint + Prettier for `app/`, `forge fmt` for `contracts/`).
- **CI green** — every workflow under `.github/workflows/` that the change touches.
- **No stubs.** No TODO behind a rendered control, no `throw "not implemented"` on a live path.
  If it ships, it works; if it is not ready, it is not in the UI.
- **Contracts: tests pass.** New or changed Solidity has Foundry tests, and the suite is green.
- **A runnable proof.** The slice runs on the anvil mainnet fork, or a test exercises it end to
  end. An assertion that it works is not a proof.
- **Docs updated.** The design note, ADR or runbook the change affects describes what the code
  now does.

A change that cannot meet these is not done. Cut scope rather than lower the bar.

---

## Branches and pull requests

**Trunk-based, small, frequent.** `main` is the trunk and stays releasable.

- One short-lived branch per change → pull request → merge to `main` once the Definition of Done
  holds. Merge within a day or two rather than accumulating a large branch.
- **Conventional Commits** for commit subjects and pull request titles (`fix:`, `feat:`, `docs:`,
  `chore:`, …, optionally scoped). Release tooling reads them.
- Pull requests that touch contracts get an adversarial review of the diff before merge: the
  reviewer looks for the way it breaks, not for confirmation that it works.

---

## Publication guards

Everything tracked in this repository is public. `publication-guard-ci.yml` refuses:

- local machine paths (`tools/check-no-local-paths.mjs`);
- internal process language — ticket ids, personal handles, work-tracking vocabulary — so that a
  comment states its reason rather than pointing at a record a reader cannot open
  (`tools/check-process-language.mjs`);
- names the project holds back from publication (`tools/forbidden-mentions.mjs`).

Each guard has a `--self-test` that CI runs first, so a guard that stops catching what it claims
fails on its own.

---

## Doc system

| Doc | Role |
|---|---|
| `docs/ARCHITECTURE.md` | Frontend architecture: stack, layout, import rules, gates |
| `docs/OPERATIONS.md` | This document — how changes land |
| `docs/decisions/NNNN-*.md` | ADRs — one architectural choice each, with its reasons |
| `docs/design/` | Design notes for individual features, cited by the code that implements them |
| `docs/*-DEPLOY-RUNBOOK.md` | Step-by-step deployment procedures, per network |
| `docs/RISK_REGISTER.md` | Known risks, their mitigations and status |
| `docs/contract-facts.md` | On-chain facts the frontend relies on |
| `docs/ALIGNMENT-CATALOG.md` | Generated from `data/alignment/` — never hand-edited |

**Docs are local by default.** `docs/*` is ignored, and a doc is published by naming it back in
`.gitignore`. A published doc describes the system as it stands, and never cites a path a reader
cannot open.

**A doc that disagrees with the code is a bug in the doc.** Update it in the same change that
makes it wrong.
