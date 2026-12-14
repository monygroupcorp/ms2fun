# Publishing the noesis IPFS distribution

The app ships from one source tree to two places:

|                  | ms2.fun                               | noesis.gwei.domains                                        |
| ---------------- | ------------------------------------- | ---------------------------------------------------------- |
| build            | `pnpm build` → `app/dist/`            | `pnpm build:ipfs` → `app/dist/ipfs/` + `app/dist/ipfs.car` |
| asset URLs       | root-anchored (`base: '/'`)           | document-relative (`base: './'`)                           |
| routing          | history (`/collections`)              | hash (`#/collections`)                                     |
| service worker   | on                                    | off                                                        |
| update mechanism | deploy replaces bytes at a stable URL | publish a new CID, then repoint the record                 |

The two targets diverge in exactly three places — `app/vite.config.ts` (base, output dir, service
worker), `app/src/App.tsx` (routing mode), and this directory. Everything else is one build.

## Why hash routing on the pin

A `.gwei` name is an on-chain registry entry, not DNS. The site pointer is an ENSIP-7 `contenthash`
record, and `<name>.gwei.domains` is a gateway that reads that record from chain and reverse-proxies
the referenced CID from public IPFS gateways, serving it at the subdomain root.

Nothing in that path promises an SPA fallback, and a plain IPFS gateway certainly has none: it
serves the files that exist under the CID and answers anything else with its own 404. A history-mode
deep link (`/collections`) is therefore a path that does not exist in the pinned directory. Hash
routing puts the whole route in the fragment, which is never sent to any server, so every deep link
resolves to the one document that is actually pinned. The same reasoning is why `base` is `'./'` —
under a path-prefixed gateway URL (`/ipfs/<cid>/…`) a root-anchored asset URL leaves the pin
entirely. `scripts/ipfs-dist/smoke.ts` asserts both against the emitted bytes on every ipfs build.

## Share cards never render on this pin, by design — and that is fine

A per-drop share card needs a server to answer a scraper's request
for `/:chainId/:slug` with that drop's own tags. The pin cannot grow one: the whole reason for hash
routing above is that a fragment never reaches a server, so a path a scraper can card does not
exist here, whatever gets built to serve one somewhere else. This is not a gap to close later — a
content-addressed pin answers at a fixed CID, under whichever gateway fronts it that day, and
neither end of that is a place to put a render step.

Out of scope, not unsolved: a drop shared from THIS build never hands out a link to this build.
`src/lib/share/shareUrl.ts`'s `canonicalShareUrl` builds every share link from
`VITE_PUBLIC_ORIGIN` (ms2.fun) joined to the route's own path — never `window.location.href`, which
on a page loaded from here would be a `noesis.gwei.domains/#/...` url no scraper can read either.
The card itself is `app/functions/[[path]].ts`, a Cloudflare Pages Function that answers that path
on ms2.fun once ms2.fun is deployed there. Not yet done: ms2.fun still publishes the has-moved
page in `publish/ms2fun/` via `.github/workflows/deploy.yml` to GitHub Pages, which has no
Functions runtime. Until the move, that page forwards a drop link's path into this build's hash
route (`ms2.fun/1/cheeseworld` lands on `noesis.gwei.domains/#/1/cheeseworld`), so a shared link
reaches the drop even though its preview is still the site-wide card.

Verified locally (`pnpm build && pnpm pages:dev`, `wrangler` 4.171.0, 2026-12-14) against the
live chains: `/1/cheeseworld` and `/1/cheeseworld/edition/1` (mainnet) and `/11155111/shrimpsters`
(Sepolia) each card their own title and art at `summary_large_image`, and
`pnpm exec tsx scripts/check-share-card.ts --live <url>` says so for any one shared link against
any running host; an unresolvable slug and every ordinary route still fall through to the shell.

