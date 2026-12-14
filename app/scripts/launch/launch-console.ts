/**
 * The mainnet launch console (`docs/MAINNET-DEPLOY-RUNBOOK.md` §4), as one re-enterable command.
 *
 *   pnpm launch                     # live mainnet, signing from the `noesis-deployer` keystore
 *   pnpm launch --fork [--port n]   # the same console against a local mainnet fork; nothing signed
 *
 * It keeps no progress of its own. Every time it opens, and after every stage, it reads where the
 * launch stands from the chain: whether the deploy's contracts have code, whether the Timelock
 * exists, which governed batches are unproposed, waiting, ready or executed, who owns the
 * registries, whether the tithe is wired, and what the two names point at. Quit at any prompt (or
 * Ctrl-C) and run it again: it opens on the next stage that is not done.
 *
 * Every stage that sends anything does it the same way: it says what will happen and what cannot be
 * taken back, prints the read-only checks, simulates, and asks before it signs. The broadcast itself
 * is the runbook's own command (`forge script ... --account`), so the keystore asks for its password
 * in this terminal and no key passes through this process. While a broadcast runs, the console
 * prints the sender's progress from the chain; afterwards it reads the result back before it calls
 * the stage done.
 *
 * The Safe cannot be signed from a terminal. For a governed step the console prints the exact
 * transaction to create in the Safe app (and writes it as a Transaction Builder file), then reads the
 * Timelock's operation state: not proposed, waiting with a countdown, ready, or executed. A ready
 * operation can be executed by anyone, and the console offers to do it from the deployer.
 *
 * `--fork` runs everything against an anvil fork of mainnet with `--auto-impersonate`: forge sends
 * `--unlocked`, the Safe's proposals are sent as the Safe, and the Timelock delay can be warped. The
 * record is written under `contracts/deployments/fork-launch-console/` and removed when the console
 * exits, never to the live record's path.
 * The two stages that publish (the app record and the site) do nothing on a fork.
 *
 * Options: `--account <name>` (default `noesis-deployer`), `--port <n>` (fork, default 8548),
 * `--fork-block <n>`. Reads MAINNET_RPC_URL from the environment or the repo-root .env, and never
 * prints it.
 */
import { spawn, execFileSync, type ChildProcess } from 'node:child_process'
import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs'
import { dirname, relative, resolve } from 'node:path'
import { createInterface } from 'node:readline/promises'
import { fileURLToPath } from 'node:url'
import {
  createPublicClient,
  createTestClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  encodeFunctionData,
  formatEther,
  formatGwei,
  http,
  keccak256,
  parseAbi,
  type Address,
  type Hex,
} from 'viem'
import { contenthashFor } from '../ipfs-dist/release-point'

// ───────────────────────────── setup ─────────────────────────────

const here = dirname(fileURLToPath(import.meta.url))
const appDir = resolve(here, '../..')
const repoRoot = resolve(appDir, '..')
const contractsDir = resolve(repoRoot, 'contracts')

function option(name: string): string | undefined {
  const i = process.argv.indexOf(`--${name}`)
  return i === -1 ? undefined : process.argv[i + 1]
}
const flag = (name: string): boolean => process.argv.includes(`--${name}`)

const FORK = flag('fork')
const ACCOUNT = option('account') ?? 'noesis-deployer'
const PORT = Number(option('port') ?? 8548)
const FORK_BLOCK = option('fork-block')

const LIVE_RECORD = resolve(contractsDir, 'deployments/mainnet.json')
const FORK_DIR = resolve(contractsDir, 'cache/launch-console-fork')
// Under `deployments/`, the one directory forge lets a script read, so the validator can read it too.
const FORK_RECORD_DIR = resolve(contractsDir, 'deployments/fork-launch-console')
const RECORD = FORK ? resolve(FORK_RECORD_DIR, 'mainnet.json') : LIVE_RECORD
const STATE = FORK
  ? resolve(FORK_RECORD_DIR, 'launch.json')
  : resolve(contractsDir, 'deployments/mainnet-launch.json')
const BROADCAST_DIR = FORK ? resolve(FORK_DIR, 'broadcast') : resolve(contractsDir, 'broadcast')
const SAFE_TX_DIR = resolve(
  contractsDir,
  FORK ? 'cache/launch-console-fork' : 'cache/launch-console',
)
const APP_CONFIG = resolve(appDir, 'src/config/mainnet-deployment.json')
const RELEASES_DIR = resolve(appDir, 'releases')

const MAINNET_TIMELOCK_DELAY = 86_400n
/** ERC-7821 single-batch execution mode, the one Solady's Timelock proposes and executes. */
const BATCH_MODE = `0x01${'00'.repeat(31)}` as Hex
/** Above this the console asks twice: the runbook says not to broadcast into a spike. */
const GAS_PRICE_CAUTION = 3_000_000_000n

if (!process.env.MAINNET_RPC_URL && existsSync(resolve(repoRoot, '.env'))) {
  for (const line of readFileSync(resolve(repoRoot, '.env'), 'utf8').split('\n')) {
    const m = /^\s*MAINNET_RPC_URL\s*=\s*"?([^"\s]+)"?\s*$/.exec(line)
    if (m) process.env.MAINNET_RPC_URL = m[1]
  }
}
const UPSTREAM = process.env.MAINNET_RPC_URL ?? ''
const RPC = FORK ? `http://127.0.0.1:${PORT}` : UPSTREAM

const chain = defineChain({
  id: 1,
  name: FORK ? 'mainnet fork' : 'Ethereum',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [RPC] } },
})
const client = createPublicClient({ chain, transport: http(RPC) })
const testClient = createTestClient({ mode: 'anvil', chain, transport: http(RPC) })
const walletClient = createWalletClient({ chain, transport: http(RPC) })

/** Forge's environment: the mainnet Timelock delay whatever `contracts/.env` says, and fork logs kept apart. */
const forgeEnv: NodeJS.ProcessEnv = {
  ...process.env,
  TIMELOCK_MIN_DELAY: MAINNET_TIMELOCK_DELAY.toString(),
  FOUNDRY_BROADCAST: BROADCAST_DIR,
  ...(FORK ? { FOUNDRY_NO_STORAGE_CACHING: 'true' } : {}),
}

function solidity(path: string, pattern: RegExp, what: string): string {
  const m = pattern.exec(readFileSync(resolve(contractsDir, path), 'utf8'))
  if (!m?.[1]) throw new Error(`could not read ${what} out of contracts/${path}`)
  return m[1]
}

const DEPLOYER = solidity(
  'script/SepoliaSalts.sol',
  /address internal constant DEPLOYER = (0x[0-9a-fA-F]{40});/,
  'the deployer',
) as Address
const SAFE = solidity(
  'script/DeployMainnet.s.sol',
  /cfg\.safe = (0x[0-9a-fA-F]{40});/,
  'the governance Safe',
) as Address
const REGISTRY_ADDRESSES = [
  ...readFileSync(resolve(contractsDir, 'script/SepoliaSalts.sol'), 'utf8').matchAll(
    /=> (0x[0-9a-fA-F]{40})/g,
  ),
].map((m) => m[1] as Address)
const NAMES = [
  { name: 'noesis.gwei', prefix: 'GWEI' },
  { name: 'noesis.wei', prefix: 'WEI' },
].map((n) => ({
  name: n.name,
  contract: solidity(
    'script/PointNoesisNames.s.sol',
    new RegExp(`${n.prefix}_NAMES = INameNFT\\((0x[0-9a-fA-F]{40})\\)`),
    `${n.name}'s contract`,
  ) as Address,
  tokenId: BigInt(
    solidity(
      'script/PointNoesisNames.s.sol',
      new RegExp(`${n.prefix}_TOKEN_ID = (0x[0-9a-fA-F]{64})`),
      `${n.name}'s token id`,
    ),
  ),
}))

