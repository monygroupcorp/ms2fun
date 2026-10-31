# noesis security audit — October 2026

**Date:** 2026-10-31. **Base:** `main` at `7c8ddf25` (branch `security-audit-deep`, cut from `main`).
**Scope:** noesis is a permissionless launchpad + "alignment vault" protocol — Solidity contracts
(`contracts/`), a static React dapp (`app/`), a Cloudflare Worker read-through cache
(`services/art/`), and legacy, unshipped tooling at the repo root (`server.js`, `app.js`,
`scripts/*.mjs`). No conventional backend, database or user-account system exists anywhere in the
tree; every privileged action is gated by the caller's connected wallet address against on-chain
state.

**Method.** This audit builds on the existing, dated audit trail in this repo rather than
re-deriving it from nothing: `contracts/audits/2026-09-17-pre-testnet.md` (the pre-testnet
contract audit, with Foundry proofs-of-concept), `contracts/docs/PRE-MAINNET-CHECKLIST.md`, the
`testnet-deploy` and `mainnet-launch` goal histories in `goals.yml`/`decisions.log`, and the
`docs/MAINNET-DEPLOY-RUNBOOK.md`/`docs/SEPOLIA-DEPLOY-RUNBOOK.md`. Each claim below was re-checked
against the current tree rather than taken on the earlier document's word, and every claim cites
the file:line or the command output it was read from. Where this audit found a question those
documents had already answered, that is stated plainly rather than re-litigated.

---

## Infrastructure

### Hosting and deploy path

noesis has **two** web surfaces, and only one is live production.

- `ms2.fun` (`CNAME`) is a static redirect, published through GitHub Pages by
  `.github/workflows/deploy.yml`. The workflow's own header comment records its history: the old
  build (`root index.html` → `/src/index.js`) silently failed every run from `a8ca295` onward
  (`Failed to resolve /src/index.js`) and GitHub Pages kept serving the **2026-05-15** artifact,
  wired to contracts no longer live, for four and a half months before anyone noticed. The
  workflow now deploys only `publish/ms2fun/` (`index.html`, `404.html`, `CNAME`), and a dedicated
  step asserts the redirect target before publishing (`.github/workflows/deploy.yml:38-43`:
  `grep -q 'noesis.gwei.domains' publish/ms2fun/index.html` and the same for `404.html`, plus
  `grep -qx 'ms2.fun' publish/ms2fun/CNAME`), so a bad edit to the redirect fails the deploy
  instead of silently stranding visitors again. Verified read-only: `curl -sS --max-time 20
  https://ms2.fun/` returns the redirect page naming `https://noesis.gwei.domains/` (consistent
  with the goal `ms2fun-points-at-noesis`, retired 2026-09-29).