The fallback question that verification first raised is answered, and the build changed for it:
Cloudflare Pages refuses a `/* /index.html 200` rule in `_redirects` as an infinite loop and
ignores it, and a top-level `404.html` switches off the automatic shell fallback so every deep
link answers 404. The web build therefore emits neither any more (the IPFS build never needed
either: hash routing is its fallback), and `check-share-card.ts` A6 asserts the absence. With
that shape every route — `/collections`, a drop, an edition — answers the shell under a 200 to a
browser, and the Function answers a crawler.

The cutover itself is operator work, not a build's, and it has three parts: (1) a Cloudflare
Pages project connected to this repository, root `app`, build `pnpm build`, output `dist`, with
no secret or account value committed here — the same posture `services/art/wrangler.toml`
documents; (2) `ms2.fun` added to that project as a custom domain, which is a DNS record at the
registrar that holds the zone, not anything in this repository; (3) `.github/workflows/deploy.yml`
retired, since GitHub Pages stops being what the name serves. After it, the `--live` probe above
against `https://ms2.fun/1/cheeseworld` is the proof.

## One command per chain

Steps 1 and 2 below are one command, and the check after step 3 is another. The chain is named by
the command, never inferred from the shell:

```
cd app
export VITE_ART_SERVICE=https://<your-art-service>
export PINATA_JWT=…   # in your shell only; omit it to build and record without pinning
pnpm release:sepolia  # or: pnpm release:mainnet
```

It refuses a `VITE_CHAIN_ID` other than the chain it was named for (11155111 or 1), a dirty tree,
and a HEAD that is not `origin/main`; runs `publish:preflight --probe` and `build:ipfs`; copies the CAR to
`releases/noesis_v<N>.car` beside a `noesis_v<N>.json` record (commit, CID, art service, CAR
sha256, chain id); and with `PINATA_JWT` set pins the CAR to Pinata under the same name, failing unless Pinata
reports the CAR's root. `releases/` is git-ignored: the record is the operator's, the pin is the
copy that matters.

Then point both names at the printed CID:

```
export MAINNET_RPC_URL=…              # an Ethereum mainnet RPC endpoint
export NOESIS_NAMES_ACCOUNT=<name>    # a Foundry keystore account (`cast wallet list`) that owns both names
pnpm release:point <cid>              # simulates against mainnet; signs nothing
pnpm release:point <cid> --broadcast  # one password prompt, one transaction per name
```

noesis.gwei and noesis.wei are NameNFT tokens on Ethereum mainnet, and each contract holds its own
records. `setContenthash` accepts only the name's owner (no operator or delegate path), so the
keystore account must be the account that owns the names, imported once with
`cast wallet import <name> --interactive`. The command runs `contracts/script/PointNoesisNames.s.sol`,
which refuses a CID that is not CIDv1 dag-pb, a signer that does not own both names and an expired
name, all before anything is sent. After `--broadcast` it reads both records from the chain and
fails unless they equal the new contenthash. It is two transactions rather than one: a single transaction would need the owner
account delegated to a pointing contract with EIP-7702, replacing any delegation its wallet already
uses, while two plain calls need nothing deployed.

Then:

```
pnpm release:verify <cid> sepolia     # or: pnpm release:verify <cid> mainnet
```

It polls noesis.gwei.domains and noesis.wei.domains until both serve `<cid>`, then fails unless the
served `index.html` equals the local build, the scripts it loads bake the named chain's
`VITE_CHAIN_ID` and that chain's master registry (read from `src/config/<chain>-deployment.json`),
and a gateway other than the names' and the pinning host's retrieves the CID.

### Mainnet differences

- **It refuses to build until the chain has a record.** `build:ipfs` runs `assert-chain-set.ts`,
  which refuses a `src/config/mainnet-deployment.json` that still carries zero addresses or the
  epoch `generatedAt`. That file is written on launch day by `scripts/dev-chain/sepolia-config.ts
--chain mainnet` (`docs/MAINNET-DEPLOY-RUNBOOK.md` §4), so a mainnet site cannot be pinned before
  the protocol it points at exists.