// ───────────────────────────── ABIs ─────────────────────────────

const timelockAbi = parseAbi([
  'function propose(bytes32 mode, bytes executionData, uint256 delay) returns (bytes32 id)',
  'function execute(bytes32 mode, bytes executionData) payable',
  'function minDelay() view returns (uint256)',
  'function operationState(bytes32 id) view returns (uint8)',
  'function readyTimestamp(bytes32 id) view returns (uint256)',
])
const ownableAbi = parseAbi([
  'function owner() view returns (address)',
  'function ownershipHandoverExpiresAt(address) view returns (uint256)',
])
const moduleAbi = parseAbi(['function alignmentHookFactory() view returns (address)'])
const namesAbi = parseAbi(['function contenthash(uint256 tokenId) view returns (bytes)'])
const v3PoolAbi = parseAbi([
  'function liquidity() view returns (uint128)',
  'function slot0() view returns (uint160, int24, uint16, uint16, uint16, uint8, bool)',
  'function observe(uint32[] secondsAgos) view returns (int56[], uint160[])',
])

// ───────────────────────────── printing and asking ─────────────────────────────

const RULE = '─'.repeat(72)
const say = (s = '') => console.log(s)
const ok = (s: string) => console.log(`  ✓ ${s}`)
const warn = (s: string) => console.log(`  ! ${s}`)
const bad = (s: string) => console.log(`  ✗ ${s}`)

function heading(title: string, what: string[]): void {
  say(`\n${RULE}\n${title}\n${RULE}`)
  for (const line of what) say(`  ${line}`)
  say()
}

/** One question at a time, on a fresh interface, so a child's password prompt owns stdin in between. */
async function ask(question: string): Promise<string> {
  const rl = createInterface({ input: process.stdin, output: process.stdout })
  try {
    return (await rl.question(question)).trim()
  } finally {
    rl.close()
  }
}
const yes = async (q: string) => /^y(es)?$/i.test(await ask(`${q} [y/N] `))

/** For what cannot be taken back: the operator types the word, not just y. */
async function confirmWord(word: string, what: string): Promise<boolean> {
  say(`\n  ${what}`)
  return (await ask(`  type "${word}" to go ahead, anything else to stop: `)) === word
}

const tx = (hash: string) => (FORK ? hash : `https://etherscan.io/tx/${hash}`)
const addr = (a: string) => (FORK ? a : `https://etherscan.io/address/${a}`)

function duration(seconds: bigint): string {
  const s = Number(seconds < 0n ? 0n : seconds)
  const h = Math.floor(s / 3600)
  const m = Math.floor((s % 3600) / 60)
  return h > 0 ? `${h}h ${m}m` : `${m}m ${s % 60}s`
}

// ───────────────────────────── running things ─────────────────────────────

/** Runs a command in this terminal (a keystore prompt reaches the operator); resolves to its exit code. */
function run(
  cmd: string,
  args: string[],
  opts: { cwd?: string; env?: NodeJS.ProcessEnv; show?: string } = {},
): Promise<number> {
  say(`\n  ▶ ${opts.show ?? `${cmd} ${args.join(' ')}`}\n`)
  return new Promise((done) => {
    const child = spawn(cmd, args, {
      cwd: opts.cwd ?? contractsDir,
      env: opts.env ?? forgeEnv,
      stdio: 'inherit',
    })
    child.on('close', (code) => done(code ?? 1))
  })
}

/** How forge signs as the deployer: the keystore live, impersonation on the fork. */
function signer(): string[] {
  return FORK ? ['--unlocked', '--sender', DEPLOYER] : ['--account', ACCOUNT, '--sender', DEPLOYER]
}

function forgeScript(script: string, extra: string[], broadcast: boolean): string[] {
  return [
    'script',
    script,
    ...extra,
    '--rpc-url',
    RPC,
    ...(broadcast ? ['--broadcast', '--slow', ...signer()] : ['--sender', DEPLOYER]),
  ]
}
const showForge = (args: string[]) => `forge ${args.join(' ').replace(RPC, '$MAINNET_RPC_URL')}`

/** While a broadcast runs, print the sender's progress off the chain every `everyMs`. */
function watchSender(expected: number, everyMs = 12_000): () => void {
  let startNonce: number | undefined
  let startBalance: bigint | undefined
  const tick = async () => {
    try {
      const [nonce, balance] = await Promise.all([
        client.getTransactionCount({ address: DEPLOYER }),
        client.getBalance({ address: DEPLOYER }),
      ])
      startNonce ??= nonce
      startBalance ??= balance
      const mined = nonce - startNonce
      say(
        `  ⏱  ${mined}${expected ? ` of ${expected}` : ''} transaction(s) mined from the deployer · spent ${formatEther(startBalance - balance)} ETH · balance ${formatEther(balance)} ETH`,
      )
    } catch {
      // A missed poll is not a failure of the broadcast; the next one reports.
    }
  }
  void tick()
  const t = setInterval(() => void tick(), everyMs)
  return () => clearInterval(t)
}

interface BroadcastLog {
  transactions: { transaction?: { gas?: string } }[]
  receipts: {
    gasUsed: string
    transactionHash: string
    blockNumber: string
    contractAddress?: string | null
    status?: string
  }[]
}
function broadcastLog(script: string, dryRun = false): BroadcastLog | undefined {
  const path = resolve(
    BROADCAST_DIR,
    script,
    '1',
    ...(dryRun ? ['dry-run'] : []),
    'run-latest.json',
  )
  return existsSync(path) ? (JSON.parse(readFileSync(path, 'utf8')) as BroadcastLog) : undefined
}

function printReceipts(log: BroadcastLog | undefined, max = 6): void {
  if (!log) return
  const failed = log.receipts.filter((r) => r.status !== undefined && BigInt(r.status) !== 1n)
  const gas = log.receipts.reduce((s, r) => s + BigInt(r.gasUsed), 0n)
  ok(`${log.receipts.length} transaction(s) mined, ${gas} gas, ${failed.length} failed`)
  for (const r of log.receipts.slice(0, max)) say(`      ${tx(r.transactionHash)}`)
  if (log.receipts.length > max)
    say(`      … and ${log.receipts.length - max} more in the forge log`)
}

/**
 * A previous broadcast of `script` that did not finish sending every transaction it planned: the
 * console (or forge, or the RPC) died partway through. `forge --resume` picks up exactly where
 * that broadcast left off — the same transactions it already computed, at the same nonces, nothing
 * re-simulated — rather than this console asking forge to simulate and send a fresh batch, which
 * for a script that is not idempotent against its own partial effects (a plain `new Timelock()`,
 * or a step gated on a role the deployer no longer holds once an earlier step already moved it)
 * would either duplicate what already landed or fail outright.
 */
function interruptedBroadcast(script: string): boolean {
  const log = broadcastLog(script)
  return !!log && log.receipts.length < log.transactions.length
}

// ───────────────────────────── what the chain says ─────────────────────────────

interface DeployRecord {
  contracts: Record<string, Address>
  factories: Record<string, Address>
}
interface LaunchState {
  timelock?: Address
  deployBlock?: string
}