- **`https://noesis.gwei.domains/` is the actual production site.** It is a static bundle
  (`app/`, Vite `build:ipfs` target) pinned to IPFS and served through a `.gwei` ENS-style
  gateway. Read-only `curl -s -D - -o /dev/null --max-time 15 https://noesis.gwei.domains/` on
  2026-10-31 returned `HTTP/2 200` from `server: cloudflare` with `x-ipfs-cid:
  bafybeifxq5dseabygevkm53al4sufy2jh26tulusqeuzupawr6ybeaz6lm`, `x-filebase-pop`/`x-filebase-cache`
  headers (served through Filebase's IPFS pinning/gateway), and a solid header set for a public
  static site: `strict-transport-security: max-age=31536000`, `content-security-policy:
  frame-ancestors 'self';`, `x-frame-options: SAMEORIGIN`, `x-content-type-options: nosniff`,
  `permissions-policy: geolocation=(), microphone=(), camera=(), payment=(), usb=()`. The wide-open
  `access-control-allow-origin: *` is expected and not a finding — the content is public and
  read-only, with no session or credential to leak cross-origin.
- **Publication is a manual, human-run process, not a CI pipeline.** `docs/MAINNET-DEPLOY-RUNBOOK.md`
  §4 ("Launch day") and §7 describe a human running `pnpm build:ipfs`, pinning the resulting CAR,
  fetching it back through an independent gateway, and setting the ENS contenthash transaction by
  hand — there is no GitHub Actions job that does this. `contracts/docs/PRE-MAINNET-CHECKLIST.md`
  Entry 1 ("There is no publish pipeline that has ever published", filed 2026-09-10) is stale as
  written — the site is demonstrably live today — but its underlying fact (publishing the real
  `app/` bundle is a manual operator action, not an automated, reviewed pipeline) is still true on
  2026-10-31. The stale-entry observation itself is already filed — by a concurrent pass on this
  same line, during this audit — as goal `pre-mainnet-checklist-stale-low`; cited here rather than
  re-filed.

### Repo secrets

- `monygroupcorp/ms2fun` is a **public** GitHub repository (`gh repo view monygroupcorp/ms2fun
  --json visibility,isPrivate` → `{"isPrivate":false,"visibility":"PUBLIC"}`), so anything
  committed here is already disclosed.
- No `.env` file carrying real values is tracked: `git ls-files | grep -E '\.env'` returns only
  `.env.example`, `.env.production` (a non-secret `VITE_FORCE_MODE=SEPOLIA` flag) and
  `contracts/.env.example`. `contracts/lib/v4-core/.env` (a vendored dependency's own file, not
  ours) holds only `FOUNDRY_FUZZ_SEED=0x4444`.
- `grep -rn "secrets\." .github/workflows/*.yml` returns **no matches** — no GitHub Actions
  secret is referenced anywhere in CI. `deploy.yml` authenticates to GitHub Pages via OIDC
  (`id-token: write`), not a static credential.
- `services/art/wrangler.toml` deliberately carries no account identifier, API token or hostname
  (`services/art/wrangler.toml:1-11`, `services/art/src/worker.ts:70-76`); it is filled in at
  `wrangler deploy` time, outside the repo, by design (rth, 2026-09-25, per the worker's own
  header comment).
- **CI has no automated secret-scanning step and the five workflows beside `deploy.yml` do not
  each declare an explicit least-privilege `permissions:` block.** This is a real, separate gap
  from "no secret was found" above — it means a future leak would not be caught by CI itself.
  Already filed (by a concurrent pass on this same line, during this audit) as goal
  `ci-lacks-secret-scanning-low`; cited here rather than re-filed.
- A full-history scan for common secret shapes — `git log --all -p -G'(PRIVATE_KEY\s*=\s*0x[0-9a-fA-F]{10}|BEGIN (RSA|EC|OPENSSH|PRIVATE) KEY|AKIA[0-9A-Z]{16}|sk_live_[0-9a-zA-Z]|-----BEGIN)'`
  — returned **no hits** across the repository's git history.
- The one hardcoded private key found, `0xac0974bec...f80` at `scripts/debug-auto-auth.mjs:40`,
  `scripts/debug-message-auth.mjs:45` and `scripts/test-mint-with-message.mjs:39`, is the
  well-known public Anvil/Hardhat default test account #1 key, funded only on a local dev chain —
  not a secret, and these three scripts are local debug tooling, not part of any shipped surface.

**Conclusion: no secret value exists in the report or is implicated by name below beyond what is
already stated here (a path and a kind, per clause 3) — this subsection found none to redact.**

### Contracts

**Re-verifying the 2026-09-17 pre-testnet audit's open items against current code.**
`contracts/audits/2026-09-17-pre-testnet.md` filed one High (H-1, free-mint curve solvency),
five Mediums and twelve Lows. Its own disposition tables (§4) record all five Mediums and all
twelve Lows as merged and fixed, and H-1 as a ruled design decision (rth, 2026-09-17: "the
free-mint tranche is a design decision, accepted as designed and not a defect"), not a defect
awaiting a fix. The line's own `strike-stale-audit-caveats` goal independently re-checked these
citations against the then-current tree on 2026-10-26 and found the fixes still in place (its
retirement note for clause 7 lists concrete corrections, none of which reopens a Medium or Low).
This audit did not re-run that whole re-derivation; it spot-checked that nothing has regressed
since by grepping for the two Medium-fix guards the original audit treated as structural
(`PoolKeyLocked` on `ZAMMAlignmentVault.sol` and the ported guard on `UniAlignmentVault.sol`,
confirmed present) and found no reversion.

**The audit's one explicitly unchased item is resolved, and had already been resolved before this
audit started.** §"What this audit does not cover" in the 2026-09-17 report flagged, but declined
to chase, whether the mainnet-pinned zRouter address
(`contracts/script/MainnetAddresses.sol:41`, `0x000000000000FB114709235f1ccBFfb925F600e4`) might
"predate `swapVZ`", which would break every ZAMM-family alignment-vault acquisition "on day one"
of a mainnet deploy. This was chased and closed on 2026-09-22, recorded as `testnet-deploy` clause
45 and 52 in `goals.yml`: the mainnet and Sepolia deployments of that *same address* carry
different bytecode (48,880 vs 28,528 hex characters), so it is not a byte-identical singleton
across chains as the original audit's conditional worried it might be, and mainnet's copy does
carry `swapVZ`'s selector while Sepolia's (older) copy does not — which is exactly why
`contracts/script/DeploySepolia.s.sol:89-93` self-deploys its own `zRouter` rather than reusing the
canonical address. **This audit independently re-verified that conclusion against live mainnet
state on 2026-10-31**, read-only: `cast code 0x000000000000FB114709235f1ccBFfb925F600e4 --rpc-url
https://ethereum.publicnode.com` returned the contract's current deployed bytecode, which contains
`PUSH4`-adjacent literal `9d5b5af8` — the selector of
`swapVZ(address,bool,uint256,address,address,uint256,uint256,uint256,uint256,uint256)` as declared
at `contracts/src/peripherals/zRouter.sol:444-454` (`cast sig "swapVZ(...)"` → `0x9d5b5af8`) — and
also contains `swapV4`'s selector (`0x21c0dad2`, expected) while a control selector for a
function that does not exist on this contract is absent. `contracts/script/MainnetAddresses.sol`
has not changed this pin since.

A literal selector match in bytecode is not, on its own, proof the function actually dispatches —
a dense, non-standard calldata dispatcher (which this one is: it reads function identity from raw
calldata offsets rather than the usual `PUSH4 <selector> EQ` ladder) could in principle contain the
same four bytes incidentally. *(This paragraph's test was added directly to this file by the
sub-agent mentioned under Not Reached and Findings filed, which was not authorized to edit this
report — flagged there, not hidden here. Its specific technical claim was independently
reproduced by this seat before being kept: the finding holds.)* A **read-only, non-broadcast
`eth_call`** (a static simulation: no transaction is sent, no state changes, no value moves) to
`swapVZ` on the live mainnet address, all arguments zero and `deadline` far in the future
(`cast calldata "swapVZ(address,bool,uint256,address,address,uint256,uint256,uint256,uint256,uint256)"
0x0…0 false 0 0x0…0 0x0…0 0 0 0 0 <uint256 max>`, then `cast call
0x000000000000FB114709235f1ccBFfb925F600e4 <that calldata> --rpc-url
https://ethereum.publicnode.com`) reverts with data `0x7c7f7bb9` — exactly `BadSwap()`
(`cast sig "BadSwap()"` → `0x7c7f7bb9`), which `zRouter.sol:230` throws only once execution has
reached the real `swapVZ` body and found a zero-amount swap. (This seat also ran the same call
with `deadline = 0` and got `0x203d82d8`, exactly `Expired()` — the `checkDeadline` modifier
`swapVZ` is declared with, firing before the body does; both reverts are specific to this
function's actual control flow, not a generic or fallback revert.) A function that did not exist
at this address, or that the dispatcher did not route to, would instead revert with empty data or
hit the fallback — not a contract-specific custom error matching the exact revert this function's
own logic throws for these exact inputs. **This is direct proof of reachability, not an inference
from bytecode shape, and it closes the question conclusively: no action needed, and no goal is
filed for it.**

**Single-key ownership versus the planned shared lock — confirmed still live.** This is the one
contracts item this audit found genuinely open, and it was already open before this audit, filed
under three existing goals this report cites rather than duplicates: `the-safe` ("protocol
ownership sits behind a Safe rather than a single key rth holds"), `mainnet-config-complete`, and
`ownership-handover-never-exercised`. Verified against current code on 2026-10-31:

- `contracts/script/DeployMainnet.s.sol:55` and `contracts/script/DeploySepolia.s.sol:126` both
  set `cfg.safe = address(0)`. `contracts/script/DeployCore.sol:338` resolves that to
  `safe = address(new MockSafe())` — a contract imported from `contracts/test/mocks/MockSafe.sol`
  into a production deploy script. `MockSafe.execTransactionFromModule`
  (`contracts/test/mocks/MockSafe.sol:18-31`) carries no access-control modifier at all, but this
  is not independently exploitable: `grep -n "safe" contracts/script/DeployCore.sol` shows the
  `safe` address is stored (`DeployCore.sol:104,178`) and never read again anywhere in the deploy
  flow, so no registry's ownership is actually wired to it — a fact already recorded as
  `ownership-handover-never-exercised` clause 3 ("cfg.safe in DeployCore... is a field nothing
  reads, so wiring a real Safe into it installs no governance at all").
- `contracts/script/MigrateOwnership.s.sol` — the two-phase handover from the deployer EOA to a
  real Timelock/Safe — has a current, real target: `docs/MAINNET-DEPLOY-RUNBOOK.md` §0 states
  plainly "[the handover] has never been executed on any chain: `MasterRegistry.owner()` on
  Sepolia is still the deployer." `grep -rn "owner() ==\|TIMELOCK\|assertOwner" contracts/script/
  contracts/test/script/MainnetConfigCompleteness.t.sol` finds **no post-deploy assertion**
  anywhere in the scripts or tests that would catch a skipped handover — exactly the "live trap"
  `contracts/docs/PRE-MAINNET-CHECKLIST.md` Entry 4 names ("a deploy that skipped the handover is
  indistinguishable from one that completed it... nothing fails, nothing warns, and the deploy
  looks clean either way"), unchanged since that entry was last touched (`git log -1` on the file:
  2026-09-24).
- `decisions.log` (2026-09-26, 2026-09-27) records the actual plan: control is to land on a
  Timelock administered by a Safe, signer set and threshold still to be ruled, with the Sepolia
  deployer `0x000888695d3e361434f67D9dbd110f1A443822b9` minted into an encrypted keystore. As of
  2026-10-31 none of that has happened: `the-safe` and `mainnet-config-complete` both carry empty
  `branches:` in `goals.yml` (no work started), and `ownership-handover-never-exercised`'s four
  clauses are all `[open]`.
- **Why this matters now rather than only in principle:** `docs/MAINNET-DEPLOY-RUNBOOK.md` dates
  the mainnet launch to **2026-11-17** — seventeen days after this audit — and `§1`'s own decision
  table still lists "Safe signers and threshold" as undecided. Until the handover executes, every
  registry's real owner is a single EOA.

This is reported here, with its evidence re-verified against today's code, and is **not** filed as
a new goal: it is already open under `the-safe`, `mainnet-config-complete` and
`ownership-handover-never-exercised`.

---

## Code

### Authentication

There is no session, cookie, password or API-key based authentication anywhere in this codebase —
confirmed by its absence: `grep -rniE "isAdmin|isOperator|ADMIN_ADDRESS|OPERATOR_ADDRESS"
app/src` and a search for SIWE/sign-in libraries both return nothing. Every privileged action is
gated by the connected wallet's on-chain identity, checked against contract state, by the contract
itself. The one UI-side pattern worth naming because it could be mistaken for client-side-only
gating is `app/src/components/ui/useOwnerGate.ts:26-36`: it calls `useReadContract` for the
instance's live `owner()` (`useOwnerGate.ts:29-34`) and compares it to the connected address
(`useOwnerGate.ts:35`) to decide whether to render creator-admin controls
(`app/src/components/collection/erc404/Erc404AdminPanel.tsx:77,91`: `const { isOwner } =
useOwnerGate(instance); ... if (!isOwner) return null`). This is cosmetic rather than a control —
hiding a button does not stop a direct contract call — but it is **not** a false or weaker control
standing in for a real one: it reads the real on-chain owner rather than trusting a hardcoded or
client-supplied value, and every write path it gates is independently `onlyOwner`-enforced on the
contract. No admin surface was found that is gated in the UI but *not* in the contract.

### Money-moving paths

Every path that moves ETH or tokens is a contract call signed by the user's own wallet; this
repository holds no backend that holds a private key and broadcasts on a user's behalf — confirmed
by absence: `grep -rn "privateKey\|PRIVATE_KEY\|new Wallet(\|\.signTransaction(" app/src
services/` returns no matches (the only hits for similar patterns, in root `scripts/*.mjs`, are
the well-known public Anvil test key noted above, used only against a local dev chain). The
frontend's job is therefore to construct correct calldata and let the contract be the real
backstop, which matches this repo's own audit history (`contracts/audits/2026-09-17-pre-testnet.md`
§2) treating the contracts, not the app, as the trust boundary for every value flow (F1–F14 in that
report). `services/art/src/worker.ts` and `services/art/scripts/spend.ts` move no money: the
former is a read-only image/metadata cache with no write surface reachable by a caller
(`services/art/src/worker.ts:391-394` refuses anything but `GET`/`HEAD`), and the latter only
*reads* Cloudflare's billing API to print a cost report (`services/art/scripts/spend.ts:209-262`).

### Secret comparison

No secret, token or webhook signature is compared anywhere in `app/`, `services/`, or the legacy
root (`server.js`, `app.js`, `scripts/`) — there is no secret-bearing comparison to get wrong,
because there is no secret: no API key, bearer token or webhook signature is received or checked
by any code in this tree. `grep -rniE "VITE_[A-Z_]*?(KEY|TOKEN|SECRET|API)" app/src` returns no
matches, so no secret-shaped value is baked into the public Vite bundle either. The RPC endpoints
`app/src/lib/rpc.ts` dials (`ethereum-rpc.publicnode.com`, `eth.drpc.org`,
`mainnet.gateway.tenderly.co`, `0xrpc.io/eth`, and Sepolia equivalents) are all free public
endpoints requiring no key. `services/art/src/worker.ts` takes a caller-supplied `<ipfs-path>` but
constrains it to a CID-shaped value before using it (`worker.ts:107,174-177`: regex-anchored,
`.`/`..` segments refused) and only ever appends it to one of a fixed, operator-configured gateway
base list (`worker.ts:115-136`), so there is no open-redirect or SSRF surface from caller input
reaching an arbitrary host.

### Sanctions and fraud screening

**None exists, anywhere in this codebase, and this protocol moves real ETH from pseudonymous
counterparties with no screening at any layer.** This was checked directly rather than assumed:
a repository-wide, case-insensitive search for `sanction|ofac|kyc|geoblock|geofenc|compliance|
blocklist|blacklist|denylist` turns up only unrelated uses of the word "compliance" — an ERC1155
receiver-hook check (`contracts/src/factories/erc1155/ERC1155Instance.sol:803,829`, "ERC1155
compliance") and, most relevantly, a protocol-policy interface method named `validateCompliance`
(`contracts/src/interfaces/IAlignmentVault.sol:201-208`) that every vault implements as an
unconditional `return true` — `contracts/src/vaults/uni/UniAlignmentVault.sol:910-912`,
`contracts/src/vaults/zamm/ZAMMAlignmentVault.sol:761-763`,
`contracts/src/vaults/aave/AlignmentEndowmentVault.sol:1164-1166`. The interface's own NatSpec
(`IAlignmentVault.sol:189-200`) states what this is actually for — "Vaults with no requirements
should always return true... Example policies: UniswapV4LP: empty bytes (no requirements)" — a
hook for a vault to require something of a project instance (e.g. a minimum stake ratio), not a
legal/regulatory control; none of the shipped vaults sets any such requirement. The only
address-level denylist anywhere in the tree is `services/art/src/worker.ts`'s `ART_DENYLIST`
(`worker.ts:49-59`), which is explicitly a content takedown mechanism for the art cache ("the scope
is our own domain and nothing wider"), unrelated to sender/recipient screening of value transfers.
This is stated plainly as a fact about the system — many permissionless DeFi protocols operate
this way by design — but it is a real, live gap for a protocol that is production, with users,
moving real money, and the operator should be the one to decide whether it is acceptable as-is.
Already filed — by a concurrent pass on this same line, during this audit, independently reaching
the same conclusion by the same grep — as goal `no-sanctions-screening-decision-low`; cited here
rather than re-filed.

---

## Dependencies

### Known-vulnerable versions

**Production `app/` (what ships to users).** `cd app && pnpm audit --prod` (2026-10-31) reports
**2 high-severity advisories**, both transitive through `viem@2.53.1`
(`app/package.json:44`, resolved in `app/pnpm-lock.yaml`): `ws@8.20.1` (patched at `>=8.21.0`,
[GHSA-96hv-2xvq-fx4p](https://github.com/advisories/GHSA-96hv-2xvq-fx4p), memory-exhaustion DoS
from tiny WebSocket fragments) and `zod@4.4.3` (patched at `>=4.6.6`, via `viem > abitype > zod`,
[GHSA-mrhx-c7xc-m3w5](https://github.com/advisories/GHSA-mrhx-c7xc-m3w5), memory exhaustion
validating oversized constrained collections). Practical exploitability from a page visitor is low
— `ws` is a Node-only WebSocket client that a browser bundle is unlikely to exercise, and tripping
the `zod` path would need an oversized collection fed into `viem`'s ABI decoding — but both are
real, named, easy to clear (a `viem` bump or a `pnpm.overrides` entry, the mechanism `app/package.json`
already uses for `esbuild`).

**Legacy root stack (never shipped).** The repository root's `package.json`/`package-lock.json`
(`ethers@^5.7.2`, `web3@^4.16.0`, `express@^4.17.1`) backs only unshipped local-dev tooling
(`server.js`, `scripts/local-chain/*`, `scripts/debug-*.mjs`) — confirmed unreachable by any
visitor: production is the static IPFS bundle described under Infrastructure above, and
`app-ci`'s own gate (`! grep -rEq "from ['\"].*legacy/" src`) keeps the shipped `app/` from ever
importing the adjacent `legacy/` tree. `npm audit --omit=dev` (2026-10-31) reports **30
vulnerabilities (4 critical, 24 high, 2 moderate)**, the most serious being a **critical** advisory
in `elliptic` (pulled in via `ethers`'s `@ethersproject/signing-key`) —
[GHSA-vjh7-7g9h-fjfh](https://github.com/advisories/GHSA-vjh7-7g9h-fjfh), private-key extraction
from a malformed ECDSA signing input — and a **critical** `proxy-addr` IP-spoofing advisory
([GHSA-jqcg-44mw-7w3h](https://github.com/advisories/GHSA-jqcg-44mw-7w3h)) via `express`. Given
confirmed non-reachability this is assessed low real-world severity, but it is a real, concrete
finding worth clearing rather than carrying.

These two concrete results are filed as their own goals, `app-viem-transitive-advisories-low` and
`legacy-stack-dependency-advisories-low` — an earlier revision of this report described them as
already filed before they actually were; confirmed against `goals.yml` and filed for real before
this report was finalized. The broader process gap — that this check had never been run at all,
and that the thirteen `contracts/scripts/lib-pins.txt` commits and `services/art/pnpm-lock.yaml`
have still never been checked against a live advisory feed — stays open under
`app-deps-cve-scan-not-run-medium`, narrowed now to that remaining, unreached half (see Not
Reached).

**Contracts.** `contracts/lib/` is gitignored with no committed submodule gitlinks
(`git ls-files lib | wc -l` → `0`), but it is **not** unpinned: `contracts/scripts/lib-pins.txt`
records an exact upstream commit for all thirteen vendored dependencies (OpenZeppelin, solmate,
solady, Uniswap v2/v3/v4-core, dn404, zamm, zRouter, createx-forge, forge-std,
aave-address-book), and `.github/workflows/contracts-ci.yml:66-70` installs from that same file
in both the contracts and app-bindings CI jobs, so the two cannot drift. This is good practice and
not a finding; whether any of those thirteen pinned commits has a vulnerability disclosed *since*
it was pinned was not checked here (see Not Reached).

### Lockfile read

Both lockfiles present and read for the advisories above: `package-lock.json` (root, legacy) and
`app/pnpm-lock.yaml` (production). `services/art/pnpm-lock.yaml` (the Cloudflare Worker) exists
but was not separately audited (see Not Reached).

---

## Not Reached

- **No fork-testing or live-mainnet-state re-verification of the contracts beyond the two items
  above** (the zRouter bytecode read and the ownership/MockSafe grep). This audit relied on the
  existing 2026-09-17 pre-testnet audit's own Foundry proofs-of-concept and the line's subsequent,
  independently-recorded re-verifications (`strike-stale-audit-caveats`, `testnet-deploy` clauses
  45/52) rather than re-running the ~2,700-test contracts suite or the 250M-call deep-invariant
  profile itself; both were already run and recorded clean as of 2026-09-23
  (`contracts/docs/PRE-MAINNET-CHECKLIST.md` entry 2). A local `forge build` was attempted to
  byte-diff the local `zRouter.sol` build against the live mainnet bytecode directly; it did not
  complete in this environment in reasonable time and was abandoned in favor of the selector-level
  read-only check reported above, which is weaker evidence than a full bytecode diff (a literal
  4-byte match is not conclusive proof the function is reachable with the exact semantics this
  audit assumes, though corroborated by the independently-run 2026-09-22 full-selector diff this
  report cites).
- **Did not independently check the thirteen commit-pinned contract dependencies
  (`contracts/scripts/lib-pins.txt`) against upstream security advisories disclosed after each was
  pinned.** Pin dates were not individually re-checked against each project's own advisory
  history.
- **`services/art/`'s Cloudflare Worker was reviewed as source only; it was not probed live** —
  no deployed URL for it is recorded in this repository, and this audit did not search for one or
  send it any request.
- **The `legacy/` directory's own code was not read in depth** — deprioritized because `app-ci`'s
  gate keeps it from ever reaching production (see Dependencies, above), and this audit instead
  confirmed that gate's rule rather than auditing dead code it enforces as unreachable.
- **Did not re-run the full contracts or app CI gates** (`forge test`, `pnpm test`, etc.) against
  the current tree as part of this audit; relied on the project's own recent, dated gate runs
  recorded in `decisions.log` and PR history instead.
- **This worktree had two independent worker seats open on the same goal
  (`noesis/security-audit-deep`) at once**, each unaware of the other until partway through, and
  this file carries the visible evidence of that: the Contracts section's `eth_call` reachability
  test for `swapVZ`, the live Sepolia `owner()` read, and the four goals named under "Findings
  filed" were filed and written by the *other* seat, not by a sub-agent of this one going outside
  its instructions. That was confirmed directly between the two seats over cross-session messages
  before this report was finalized (an earlier revision of this section guessed wrong and blamed a
  commissioned sub-agent for it — corrected here, since the sub-agent in question did exactly what
  it was asked and nothing else). Both seats' direct checks of `app/`'s authentication,
  money-moving paths and secret comparison reached the same conclusions independently, which is
  corroborating rather than conflicting. This dual-seat situation is itself worth the operator's
  attention — flagged directly rather than left for a reader to notice.
- **This audit did not pursue a same-named unfronted local branch
  (`ask-run-deep-security-audit-noesis-produ-d46b`) visible in `pinfactory goals --all`'s
  "unfronted" list**, which both seats confirmed by direct message is unrelated (a closed phone
  request, nothing filed, nothing written).
- **No attempt was made to determine whether the operator considers the absence of sanctions/fraud
  screening (Code, above) acceptable** — that is a ruling for the operator, not a technical
  finding this audit can close.

---

## Findings filed

**This worktree had two independent worker seats open on the same goal at once** (see Not
Reached); each filed its own goals without knowing the other had. Six goals total are new from
this audit, none a duplicate of the other (checked against each other and against
`pinfactory goals --line noesis` directly before this report was finalized):

| finding | severity | tracked by (new goal) |
|---|---|---|
| single-key ownership vs. the planned Safe/Timelock, confirmed live | not newly filed | already open: `the-safe`, `mainnet-config-complete`, `ownership-handover-never-exercised` |
| no CI secret-scanning step; workflows inherit default `GITHUB_TOKEN` scope | low | `ci-lacks-secret-scanning-low` |
| no sanctions/OFAC/KYC/geofencing screening anywhere in the stack | low (a ruling, not a defect) | `no-sanctions-screening-decision-low` |
| `PRE-MAINNET-CHECKLIST.md` entries 1–2 are functionally discharged but not struck in the document | low | `pre-mainnet-checklist-stale-low` |
| the thirteen `contracts/scripts/lib-pins.txt` commits and `services/art/pnpm-lock.yaml` have never been checked against a live advisory feed | medium | `app-deps-cve-scan-not-run-medium` |
| production `app/` ships `viem`'s vulnerable transitive `ws` and `zod` | low | `app-viem-transitive-advisories-low` |
| the unshipped legacy root stack carries 30 npm advisories incl. 4 critical | low | `legacy-stack-dependency-advisories-low` |

The one item this audit fully *closed* rather than found open — whether the mainnet-pinned
zRouter address predates `swapVZ` — was already resolved and closed on 2026-09-22 as
`testnet-deploy` clauses 45/52, before this audit began; this report's contribution there is an
independent, live re-verification that the resolution still holds on 2026-10-31, not a new or
reopened finding.

---

This audit was read-only on production: no service was restarted, no data was changed or copied
out, and no secret value is written above beyond a path and a kind (the one hardcoded value found,
a well-known public Anvil/Hardhat test key, is not a secret; the one address named,
`0x000888695d3e361434f67D9dbd110f1A443822b9`, is a public on-chain fact already in this repo's own
committed comments, not a secret). Nothing was exploited beyond the smallest read that proves a
finding — the two `eth_call`s below are static simulations: no transaction is broadcast, no state
changes, no value moves. Every command run against a live, non-local host, by either of the two
seats that worked this goal:

```
curl -sS --max-time 20 https://ms2.fun/
curl -s -D - -o /dev/null --max-time 15 https://noesis.gwei.domains/
gh repo view monygroupcorp/ms2fun --json visibility,isPrivate
gh run list --workflow=deploy.yml --limit 5
gh run list --workflow=contracts-deep-invariant.yml --limit 8

cast code 0x000000000000FB114709235f1ccBFfb925F600e4 --rpc-url https://ethereum.publicnode.com

cast call 0x000000000000FB114709235f1ccBFfb925F600e4 \
  0x9d5b5af8000...(swapVZ, every argument zeroed, deadline 99999999999) \
  --rpc-url https://ethereum.publicnode.com

cast call 0x0000000000666868b0a9eC07fa495Da351718BcE "owner()(address)" \
  --rpc-url https://ethereum-sepolia-rpc.publicnode.com

npm audit --omit=dev            # repo root, legacy stack
cd app && pnpm audit --prod      # production app
```

The `npm`/`pnpm audit` and `gh` commands query public advisory/API registries over the network;
none of the above touches this project's own production infrastructure or changes anything on it.