- **The names serve one chain at a time.** `release:point` repoints noesis.gwei and noesis.wei
  together. Pointing them at a mainnet CID takes the Sepolia site off those names; the Sepolia CID
  stays pinned and reachable at any gateway as `/ipfs/<cid>/`.
- **The release numbers are shared.** Both chains count `noesis_v<N>` in one sequence, so a mainnet
  release never reuses a Sepolia number; the record's `chainId` says which chain a release is for.
- **The art service's upload worker is per chain.** Its `UPLOAD_CHAIN_ID`, `UPLOAD_RPC_URL` and
  `UPLOAD_REGISTRY` name one chain (`docs/SEPOLIA-DEPLOY-RUNBOOK.md` §7.1.2); a mainnet bundle that
  offers uploads needs a worker configured for chain 1.

## Steps

### 1. Build and package

```
cd app
export VITE_CHAIN_ID=<chain>  VITE_ART_SERVICE=https://<your-art-service>
pnpm publish:preflight --probe        # refuses a build that would ship art delivery off
pnpm build:ipfs
```

**`VITE_ART_SERVICE` is part of the build, not of the running site**, and forgetting it is a silent
downgrade rather than an error — which is why the preflight above refuses it rather than leaving
this paragraph to be remembered. `--probe` goes further and asks the origin itself, because a
hostname whose DNS resolves but whose worker route was never bound answers every request with the
provider's own 404 and looks entirely healthy. Vite inlines the value, so a bundle built without it has no art
service at all: every card fetches its metadata and then its full-size art from a public IPFS gateway
on each visitor's own metered IP, which is the grey-grid first impression `services/art/` exists to
remove. Nothing breaks, nothing warns, and the only symptom is that the site is slow for strangers.

**`VITE_ART_HOST` is baked in the same way.** It names the art host the wizard's **Upload art**
option talks to, and `app/.env.production` sets it, so a release offers uploads unless the shell
clears it (`VITE_ART_HOST=`). The worker behind it must already accept uploads — see
`docs/SEPOLIA-DEPLOY-RUNBOOK.md` §7.1.2 and `services/art/README.md`.

Three consequences of it being baked in, all of which follow from the pin being immutable:

- **The service URL is published permanently.** It is in the pinned CID, which is public and cannot be
  edited. That is fine — it is a hostname a browser would reveal anyway — but it is not revocable.
- **Changing or retiring the service is a rebuild.** New value → new bundle → new CID → re-pin →
  update the gwei record. There is no way to re-point a build that is already pinned.
- **An old CID keeps pointing at it forever.** Anyone holding a superseded link keeps addressing that
  hostname. This is survivable by design and not by luck: the app treats a service that is down, over
  budget or switched off exactly as it treats a cooling gateway — it cools it and falls back to the
  public roster — so a retired service makes an old pin slower, never broken.

It also qualifies the determinism below: the CID is a function of the commit **and of this variable**.
Two builds at one commit with different values are two different releases. Record the value you used
beside the CID.

This runs the ipfs-target vite build, then the path-prefix smoke, then the packer. It prints:

```
ipfs-dist: packed <n> files (<bytes> bytes) from …/app/dist/ipfs
ipfs-dist: car    …/app/dist/ipfs.car (<bytes> bytes, <n> blocks)
ipfs-dist: root   bafy…
```

`root` is the release CID. It is a function of the commit and of the build variables above: run the
build twice from a clean checkout at the same commit with the same `VITE_ART_SERVICE` and both the
CID and the CAR bytes are identical (`pack.test.ts` pins the packing half of that; the vite half is
the standard content-hashed output plus the commit stamp).
Record the CID next to the commit — the footer of the running app shows the same short commit, so a
bug report from the pinned site names the build it was found on.

> `app/dist/` is a build directory. `pnpm build` (the ms2.fun target) empties it, including
> `dist/ipfs/` and `dist/ipfs.car`. Nothing is lost — re-run `pnpm build:ipfs` at the same commit and
> you get the same CID back.