const readJson = <T>(path: string): T | undefined =>
  existsSync(path) ? (JSON.parse(readFileSync(path, 'utf8')) as T) : undefined
const record = () => readJson<DeployRecord>(RECORD)
/** An address the record must carry; a record without it is not this deploy's. */
function at(map: Record<string, Address>, key: string): Address {
  const a = map[key]
  if (!a) throw new Error(`the deploy record has no ${key}`)
  return a
}
const launchState = () => readJson<LaunchState>(STATE) ?? {}
function saveState(patch: LaunchState): void {
  mkdirSync(dirname(STATE), { recursive: true })
  writeFileSync(STATE, `${JSON.stringify({ ...launchState(), ...patch }, null, 2)}\n`)
}

const hasCode = async (a: Address) => ((await client.getCode({ address: a })) ?? '0x') !== '0x'
const nz = (a: string | undefined): a is Address => !!a && BigInt(a) !== 0n

/**
 * The deployed Timelock. Every later stage needs this address, and nothing on chain names it (it
 * is a plain `new Timelock()`, not a deterministic salt the deploy record carries), so the console
 * is the only place it is remembered — in `STATE`, written once the Timelock stage parses the
 * broadcast log. If that write is lost (the process dies between the broadcast landing and the
 * save, or the state file itself is lost) while the Timelock is in fact live on chain, trusting
 * `STATE` alone would make the console forget it and offer to deploy a second one. So a miss there
 * falls back to the DeployTimelock broadcast log itself, which forge wrote independently of this
 * process, and heals `STATE` once it finds a real, correctly-initialized Timelock there.
 */
async function timelockAddress(): Promise<Address | undefined> {
  const saved = launchState().timelock
  if (saved && (await hasCode(saved))) return saved
  const found = broadcastLog('DeployTimelock.s.sol')?.receipts.find((r) => r.contractAddress)
    ?.contractAddress as Address | undefined
  if (!found || !(await hasCode(found))) return undefined
  const delay = await client
    .readContract({ address: found, abi: timelockAbi, functionName: 'minDelay' })
    .catch(() => undefined)
  if (delay !== MAINNET_TIMELOCK_DELAY) return undefined
  saveState({ timelock: found })
  return found
}

async function ownerOf(a: Address): Promise<Address | undefined> {
  try {
    return await client.readContract({ address: a, abi: ownableAbi, functionName: 'owner' })
  } catch {
    return undefined
  }
}

/** Every address in the record holds code: the deploy landed. */
async function deployLanded(r: DeployRecord | undefined): Promise<boolean> {
  if (!r) return false
  const all = [...Object.values(r.contracts), ...Object.values(r.factories)].filter(nz)
  if (all.length === 0) return false
  for (const a of all) if (!(await hasCode(a))) return false
  return true
}

/** The seven SafeOwnableUUPS contracts the Timelock must request a handover on (phase 1). */
function handoverTargets(r: DeployRecord): Address[] {
  const c = r.contracts
  return [
    c.ProtocolTreasury,
    c.FeaturedQueueManager,
    c.QueryAggregator,
    c.GlobalMessageRegistry,
    c.ComponentRegistry,
    c.AlignmentRegistry,
    c.MasterRegistry,
  ].filter(nz)
}

const REGISTRIES = [
  'MasterRegistry',
  'ProtocolTreasury',
  'FeaturedQueueManager',
  'GlobalMessageRegistry',
  'AlignmentRegistry',
  'ComponentRegistry',
] as const

interface Batch {
  label: string
  calls: { to: Address; data: Hex }[]
}

function handoverBatch(r: DeployRecord): Batch {
  const data = encodeFunctionData({
    abi: parseAbi(['function requestOwnershipHandover()']),
    functionName: 'requestOwnershipHandover',
  })
  return {
    label: 'ownership-handover-request',
    calls: handoverTargets(r).map((to) => ({ to, data })),
  }
}

function titheBatch(r: DeployRecord): Batch {
  return {
    label: 'alignment-tithe-on',
    calls: [
      {
        to: at(r.contracts, 'ModuleUniV4Deployer'),
        data: encodeFunctionData({
          abi: parseAbi(['function setAlignmentHookFactory(address)']),
          functionName: 'setAlignmentHookFactory',
          args: [at(r.contracts, 'UniTitheHookFactory')],
        }),
      },
    ],
  }
}

function executionData(b: Batch): Hex {
  return encodeAbiParameters(
    [
      {
        type: 'tuple[]',
        components: [
          { name: 'to', type: 'address' },
          { name: 'value', type: 'uint256' },
          { name: 'data', type: 'bytes' },
        ],
      },
    ],
    [b.calls.map((c) => ({ to: c.to, value: 0n, data: c.data }))],
  )
}
/** The Timelock's id for a batch: keccak256(mode, keccak256(executionData)), as Solady computes it. */
const operationId = (b: Batch): Hex =>
  keccak256(
    encodeAbiParameters(
      [{ type: 'bytes32' }, { type: 'bytes32' }],
      [BATCH_MODE, keccak256(executionData(b))],
    ),
  )

const OP_STATES = ['not proposed', 'waiting', 'ready', 'executed'] as const
async function operation(timelock: Address, b: Batch) {
  const id = operationId(b)
  const state = Number(
    await client.readContract({
      address: timelock,
      abi: timelockAbi,
      functionName: 'operationState',
      args: [id],
    }),
  )
  const readyAt =
    state === 0
      ? 0n
      : await client.readContract({
          address: timelock,
          abi: timelockAbi,
          functionName: 'readyTimestamp',
          args: [id],
        })
  return { id, state, readyAt }
}
const now = async () => (await client.getBlock()).timestamp

// ───────────────────────────── stages ─────────────────────────────

type Status = { state: 'done' | 'next' | 'waiting' | 'blocked' | 'any time'; detail: string }

interface Stage {
  key: string
  title: string
  status: () => Promise<Status>
  run: () => Promise<void>
}

// ── 1. checks ──

