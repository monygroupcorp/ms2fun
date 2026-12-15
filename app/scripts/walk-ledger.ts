/**
 * Which contract writes did the app actually send? Read back from a send ledger, against the walk.
 *
 *   WALK_LEDGER=/abs/ledger.jsonl pnpm test:e2e     # the @fork specs record every page-side send
 *   pnpm walk:ledger /abs/ledger.jsonl [--json]     # this: decode it and compare with the walk
 *
 * `tools/validate-walk.mjs` proves every write the app can send is NAMED by a walk step. It cannot
 * say whether any of them was ever sent, and says so. This closes that half mechanically for the
 * part a browser can drive: the e2e wallet fixture records each `eth_sendTransaction` that leaves the
 * page, and this decodes each one's selector back to the `abi.fn` key the walk uses, then asks the
 * fork whether it was mined successfully. A write counts as walked only when a mined, successful
 * transaction carried it; a send that reverted or never got a hash is reported, not counted. The
 * fixture records each receipt's status as it is mined, so a spec that later reverts the fork to a
 * snapshot does not erase its own walk; only a ledger without that field is checked against the fork.
 *
 * A selector two ABIs share (`setStyle` on an ERC-1155 and on an ERC-404 instance, `flushTargetFees`
 * as the collection page and as the vault page name it) cannot be told apart from calldata alone.
 * Such a send is narrowed first by the page that sent it — a key counts only where one of its walk
 * steps' routes matches that page — and then by its target: the registry names the factory that made
 * the instance, and the factory names the instance ABI. A send that still cannot be narrowed to one
 * key is credited to none and listed as ambiguous — it states the overlap rather than counting a
 * write nobody can show was sent.
 *
 * The manifest's `outOfWalk` calls are listed as excused, with nothing decoded for them: they are
 * the /exec404 trade against a mainnet contract no fork deploy carries, and their ABI module reads
 * the Vite environment, which a Node script does not have.
 *
 * Reads the fork named by `ANVIL_PORT` (`:8545` unset), the same one the specs wrote to.
 */
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  createPublicClient,
  erc20Abi,
  http,
  toFunctionSelector,
  type Abi,
  type Address,
  type Hash,
} from 'viem'
import * as generated from '../src/generated/contracts'
import { lpVaultAbi } from '../src/lib/vaults/lpVaultAbi'
import { communityPayoutAbi } from '../src/lib/vaults/communityPayoutAbi'
import { benefactorPositionAbi } from '../src/lib/vaults/benefactorPositionAbi'
import { vaultSweepAbi } from '../src/lib/vaults/vaultSweepAbi'
import { anvilRpcUrl } from './dev-chain/anvil-port'
// @ts-expect-error -- plain ESM tool module, no declarations
import { writeSurface } from '../../tools/lib/walk-surface.mjs'

type Send = {
  test: string
  to: string | null
  selector: string
  hash: string | null
  /** Path of the page that sent it. */
  page?: string
  /** Receipt status as the fixture saw it at send time; absent in a ledger written before it did. */
  status?: 'success' | 'reverted' | null
  error: string | null
}
type Write = { key: string; abi: string; fn: string }

const REPO = resolve(fileURLToPath(import.meta.url), '../../..')

const abis: Record<string, Abi> = {
  ...(generated as unknown as Record<string, Abi>),
  erc20Abi,
  lpVaultAbi: lpVaultAbi as Abi,
  communityPayoutAbi: communityPayoutAbi as Abi,
  benefactorPositionAbi: benefactorPositionAbi as Abi,
  vaultSweepAbi: vaultSweepAbi as Abi,
}

/** The instance ABI each deployed factory makes. */
const INSTANCE_ABI_OF: Record<string, string> = {
  ERC404Factory: 'erc404BondingInstanceAbi',
  ERC1155Factory: 'erc1155InstanceAbi',
  ERC721AuctionFactory: 'erc721AuctionInstanceAbi',
}