### 2. Pin it

**Decision point — pin host. The host is Pinata**, and the project owner holds the account. Chosen
for the testnet release over the earlier plan to self-pin: standing up and operating our own node is real
work with a lead time, and it is not work the testnet should wait on. The tradeoff taken with it is
a dependency that can drop the pin or read our publishing cadence — which is why the retrievability
check below is not optional, and why revisiting self-pinning stays open for mainnet.

No credential, endpoint or account identifier belonging to the pinning account appears anywhere in
this repository, and none should.

The packer takes no endpoint and reaches no network: it produces `app/dist/ipfs.car` and a root CID,
and pinning is getting that CAR into the pinning account. A node addressed by its own kubo RPC
endpoint takes it directly:

```
# $IPFS_API is the kubo RPC endpoint of the pinning node (a parameter — never committed here).
curl -X POST -F file=@app/dist/ipfs.car "$IPFS_API/api/v0/dag/import?pin-roots=true"
```

Whichever path the CAR takes, the host reports the root it stored. **Check it equals the CID the
packer printed** — that is the cross-check that the packing parameters and the host agree, and it is
worth doing at least the first time and after any bump of `ipfs-unixfs-importer`.

Confirm the pin and that the content is retrievable before touching the chain:

```
curl -s "$IPFS_API/api/v0/pin/ls?arg=<cid>"   # or the host's own pin listing
curl -sI "https://ipfs.io/ipfs/<cid>/"        # an INDEPENDENT public gateway can fetch it
```

A CID nobody else can retrieve makes a dead site the moment the record points at it, so do not skip
the second check: the gwei gateway proxies from public gateways, which have to be able to find the
content from wherever it is pinned. The pinning host's own gateway answering is not that check.

### 3. Point the name at it

**This is the name owner's transaction, like every broadcast.** It is signed by the address that
holds the name — no key, endpoint or account belonging to it appears anywhere in this repository.
For noesis.gwei and noesis.wei together, `pnpm release:point` (see "Sepolia: one command") does this
from a keystore account. By hand, one name at a time:

1. Open the gwei.domains dapp and select the name.
2. **Set Website** → paste the CID from step 1.
3. Sign. The dapp writes the ENSIP-7 `contenthash` record.
4. Load `https://noesis.gwei.domains/`, confirm the footer shows the commit you just built, and walk
   one deep link (`https://noesis.gwei.domains/#/collections`).

**Decision point — CID vs IPNS.** This runbook repoints the `contenthash` record per release, which
is the chosen approach: one transaction per publish, and the record always names the exact bytes being
served. The alternative is to set the record to an IPNS name once and republish the IPNS pointer per
release — no further transactions, at the cost of an extra indirection whose resolution can lag or
fail, and a record that no longer tells you what is being served. Not chosen; noted because it is
the standard answer to "must the owner sign every release".

### 4. Skew

Hot patches go to ms2.fun first; the pin is repointed on the owner's cadence, so the pinned build can lag.
That is expected, not a defect — which is why both builds stamp their commit into the footer and the
console. When triaging a report from noesis.gwei.domains, read the stamp before reproducing.

## What is not covered here

- **CI.** `pnpm build:ipfs` is not in `app-ci.yml`; the ipfs target is exercised locally and by the
  routing matrix in `src/ipfs-routing.test.tsx`, which does run in CI. Adding the ipfs build to the
  workflow is a follow-on.
- **Standing up a pinning node.** Not a step while the host is Pinata; it returns if self-pinning
  does.
- **Announcement copy.** The announcement points people at noesis.gwei.domains as the bug-hunting
  surface; that copy is not this tooling's concern.
- **Moving ms2.fun to a host with a Functions runtime.** See "Share cards never render on this
  pin, by design" above — `app/functions/[[path]].ts` is built and verified against the live
  chains, the web build has the Pages fallback shape, and ms2.fun still publishes the has-moved
  page it has since 2026-09-29. The three cutover steps listed there are the operator's.