async function checksRun(): Promise<void> {
  heading('CHECKS — read-only, run as often as you like', [
    'Nothing here sends anything. It is everything the runbook asks to read before a broadcast.',
  ])
  if (!FORK) {
    const commit = execFileSync('git', ['rev-parse', '--short', 'HEAD'], { cwd: repoRoot })
      .toString()
      .trim()
    const dirty = execFileSync('git', ['status', '--porcelain'], { cwd: repoRoot })
      .toString()
      .trim()
    ;(dirty ? warn : ok)(
      `commit ${commit}${dirty ? ', working tree has uncommitted changes' : ', tree clean'}`,
    )
  }
  const [block, nonce, balance, gasPrice] = await Promise.all([
    client.getBlockNumber(),
    client.getTransactionCount({ address: DEPLOYER }),
    client.getBalance({ address: DEPLOYER }),
    client.getGasPrice(),
  ])
  ok(`block ${block}`)
  ;(nonce === 0 ? ok : warn)(`deployer ${DEPLOYER} nonce ${nonce}${nonce === 0 ? ' (unused)' : ''}`)
  ok(`deployer balance ${formatEther(balance)} ETH`)
  ;(gasPrice > GAS_PRICE_CAUTION ? warn : ok)(
    `gas price ${formatGwei(gasPrice)} gwei; the deploy (~100M gas) would cost ~${formatEther(gasPrice * 100_000_000n)} ETH`,
  )
  let spent = 0
  for (const a of REGISTRY_ADDRESSES) if (await hasCode(a)) spent++
  ;(spent === 0 ? ok : warn)(
    spent === 0
      ? `all ${REGISTRY_ADDRESSES.length} registry addresses are empty`
      : `${spent} of ${REGISTRY_ADDRESSES.length} registry addresses hold code`,
  )
  if (await hasCode(SAFE)) ok(`Safe ${SAFE} has code`)
  else bad(`Safe ${SAFE} has no code`)

  say('\n  reference pools the deploy pins (spot against the 30-minute TWAP):')
  const source = readFileSync(resolve(contractsDir, 'script/DeployMainnet.s.sol'), 'utf8')
  for (const m of source.matchAll(
    /address internal constant (\w+)_REFERENCE_POOL = (0x[0-9a-fA-F]{40});/g,
  )) {
    const pool = m[2] as Address
    try {
      const [liq, slot0, obs] = await Promise.all([
        client.readContract({ address: pool, abi: v3PoolAbi, functionName: 'liquidity' }),
        client.readContract({ address: pool, abi: v3PoolAbi, functionName: 'slot0' }),
        client.readContract({
          address: pool,
          abi: v3PoolAbi,
          functionName: 'observe',
          args: [[1800, 0]],
        }),
      ])
      const [c0, c1] = obs[0]
      const twapTick = Number(((c1 ?? 0n) - (c0 ?? 0n)) / 1800n)
      const drift = (1.0001 ** (slot0[1] - twapTick) - 1) * 100
      ;(Math.abs(drift) < 2 && liq > 0n ? ok : warn)(
        `${m[1]}: liquidity ${liq}, spot ${drift >= 0 ? '+' : ''}${drift.toFixed(2)}% from its TWAP`,
      )
    } catch {
      bad(`${m[1]}: ${pool} did not answer a 30-minute observe`)
    }
  }

  if (!FORK && (await yes('\n  check that the keystore is the deployer? (asks its password)'))) {
    await run('cast', ['wallet', 'address', '--account', ACCOUNT], {
      show: `cast wallet address --account ${ACCOUNT}`,
    })
    say(`  it must print ${DEPLOYER}`)
  }
}

// ── 2. deploy ──

async function deployStatus(): Promise<Status> {
  if (await deployLanded(record()))
    return { state: 'done', detail: `deployed; record at ${relative(repoRoot, RECORD)}` }
  const nonce = await client.getTransactionCount({ address: DEPLOYER })
  if (nonce > 0)
    return {
      state: 'next',
      detail: `INTERRUPTED: the deployer has sent ${nonce} transaction(s) but the record is not all on chain`,
    }
  return { state: 'next', detail: 'nothing deployed yet' }
}

async function deployRun(): Promise<void> {
  const nonce = await client.getTransactionCount({ address: DEPLOYER })
  const interrupted = nonce > 0 && !(await deployLanded(record()))
  heading('DEPLOY — DeployMainnet from the deployer (runbook §4.2)', [
    'About 150 transactions, sent one after another (--slow), all from the deployer.',
    'It lands the six registries at their mined addresses, every factory, module and the 15 roster',
    'vaults, and pins the CULT, SPX6900, MOG and ZAMM reference prices.',
    'THIS CANNOT BE UNDONE: the salts are spent on mainnet the moment it lands.',
  ])
  if (interrupted) {
    warn(
      `the deployer has already sent ${nonce} transaction(s) and the record is not all on chain.`,
    )
    say('    forge can resume the run it was in the middle of, from its own broadcast log.')
    if (!(await confirmWord('resume', 'Resume the interrupted DeployMainnet broadcast?'))) return
    const args = [...forgeScript('script/DeployMainnet.s.sol', [], true), '--resume']
    const stop = watchSender(0)
    const code = await run('forge', args, { show: showForge(args) })
    stop()
    if (code !== 0) return bad(`forge exited ${code}; run the console again to see where it stands`)
    return deployReadBack()
  }

  await checksRun()
  if (FORK && existsSync(LIVE_RECORD))
    return bad(
      `${relative(repoRoot, LIVE_RECORD)} exists; a fork run would overwrite the live record's path`,
    )

  say('\n  First a simulation against mainnet as it is now. Nothing is signed.')
  const sim = forgeScript('script/DeployMainnet.s.sol', [], false)
  if ((await run('forge', sim, { show: showForge(sim) })) !== 0)
    return bad('the simulation failed; nothing was sent')
  if (FORK) parkForkRecord()
  const dry = broadcastLog('DeployMainnet.s.sol', true)
  const txs = dry?.transactions.length ?? 0
  const gas = dry?.transactions.reduce((s, t) => s + BigInt(t.transaction?.gas ?? '0x0'), 0n) ?? 0n
  const [gasPrice, balance] = await Promise.all([
    client.getGasPrice(),
    client.getBalance({ address: DEPLOYER }),
  ])
  say()
  ok(`simulation: ${txs} transactions, ${gas} gas limit in total`)
  ok(
    `at today's ${formatGwei(gasPrice)} gwei that is at most ${formatEther(gas * gasPrice)} ETH; the deployer holds ${formatEther(balance)} ETH`,
  )
  if (gas * gasPrice > balance)
    return bad('the deployer cannot pay for it at this gas price; fund it first')
  if (
    gasPrice > GAS_PRICE_CAUTION &&
    !(await yes(`  gas is ${formatGwei(gasPrice)} gwei, above the 3 gwei caution line. Go anyway?`))
  )
    return
  if (!FORK && !process.env.ETHERSCAN_API_KEY)
    warn(
      'ETHERSCAN_API_KEY is not set, so the contracts will not be verified now (they can be later).',
    )

  if (
    !(await confirmWord(
      'deploy',
      `Broadcast DeployMainnet to ${FORK ? 'the FORK' : 'MAINNET'} from ${DEPLOYER}?`,
    ))
  )
    return say('  stopped; nothing was sent.')
  const block = await client.getBlockNumber()
  saveState({ deployBlock: block.toString() })
  ok(`block before the broadcast: ${block} (the app's log-scan floor)`)
  const verify = !FORK && process.env.ETHERSCAN_API_KEY ? ['--verify'] : []
  const args = forgeScript('script/DeployMainnet.s.sol', verify, true)
  const stop = watchSender(txs)
  const code = await run('forge', args, { show: showForge(args) })
  stop()
  if (FORK) parkForkRecord()
  if (code !== 0)
    return bad(
      `forge exited ${code}. Run the console again: it will see what landed and offer to resume.`,
    )
  await deployReadBack()
}

/** On a fork, DeployMainnet's record is moved off the live record's path at once. */
function parkForkRecord(): void {
  if (!existsSync(LIVE_RECORD)) return
  mkdirSync(FORK_RECORD_DIR, { recursive: true })
  renameSync(LIVE_RECORD, RECORD)
}

async function deployReadBack(): Promise<void> {
  const log = broadcastLog('DeployMainnet.s.sol')
  printReceipts(log)
  const first = log?.receipts[0]?.blockNumber
  if (first) saveState({ deployBlock: BigInt(first).toString() })
  const r = record()
  if (!(await deployLanded(r)))
    return bad('the record is not all on chain yet; run the console again')
  ok(`every address in ${relative(repoRoot, RECORD)} holds code`)
  for (const name of REGISTRIES) ok(`${name} ${addr(at(r!.contracts, name))}`)
}

// ── 3. app record ──