async function main(): Promise<void> {
  const args = process.argv.slice(2)
  const file = args.find((a) => !a.startsWith('--'))
  if (!file) throw new Error('usage: walk-ledger <ledger.jsonl> [--json]')

  const surface = (writeSurface(REPO) as { writes: Map<string, Write> }).writes
  const manifest = JSON.parse(readFileSync(resolve(REPO, 'data/walk/manifest.json'), 'utf8')) as {
    outOfWalk: Array<{ call: string }>
    acts: Array<{ steps: Array<{ route: string; calls: string[] }> }>
  }
  /** key -> the routes of the steps that walk it: a path pattern, and how many literal segments
   *  it has, which is how specific it is. */
  const routesOf = new Map<string, Array<{ pattern: RegExp; literal: number }>>()
  for (const step of manifest.acts.flatMap((a) => a.steps)) {
    const pattern = new RegExp(
      `^${step.route === '*' ? '.*' : step.route.replace(/:[A-Za-z]+/g, '[^/]+')}$`,
    )
    const literal = step.route.split('/').filter((seg) => seg && !seg.startsWith(':')).length
    for (const call of step.calls) {
      routesOf.set(call, [...(routesOf.get(call) ?? []), { pattern, literal }])
    }
  }
  const excused = new Set(manifest.outOfWalk.map((o) => o.call))
  const writes = new Map([...surface].filter(([k]) => !excused.has(k)))
  const bySelector = new Map<string, string[]>()
  const noAbi: string[] = []
  for (const w of writes.values()) {
    const entries = (abis[w.abi] ?? []).filter(
      (e) => e.type === 'function' && e.name === w.fn,
    ) as Parameters<typeof toFunctionSelector>[0][]
    if (!entries.length) noAbi.push(w.key)
    for (const e of entries) {
      const sel = toFunctionSelector(e)
      bySelector.set(sel, [...(bySelector.get(sel) ?? []), w.key])
    }
  }

  const sends = readFileSync(file, 'utf8')
    .split('\n')
    .filter(Boolean)
    .map((l) => JSON.parse(l) as Send)
  const client = createPublicClient({ transport: http(anvilRpcUrl()) })
  const deployed = (
    JSON.parse(readFileSync(resolve(REPO, 'app/src/config/local-deployment.json'), 'utf8')) as {
      contracts: Record<string, Address>
    }
  ).contracts
  const abiOfFactory = new Map(
    Object.entries(INSTANCE_ABI_OF)
      .filter(([name]) => deployed[name])
      .map(([name, abi]) => [deployed[name]!.toLowerCase(), abi]),
  )
  /** Narrow a shared selector to the one key whose ABI the target instance was made with. */
  async function narrow(keys: string[], to: string | null, page?: string): Promise<string[]> {
    if (keys.length < 2) return keys
    if (page) {
      // The most specific route that matches wins: `/vault/:address` over `/:chainId/:slug`,
      // which matches any two-segment path, the vault page's included.
      const best = new Map<string, number>()
      for (const k of keys) {
        const hits = (routesOf.get(k) ?? []).filter((r) => r.pattern.test(page))
        if (hits.length) best.set(k, Math.max(...hits.map((r) => r.literal)))
      }
      const top = Math.max(-1, ...best.values())
      const onPage = keys.filter((k) => best.get(k) === top)
      if (onPage.length === 1) return onPage
      if (onPage.length > 1) keys = onPage
    }
    if (!to) return []
    const info = await client
      .readContract({
        address: deployed.MasterRegistryV1!,
        abi: generated.masterRegistryV1Abi,
        functionName: 'getInstanceInfo',
        args: [to as Address],
      })
      .catch(() => null)
    const abi = info && abiOfFactory.get(info.factory.toLowerCase())
    const hit = abi ? keys.filter((k) => k.startsWith(`${abi}.`)) : []
    return hit.length === 1 ? hit : []
  }

  const walked = new Map<string, Set<string>>()
  const failed: Array<Send & { why: string }> = []
  const unmatched: Send[] = []
  const ambiguous = new Set<string>()
  for (const s of sends) {
    const keys = bySelector.get(s.selector.toLowerCase())
    if (!keys) {
      unmatched.push(s)
      continue
    }
    if (!s.hash) {
      failed.push({ ...s, why: s.error ?? 'no hash' })
      continue
    }
    const status =
      s.status ??
      (await client
        .getTransactionReceipt({ hash: s.hash as Hash })
        .then((r) => r.status)
        .catch(() => null))
    if (status !== 'success') {
      failed.push({ ...s, why: status ?? 'no receipt on this fork' })
      continue
    }
    const credited = await narrow(keys, s.to, s.page)
    if (!credited.length) ambiguous.add(`${keys.join(' | ')} -> ${s.to}`)
    for (const k of credited) walked.set(k, (walked.get(k) ?? new Set()).add(s.test))
  }

  const unwalked = [...writes.keys()].filter((k) => !walked.has(k)).sort()
  if (args.includes('--json')) {
    const out = {
      surface: writes.size,
      excused: [...excused],
      walked: Object.fromEntries([...walked].map(([k, t]) => [k, [...t]])),
      unwalked,
      failed,
      unmatched,
      ambiguous: [...ambiguous],
      noAbi,
    }
    console.log(JSON.stringify(out, null, 2))
    return
  }
  for (const [k, tests] of [...walked].sort()) console.log(`WALKED   ${k}  (${tests.size} test(s))`)
  for (const k of unwalked) console.log(`UNWALKED ${k}`)
  for (const f of failed) console.log(`FAILED   ${f.selector} -> ${f.to}: ${f.why}  [${f.test}]`)
  for (const u of unmatched) console.log(`UNMATCHED ${u.selector} -> ${u.to}  [${u.test}]`)
  for (const a of ambiguous) console.log(`AMBIGUOUS ${a}`)
  for (const k of noAbi) console.log(`NO-ABI   ${k}`)
  console.log(
    `\n${sends.length} send(s) · ${walked.size} of ${writes.size} contract writes walked through the app · ${unwalked.length} unwalked · ${excused.size} excused · ${failed.length} failed send(s)`,
  )
}

main().catch((e) => {
  console.error(e instanceof Error ? e.message : e)
  process.exit(1)
})