async function recordStatus(): Promise<Status> {
  if (FORK) return { state: 'done', detail: 'publishes; skipped on a fork' }
  const r = record()
  if (!(await deployLanded(r))) return { state: 'blocked', detail: 'after the deploy' }
  const cfg = readJson<{ contracts: Record<string, string> }>(APP_CONFIG)
  const same =
    cfg?.contracts.MasterRegistryV1?.toLowerCase() ===
    at(r!.contracts, 'MasterRegistry').toLowerCase()
  return same
    ? { state: 'done', detail: 'the app config carries the deployed addresses' }
    : { state: 'next', detail: 'write the app config from the record' }
}

async function recordRun(): Promise<void> {
  const block = launchState().deployBlock
  heading('APP RECORD — the addresses the site reads (runbook §4.3)', [
    'Writes app/src/config/mainnet-deployment.json from the deploy record, refusing any address',
    'without code on mainnet, then checks the app bindings match the contracts. Signs nothing.',
    `Log-scan floor: block ${block ?? '(unknown: the config keeps 0, correct but slow)'}.`,
  ])
  const cfgArgs = [
    'exec',
    'tsx',
    'scripts/dev-chain/sepolia-config.ts',
    '--chain',
    'mainnet',
    ...(block ? ['--deploy-block', block] : []),
  ]
  if ((await run('pnpm', cfgArgs, { cwd: appDir, env: process.env })) !== 0)
    return bad('the app config was not written')
  const build = ['build', '--skip', '*/test/**', '*/script/**', 'src/vaults/zamm/**']
  if ((await run('forge', build)) !== 0) return bad('forge build failed')
  if ((await run('pnpm', ['wagmi:generate'], { cwd: appDir, env: process.env })) !== 0)
    return bad('wagmi:generate failed')
  if (
    (await run('git', ['diff', '--exit-code', 'src/generated/contracts.ts'], {
      cwd: appDir,
      env: process.env,
    })) !== 0
  )
    return bad(
      'the bindings drifted from the deployed contracts: STOP, this is not a publishable build',
    )
  ok('app config written and the bindings match')
  say('\n  Next: commit and merge these to main (the site is built from main):')
  for (const f of [RECORD, STATE, APP_CONFIG]) say(`      ${relative(repoRoot, f)}`)
}

// ── 4. timelock ──

async function timelockStatus(): Promise<Status> {
  const t = await timelockAddress()
  if (t) return { state: 'done', detail: `Timelock ${t}` }
  if (!(await deployLanded(record()))) return { state: 'blocked', detail: 'after the deploy' }
  if (interruptedBroadcast('DeployTimelock.s.sol'))
    return {
      state: 'next',
      detail: 'INTERRUPTED: a previous broadcast did not land; forge can resume it',
    }
  return { state: 'next', detail: 'deploy the Timelock' }
}

async function timelockReadBack(): Promise<void> {
  const log = broadcastLog('DeployTimelock.s.sol')
  printReceipts(log)
  const t = log?.receipts.find((r) => r.contractAddress)?.contractAddress as Address | undefined
  if (!t) return bad('could not find the Timelock in the forge log')
  const delay = await client.readContract({
    address: t,
    abi: timelockAbi,
    functionName: 'minDelay',
  })
  if (delay !== MAINNET_TIMELOCK_DELAY)
    return bad(`the Timelock's delay is ${delay}s, not ${MAINNET_TIMELOCK_DELAY}s`)
  saveState({ timelock: t })
  ok(`Timelock ${addr(t)}, delay ${delay}s`)
}

async function timelockRun(): Promise<void> {
  heading('TIMELOCK — DeployTimelock from the deployer (runbook §4.4)', [
    `One contract: a 24h-delay Timelock whose only admin, proposer and canceller is the Safe ${SAFE}.`,
    'Anyone may execute a ready operation. Governance from here on goes Safe → Timelock → protocol.',
  ])
  const env = { ...forgeEnv, SAFE_ADDRESS: SAFE }
  if (interruptedBroadcast('DeployTimelock.s.sol')) {
    warn('a previous DeployTimelock broadcast did not finish sending every transaction.')
    say('    forge can resume the run it was in the middle of, from its own broadcast log.')
    if (!(await confirmWord('resume', 'Resume the interrupted DeployTimelock broadcast?'))) return
    const args = [...forgeScript('script/DeployTimelock.s.sol', [], true), '--resume']
    const stop = watchSender(2, 6000)
    const code = await run('forge', args, { env, show: showForge(args) })
    stop()
    if (code !== 0) return bad(`forge exited ${code}; run the console again to see where it stands`)
    return timelockReadBack()
  }
  const sim = forgeScript('script/DeployTimelock.s.sol', [], false)
  if ((await run('forge', sim, { env, show: showForge(sim) })) !== 0)
    return bad('the simulation failed')
  if (!(await confirmWord('timelock', 'Broadcast DeployTimelock?')))
    return say('  stopped; nothing was sent.')
  const args = forgeScript('script/DeployTimelock.s.sol', [], true)
  const stop = watchSender(2, 6000)
  const code = await run('forge', args, { env, show: showForge(args) })
  stop()
  if (code !== 0)
    return bad(
      `forge exited ${code}. Run the console again: it will see what landed and offer to resume.`,
    )
  return timelockReadBack()
}

// ── governed batches (5 and 7) ──

async function governedStatus(
  b: Batch | undefined,
  effectDone: () => Promise<boolean>,
  blocked: () => Promise<string | undefined>,
): Promise<Status> {
  const t = await timelockAddress()
  if (!t || !b) return { state: 'blocked', detail: 'after the Timelock' }
  const why = await blocked()
  if (why) return { state: 'blocked', detail: why }
  const op = await operation(t, b)
  if (op.state === 3 || (await effectDone())) return { state: 'done', detail: 'executed' }
  if (op.state === 1)
    return {
      state: 'waiting',
      detail: `proposed; executable in ${duration(op.readyAt - (await now()))}`,
    }
  if (op.state === 2) return { state: 'next', detail: 'ready to execute' }
  return { state: 'next', detail: 'the Safe proposes it' }
}

async function governedRun(b: Batch, title: string, what: string[]): Promise<void> {
  const t = (await timelockAddress()) as Address
  heading(title, what)
  const data = executionData(b)
  const proposeData = encodeFunctionData({
    abi: timelockAbi,
    functionName: 'propose',
    args: [BATCH_MODE, data, MAINNET_TIMELOCK_DELAY],
  })
  for (;;) {
    const op = await operation(t, b)
    say(`  operation ${op.id}: ${OP_STATES[op.state] ?? op.state}`)
    if (op.state === 3) return ok('executed')

    if (op.state === 0) {
      mkdirSync(SAFE_TX_DIR, { recursive: true })
      const file = resolve(SAFE_TX_DIR, `${b.label}.safe-tx.json`)
      writeFileSync(
        file,
        `${JSON.stringify(
          {
            version: '1.0',
            chainId: '1',
            createdAt: Date.now(),
            meta: { name: b.label, description: `Timelock.propose of ${b.calls.length} call(s)` },
            transactions: [{ to: t, value: '0', data: proposeData }],
          },
          null,
          2,
        )}\n`,
      )
      say(
        '\n  In the Safe app (app.safe.global, Ethereum, the Safe below), create ONE transaction:',
      )
      say(`      Safe   ${SAFE}`)
      say(`      To     ${t}   (the Timelock)`)
      say('      Value  0')
      say(`      Data   ${proposeData}`)
      say(`\n  Or import ${relative(repoRoot, file)} in the Transaction Builder.`)
      say(
        `  It proposes ${b.calls.length} call(s) at the 24h delay. Sign and execute it in the Safe; the console sees it land.`,
      )
    } else if (op.state === 1) {
      say(
        `  executable at ${new Date(Number(op.readyAt) * 1000).toISOString()}, in ${duration(op.readyAt - (await now()))}`,
      )
    }

    if (op.state === 2) {
      if (!(await yes('  ready: execute it now from the deployer? (anyone may)'))) return
      const args = [
        'send',
        t,
        'execute(bytes32,bytes)',
        BATCH_MODE,
        data,
        '--rpc-url',
        RPC,
        ...(FORK ? ['--unlocked', '--from', DEPLOYER] : ['--account', ACCOUNT]),
      ]
      const code = await run('cast', args, {
        show: `cast send ${t} "execute(bytes32,bytes)" <batch> ${FORK ? '--unlocked' : `--account ${ACCOUNT}`}`,
      })
      if (code !== 0) return bad(`cast exited ${code}`)
      continue
    }

    const choices = [
      'w = wait here and watch (Ctrl-C to leave)',
      ...(FORK && op.state === 0 ? ['p = [fork] propose it as the Safe'] : []),
      ...(FORK && op.state === 1 ? ['x = [fork] warp past the delay'] : []),
      'enter = back to the menu',
    ]
    const c = await ask(`\n  ${choices.join(' · ')}\n  > `)
    if (c === 'w') {
      await watchOperation(t, b, op.state)
      continue
    }
    if (FORK && c === 'p' && op.state === 0) {
      // On mainnet the signer's wallet pays the Safe's gas; on the fork the Safe pays its own.
      await testClient.setBalance({ address: SAFE, value: 10n ** 18n })
      const hash = await walletClient.sendTransaction({
        account: SAFE,
        to: t,
        data: proposeData,
        chain,
      })
      await client.waitForTransactionReceipt({ hash })
      ok(`[fork] proposed as the Safe: ${hash}`)
      continue
    }
    if (FORK && c === 'x' && op.state === 1) {
      await testClient.increaseTime({ seconds: Number(MAINNET_TIMELOCK_DELAY) + 1 })
      await testClient.mine({ blocks: 1 })
      ok('[fork] warped past the 24h delay')
      continue
    }
    return
  }
}

async function watchOperation(t: Address, b: Batch, from: number): Promise<void> {
  say('  watching (every 30s) …')
  for (;;) {
    await new Promise((r) => setTimeout(r, 30_000))
    const op = await operation(t, b)
    if (op.state !== from || (op.state === 1 && op.readyAt <= (await now()))) return
    say(
      `  ${new Date().toISOString().slice(11, 19)} still ${OP_STATES[op.state]}${op.state === 1 ? `, ${duration(op.readyAt - (await now()))} to go` : ''}`,
    )
  }
}

// ── 5. handover request ──

async function registriesOwnedByTimelock(r: DeployRecord, t: Address): Promise<boolean> {
  for (const n of REGISTRIES)
    if ((await ownerOf(at(r.contracts, n)))?.toLowerCase() !== t.toLowerCase()) return false
  return true
}

async function requestStatus(): Promise<Status> {
  const r = record()
  const t = await timelockAddress()
  return governedStatus(
    r && handoverBatch(r),
    async () => !!r && !!t && (await registriesOwnedByTimelock(r, t)),
    async () => undefined,
  )
}

async function requestRun(): Promise<void> {
  const r = record() as DeployRecord
  await governedRun(
    handoverBatch(r),
    'HANDOVER, PART 1 — the Timelock asks for ownership (runbook §4.5, phase 1)',
    [
      `The Safe proposes, through the Timelock, requestOwnershipHandover() on the ${handoverTargets(r).length} upgradeable registries.`,
      'It can execute 24h after the proposal. Once executed, each request is valid for 48h, and part 2',
      '(the deployer completing the handover) must land inside that window.',
    ],
  )
}

// ── 6. handover complete ──

async function completeStatus(): Promise<Status> {
  const r = record()
  const t = await timelockAddress()
  if (!r || !t) return { state: 'blocked', detail: 'after the Timelock' }
  if (await registriesOwnedByTimelock(r, t))
    return { state: 'done', detail: 'the Timelock owns every registry' }
  const op = await operation(t, handoverBatch(r))
  if (op.state !== 3) return { state: 'blocked', detail: 'after part 1 executes' }
  const left = (await handoverExpiry(r, t)) - (await now())
  if (left <= 0n)
    return {
      state: 'blocked',
      detail: 'EXPIRED: the 48h window passed; the request must be made again',
    }
  if (interruptedBroadcast('MigrateOwnership.s.sol'))
    return {
      state: 'next',
      detail: `INTERRUPTED: a previous broadcast did not land; forge can resume it (${duration(left)} left)`,
    }
  return { state: 'next', detail: `complete it within ${duration(left)}` }
}

async function handoverExpiry(r: DeployRecord, t: Address): Promise<bigint> {
  let min = 2n ** 255n
  for (const a of handoverTargets(r)) {
    const e = await client.readContract({
      address: a,
      abi: ownableAbi,
      functionName: 'ownershipHandoverExpiresAt',
      args: [t],
    })
    if (e < min) min = e
  }
  return min
}

function migrationEnv(r: DeployRecord, t: Address): NodeJS.ProcessEnv {
  const c = r.contracts
  const f = r.factories
  const env: Record<string, string | undefined> = {
    TIMELOCK_ADDRESS: t,
    PROTOCOL_TREASURY: c.ProtocolTreasury,
    FEATURED_QUEUE_MANAGER: c.FeaturedQueueManager,
    QUERY_AGGREGATOR: c.QueryAggregator,
    GLOBAL_MESSAGE_REGISTRY: c.GlobalMessageRegistry,
    COMPONENT_REGISTRY: c.ComponentRegistry,
    ALIGNMENT_REGISTRY: c.AlignmentRegistry,
    MASTER_REGISTRY: c.MasterRegistry,
    TARGET_REQUEST_REGISTRY: c.AlignmentTargetRequestRegistry,
    LAUNCH_MANAGER: c.LaunchManager,
    CURVE_PARAMS_COMPUTER: c.CurveParamsComputer,
    ERC404_FACTORY: f.ERC404,
    DEPLOY_BOND_ESCROW: c.DeployBondEscrow,
    ERC1155_FACTORY: f.ERC1155,
    ERC721_FACTORY: f.ERC721,
    DYNAMIC_PRICING_MODULE: c.DynamicPricingModule,
    MODULE_MERKLE_GATING: c.ModuleMerkleGating,
    MODULE_UNIV4_DEPLOYER: c.ModuleUniV4Deployer,
    MODULE_ZAMM_DEPLOYER: c.ModuleZAMMDeployer,
    ERC404_STAKING_MODULE: c.ERC404StakingModule,
    METADATA_RESOLVER_ROUTER: c.MetadataResolverRouter,
    METADATA_OVERLAY_MODULE: c.MetadataOverlayModule,
    TOKEN_TIER_BAND_RESOLVER: c.TokenTierBandResolver,
    UNI_VAULT_FACTORY: f.UNI,
    AAVE_VAULT_FACTORY: f.AAVE,
    ZAMM_VAULT_FACTORY: f.ZAMM,
    UNI_TITHE_HOOK_FACTORY: c.UniTitheHookFactory,
  }
  const out: NodeJS.ProcessEnv = { ...forgeEnv }
  for (const [k, v] of Object.entries(env)) if (nz(v)) out[k] = v
  // Mainnet reuses the canonical zRouter, which the deployer does not own.
  delete out.ZROUTER
  return out
}

async function completeReadBack(env: NodeJS.ProcessEnv): Promise<void> {
  printReceipts(broadcastLog('MigrateOwnership.s.sol'))
  const v = ['script', 'script/MigrateOwnership.s.sol', '--sig', 'verify()', '--rpc-url', RPC]
  if ((await run('forge', v, { env, show: showForge(v) })) !== 0)
    return bad('verify() failed against the chain')
  ok('ownership verified against the chain')
}

async function completeRun(): Promise<void> {
  const r = record() as DeployRecord
  const t = (await timelockAddress()) as Address
  const left = (await handoverExpiry(r, t)) - (await now())
  heading(
    'HANDOVER, PART 2 — the deployer hands everything to the Timelock (runbook §4.5, phase 2)',
    [
      'From the deployer: completes the handover on the registries, transfers every other owned contract,',
      'moves PROTOCOL_ROLE, the emergency revoker and the hook owner to the Timelock, and asserts the',
      'result before it lands. After this the deployer owns nothing; the Safe governs through the Timelock.',
      `The requests expire in ${duration(left)}.`,
    ],
  )
  const env = migrationEnv(r, t)
  if (interruptedBroadcast('MigrateOwnership.s.sol')) {
    warn('a previous MigrateOwnership broadcast did not finish sending every transaction.')
    say('    forge can resume the run it was in the middle of, from its own broadcast log: it')
    say('    resends only what did not land, never re-simulating the steps already on chain (some')
    say('    of which, like transferProtocolRole, would revert a second time from the deployer).')
    if (!(await confirmWord('resume', 'Resume the interrupted MigrateOwnership broadcast?'))) return
    const args = [...forgeScript('script/MigrateOwnership.s.sol', [], true), '--resume']
    const stop = watchSender(0, 8000)
    const code = await run('forge', args, { env, show: showForge(args) })
    stop()
    if (code !== 0) return bad(`forge exited ${code}; run the console again to see where it stands`)
    return completeReadBack(env)
  }
  const sim = forgeScript('script/MigrateOwnership.s.sol', [], false)
  if ((await run('forge', sim, { env, show: showForge(sim) })) !== 0)
    return bad('the simulation failed')
  if (!(await confirmWord('handover', 'Broadcast MigrateOwnership from the deployer?')))
    return say('  stopped; nothing was sent.')
  const args = forgeScript('script/MigrateOwnership.s.sol', [], true)
  const stop = watchSender(0, 8000)
  const code = await run('forge', args, { env, show: showForge(args) })
  stop()
  if (code !== 0)
    return bad(
      `forge exited ${code}. Run the console again: it will see what landed and offer to resume.`,
    )
  return completeReadBack(env)
}

// ── 7. tithe ──

async function titheOn(r: DeployRecord): Promise<boolean> {
  const f = await client.readContract({
    address: at(r.contracts, 'ModuleUniV4Deployer'),
    abi: moduleAbi,
    functionName: 'alignmentHookFactory',
  })
  return f.toLowerCase() === at(r.contracts, 'UniTitheHookFactory').toLowerCase()
}

async function titheStatus(): Promise<Status> {
  const r = record()
  const t = await timelockAddress()
  return governedStatus(
    r && titheBatch(r),
    async () => !!r && (await titheOn(r)),
    async () =>
      r &&
      t &&
      (await ownerOf(at(r.contracts, 'ModuleUniV4Deployer')))?.toLowerCase() === t.toLowerCase()
        ? undefined
        : 'after the handover (the Timelock must own the module)',
  )
}

async function titheRun(): Promise<void> {
  const r = record() as DeployRecord
  await governedRun(titheBatch(r), 'TITHE ON — the 1% alignment tithe (runbook §4.6)', [
    'The Safe proposes, through the Timelock, pointing the liquidity module at the tithe hook factory.',
    'Every Uni-V4 collection that graduates BEFORE this executes keeps no tithe hook, for good, so no',
    'ERC-404 should launch until it has. The open edition does not graduate and does not wait for it.',
  ])
  if (await titheOn(r)) {
    const env = {
      ...forgeEnv,
      MODULE_UNIV4_DEPLOYER: at(r.contracts, 'ModuleUniV4Deployer'),
      COMPONENT_REGISTRY: at(r.contracts, 'ComponentRegistry'),
    }
    const v = ['script', 'script/EnableAlignmentTithe.s.sol', '--sig', 'verify()', '--rpc-url', RPC]
    if ((await run('forge', v, { env, show: showForge(v) })) !== 0)
      return bad('verify() failed against the chain')
    ok('the tithe is on')
  }
}

// ── 8. site ──

function latestRelease(): { name: string; cid: string; chainId?: number } | undefined {
  if (!existsSync(RELEASES_DIR)) return undefined
  const files = readdirSync(RELEASES_DIR)
    .filter((f) => /^noesis_v\d+\.json$/.test(f))
    .sort(
      (a, b) =>
        statSync(resolve(RELEASES_DIR, b)).mtimeMs - statSync(resolve(RELEASES_DIR, a)).mtimeMs,
    )
  const f = files[0]
  return f ? readJson(resolve(RELEASES_DIR, f)) : undefined
}

async function namesPointAt(cid: string): Promise<boolean> {
  const want = contenthashFor(cid).toLowerCase()
  for (const n of NAMES) {
    const h = await client.readContract({
      address: n.contract,
      abi: namesAbi,
      functionName: 'contenthash',
      args: [n.tokenId],
    })
    if (h.toLowerCase() !== want) return false
  }
  return true
}

async function siteStatus(): Promise<Status> {
  if (FORK) return { state: 'done', detail: 'publishes; skipped on a fork' }
  if ((await recordStatus()).state !== 'done')
    return { state: 'blocked', detail: 'after the app record is on main' }
  const rel = latestRelease()
  if (rel && rel.chainId === 1 && (await namesPointAt(rel.cid)))
    return { state: 'done', detail: `noesis.gwei and noesis.wei serve ${rel.cid}` }
  return { state: 'next', detail: 'build, pin and point the names' }
}

async function siteRun(): Promise<void> {
  heading('SITE — publish the mainnet app and point the names at it (runbook §4.7)', [
    '1. pnpm release:mainnet builds the bundle from origin/main, packs it and pins it (prints the CID).',
    '2. pnpm release:point simulates pointing noesis.gwei and noesis.wei at it, then broadcasts two',
    '   transactions from the wallet that owns both names. They can be re-pointed later; each is public.',
    '3. pnpm release:verify reads both names back and checks the bundle is chain 1.',
  ])
  const missing = ['PINATA_JWT', 'VITE_ART_SERVICE', 'NOESIS_NAMES_ACCOUNT'].filter(
    (k) => !process.env[k],
  )
  if (missing.length) {
    bad(`set ${missing.join(', ')} in this shell first, then run the console again`)
    say('      NOESIS_NAMES_ACCOUNT is the keystore account that owns both names.')
    return
  }
  let rel = latestRelease()
  if (
    !(
      rel &&
      rel.chainId === 1 &&
      (await yes(`  reuse the newest mainnet release ${rel.name} (${rel.cid})?`))
    )
  ) {
    if ((await run('pnpm', ['release:mainnet'], { cwd: appDir, env: process.env })) !== 0)
      return bad('the release failed')
    rel = latestRelease()
  }
  if (!rel) return bad('no release record was written')
  ok(`release ${rel.name}: ${rel.cid}`)
  try {
    const res = await fetch(`https://ipfs.io/ipfs/${rel.cid}/`, {
      method: 'HEAD',
      signal: AbortSignal.timeout(60_000),
    })
    ;(res.ok ? ok : warn)(`ipfs.io answers ${res.status} for it`)
  } catch {
    warn('ipfs.io did not answer within a minute; a fresh pin can take a while to propagate')
  }
  if ((await run('pnpm', ['release:point', rel.cid], { cwd: appDir, env: process.env })) !== 0)
    return bad('the simulation failed')
  if (!(await confirmWord('point', `Point noesis.gwei and noesis.wei at ${rel.cid}?`)))
    return say('  stopped; nothing was sent.')
  if (
    (await run('pnpm', ['release:point', rel.cid, '--broadcast'], {
      cwd: appDir,
      env: process.env,
    })) !== 0
  )
    return bad('pointing failed')
  if (
    (await run('pnpm', ['release:verify', rel.cid, 'mainnet'], {
      cwd: appDir,
      env: process.env,
    })) !== 0
  )
    return bad('release:verify failed')
  ok(
    'the site is live: load https://noesis.gwei.domains/, check the footer commit, open #/collections',
  )
}

// ── 9. validate ──

async function validateRun(): Promise<void> {
  const t = await timelockAddress()
  heading('VALIDATE — ValidateMainnet reads the live deploy back (runbook §4.6.1)', [
    'Read-only. Registries at their salt addresses, the preset ladder, the Timelock and its roles, every',
    'owner, and every roster vault. Run it after the handover, after any governed change, and before',
    'the site is published. It must end with MAINNET DEPLOY VALIDATED.',
  ])
  if (!t) return bad('no Timelock yet: the validator checks owners against it')
  const env = { ...forgeEnv, TIMELOCK_ADDRESS: t, DEPLOY_RECORD: RECORD }
  const v = ['script', 'script/ValidateMainnet.s.sol', '--rpc-url', RPC]
  if ((await run('forge', v, { env, show: showForge(v) })) === 0) ok('validated')
  else bad('the validator read red')
}

// ───────────────────────────── the menu ─────────────────────────────

const always = (detail: string) => async (): Promise<Status> => ({ state: 'any time', detail })

const STAGES: Stage[] = [
  { key: 'checks', title: 'Checks', status: always('read-only'), run: checksRun },
  { key: 'deploy', title: 'Deploy', status: deployStatus, run: deployRun },
  { key: 'record', title: 'App record', status: recordStatus, run: recordRun },
  { key: 'timelock', title: 'Timelock', status: timelockStatus, run: timelockRun },
  { key: 'request', title: 'Handover, part 1 (Safe)', status: requestStatus, run: requestRun },
  { key: 'site', title: 'Site and names', status: siteStatus, run: siteRun },
  { key: 'complete', title: 'Handover, part 2', status: completeStatus, run: completeRun },
  { key: 'tithe', title: 'Tithe on (Safe)', status: titheStatus, run: titheRun },
  {
    key: 'validate',
    title: 'Validate',
    status: always('read-only; after the handover'),
    run: validateRun,
  },
]

const ICON: Record<Status['state'], string> = {
  done: '✓',
  next: '→',
  waiting: '…',
  blocked: '·',
  'any time': '○',
}

async function menu(): Promise<void> {
  for (;;) {
    const statuses = await Promise.all(STAGES.map((s) => s.status()))
    const block = await client.getBlockNumber()
    say(`\n${'═'.repeat(72)}`)
    say(
      `NOESIS MAINNET LAUNCH${FORK ? ' — FORK (nothing here reaches mainnet)' : ' — LIVE MAINNET'}   block ${block}`,
    )
    say(`deployer ${DEPLOYER}   safe ${SAFE}`)
    say('═'.repeat(72))
    STAGES.forEach((s, i) => {
      const st = statuses[i] as Status
      say(`  ${i + 1}. ${ICON[st.state]} ${s.title.padEnd(26)} ${st.detail}`)
    })
    const nextIndex = statuses.findIndex((s) => s.state === 'next')
    const next = nextIndex === -1 ? undefined : STAGES[nextIndex]
    const waiting = statuses.some((s) => s.state === 'waiting')
    say(
      `\n  ${next ? `enter = ${next.title}` : waiting ? 'waiting on the Timelock' : 'nothing to do now'} · 1-${STAGES.length} = a stage · r = refresh · q = quit`,
    )
    const c = (await ask('  > ')).toLowerCase()
    if (c === 'q') return
    if (c === 'r') continue
    const picked = c === '' ? next : STAGES[Number(c) - 1]
    if (!picked) continue
    const st = statuses[STAGES.indexOf(picked)] as Status
    if (st.state === 'blocked') {
      warn(`${picked.title} is ${st.detail}`)
      continue
    }
    if (st.state === 'done' && !(await yes(`  ${picked.title} is done. Open it anyway?`))) continue
    try {
      await picked.run()
    } catch (err) {
      bad(err instanceof Error ? err.message : String(err))
    }
  }
}

async function startFork(): Promise<ChildProcess> {
  if (!UPSTREAM)
    throw new Error('MAINNET_RPC_URL not set (export it or add it to the repo-root .env)')
  try {
    await client.getChainId()
    throw new Error(`something already answers on ${RPC}; pick another --port`)
  } catch (err) {
    if (err instanceof Error && err.message.includes('already answers')) throw err
  }
  const args = [
    '--fork-url',
    UPSTREAM,
    '--port',
    String(PORT),
    '--host',
    '127.0.0.1',
    '--auto-impersonate',
    '--silent',
  ]
  if (FORK_BLOCK) args.push('--fork-block-number', FORK_BLOCK)
  const anvil = spawn('anvil', args, { stdio: 'ignore' })
  for (let i = 0; i < 120; i++) {
    try {
      await client.getChainId()
      return anvil
    } catch {
      await new Promise((r) => setTimeout(r, 500))
    }
  }
  anvil.kill()
  throw new Error(`anvil did not answer on ${RPC}`)
}

async function main(): Promise<void> {
  if (!RPC) throw new Error('MAINNET_RPC_URL not set (export it or add it to the repo-root .env)')
  let anvil: ChildProcess | undefined
  if (FORK) {
    if (existsSync(LIVE_RECORD))
      throw new Error(
        `${relative(repoRoot, LIVE_RECORD)} exists; a fork run must not touch the live record's path`,
      )
    rmSync(FORK_DIR, { recursive: true, force: true })
    rmSync(FORK_RECORD_DIR, { recursive: true, force: true })
    say(`starting a mainnet fork on ${RPC} …`)
    anvil = await startFork()
    process.on('exit', () => {
      anvil?.kill('SIGTERM')
      if (existsSync(LIVE_RECORD)) parkForkRecord()
      // A fork's record describes nothing real; it goes with the fork.
      rmSync(FORK_RECORD_DIR, { recursive: true, force: true })
    })
  }
  process.on('SIGINT', () => {
    say('\n  left the console. Run it again to pick up where the chain says you are.')
    process.exit(130)
  })
  const id = await client.getChainId()
  if (id !== 1) throw new Error(`the RPC reports chain ${id}, not 1`)
  await menu()
}

main().then(
  () => process.exit(0),
  (err: unknown) => {
    console.error(`\n✗ ${err instanceof Error ? err.message : String(err)}`)
    process.exit(1)
  },
)
