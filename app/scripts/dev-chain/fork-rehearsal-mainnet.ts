/**
 * The mainnet fork rehearsal (`docs/MAINNET-DEPLOY-RUNBOOK.md` §3), as one command.
 *
 * It starts its own anvil fork of mainnet and runs, against it, the scripts the launch-day broadcast
 * runs, in the launch-day order:
 *
 *   1. `DeployMainnet`, from the vanity deployer the salt set is bound to (not `DeployAnvil`);
 *   2. `DeployTimelock`, administered by the mainnet Safe at the 24h mainnet delay;
 *   3. `MigrateOwnership` phase 1 AS THE TIMELOCK: the Safe proposes the `requestOwnershipHandover()`
 *      batch, the delay is crossed, and the open executor role executes it;
 *   4. `MigrateOwnership` phase 2 as the deployer, then `verify()`;
 *   5. an independent ownership sweep over every contract the deploy created;
 *   6. the alignment tithe switched on through the same governed path (live at launch, see the
 *      `DeployMainnet` header), unless `--no-tithe`;
 *   7. `ForkRehearsalCollections`: one ERC-1155 created, minted once and withdrawn; one ERC-404
 *      bought out and graduated, with the liquidity module's residual (A-C5) measured;
 *   8. the acquirer rotation (`RotateAcquirer`): a second `RouteAcquirer` deployed, every launch Uni
 *      and ZAMM vault and both factory defaults moved onto it through the same governed path, read
 *      back with `verify()`, and the CULT Uni vault converting 0.05 ETH twice through it;
 *   9. the reference pools `DeployMainnet` pinned, read back off the registry for every launch target
 *      against the pools it names or, for a target with a ZAMM venue, the checkpoint the deploy
 *      created for its ZAMM V0 pool, and every launch Uni vault converting 0.05 ETH once: a pinned
 *      target's vault converts, and an unpinned one's reverts `NoReferencePool`, as the runbook says.
 *      ZAMM, priced from its ZAMM V0 pool's checkpoint, has its ZAMM vault convert once as well;
 *  10. `ValidateMainnet`, the read-only check of the live deploy after launch: green on what the
 *      rehearsal leaves, and red on four forks each altered in one of the places it checks;
 *
 * and writes the record to `contracts/deployments/fork-rehearsal-<date>/`. Any failed step exits
 * non-zero, and so does any registry whose owner is not the Timelock.
 *
 * WHAT DIFFERS FROM THE LIVE BROADCAST, stated rather than implied:
 *
 *   - NOTHING IS SIGNED. The fork runs `--auto-impersonate`; the deployer, the Safe and the collection
 *     wallets are impersonated and funded with `anvil_setBalance`, and forge sends `--unlocked`. No
 *     key is read, and the fork is a local process: nothing here can reach mainnet.
 *   - THE SAFE IS NOT SIGNED THROUGH. The Safe is impersonated as the Timelock's proposer, so its own
 *     signing flow is not exercised; the Timelock's propose / delay / execute path is.
 *   - THE DELAY IS WARPED. The 24h Timelock delay is crossed with `evm_increaseTime`, as is the
 *     minute before the bonding curve opens.
 *   - ADDRESSES BELOW THE SIX REGISTRIES ARE FORK-EPHEMERAL, as on the Sepolia rehearsal.
 *
 * WHAT IS THE SAME, on purpose: the fork keeps chain id 1, and the code-size limit is mainnet's. The
 * dev channels raise it to 30000; a rehearsal that did would pass a contract mainnet refuses.
 *
 * Nothing in the working tree outside the record directory is left changed. `DeployMainnet` writes
 * `contracts/deployments/mainnet.json`, the live record's path, so the run moves what it writes into
 * the record directory, stamped as a rehearsal. The live record, once the launch has committed one
 * there, is held in memory for the deploy step and put back as soon as the rehearsal's record is moved
 * out, so a run on the launched tree leaves it as it found it. Forge's broadcast logs go to an ignored
 * cache directory, not `contracts/broadcast/`, where the live run's logs land.
 *
 * Run (from `app/`; reads MAINNET_RPC_URL from the environment or the repo-root .env, never prints it):
 *
 *   pnpm chain:rehearse:mainnet [--port 8547] [--fork-block <n>] [--no-tithe] [--name <suffix>]
 *                               [--overwrite] [--keep-fork]
 *
 * `--name` appends `-<suffix>` to the record directory, for a second run on the same day.
 *
 * Since the launch, the head of mainnet is no longer launch day: the deployer's nonce is spent and the
 * six registry addresses hold code, so the preflight fails there. When the launch record
 * (`contracts/deployments/mainnet-launch.json`) names a `deployBlock` and no `--fork-block` is given,
 * the run forks the block before it, the last block that was still launch day.
 */
import { execFileSync, spawn, type ChildProcess } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  BaseError,
  createPublicClient,
  createTestClient,
  createWalletClient,
  decodeErrorResult,
  decodeEventLog,
  defineChain,
  encodeAbiParameters,
  encodeFunctionData,
  formatEther,
  http,
  keccak256,
  parseAbi,
  parseEther,
  toHex,
  zeroAddress,
  type Address,
  type Hex,
} from 'viem'

const here = dirname(fileURLToPath(import.meta.url))
const appDir = resolve(here, '../..')
const repoRoot = resolve(appDir, '..')
const contractsDir = resolve(repoRoot, 'contracts')

const LIVE_RECORD = resolve(contractsDir, 'deployments/mainnet.json')
const BROADCAST_DIR = resolve(contractsDir, 'cache/fork-rehearsal-broadcast')

/** The neutral wallets the collection half runs as. Derived, not keyed: the fork impersonates them. */
const CREATOR = labelAddress('fork-rehearsal.creator')
const BUYER = labelAddress('fork-rehearsal.buyer')
/** Executes the Timelock's ready operations. The executor role is open, so anyone can. */
const EXECUTOR = labelAddress('fork-rehearsal.executor')

/** The launch-day funding the runbook names (§3): the 30 gwei case with margin. */
const DEPLOYER_FUNDING = parseEther('4.3')

/** ERC-1967's implementation slot: where a UUPS proxy keeps the address it delegates to. */
const IMPLEMENTATION_SLOT =
  '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc' as Hex

/** ERC-7821 single-batch execution mode, the one Solady's Timelock proposes and executes. */
const BATCH_MODE = `0x01${'00'.repeat(31)}` as Hex

const timelockAbi = parseAbi([
  'function propose(bytes32 mode, bytes executionData, uint256 delay) returns (bytes32 id)',
  'function execute(bytes32 mode, bytes executionData) payable',
  'function minDelay() view returns (uint256)',
])
const ownableAbi = parseAbi([
  'function owner() view returns (address)',
  'function ownershipHandoverExpiresAt(address) view returns (uint256)',
])

function labelAddress(label: string): Address {
  return `0x${keccak256(toHex(label)).slice(-40)}` as Address
}

function option(name: string): string | undefined {
  const index = process.argv.indexOf(`--${name}`)
  return index === -1 ? undefined : process.argv[index + 1]
}
const flag = (name: string): boolean => process.argv.includes(`--${name}`)

const port = Number(option('port') ?? 8547)
if (!Number.isInteger(port) || port < 1 || port > 65535)
  throw new Error(`--port ${port} is not a port`)
const rpcUrl = `http://127.0.0.1:${port}`
const LAUNCH_RECORD = resolve(contractsDir, 'deployments/mainnet-launch.json')
/** The block before the launch's deploy block, if the launch record names one: the last launch-day block. */
function blockBeforeTheLaunch(): string | undefined {
  if (!existsSync(LAUNCH_RECORD)) return undefined
  const launch = JSON.parse(readFileSync(LAUNCH_RECORD, 'utf8')) as { deployBlock?: string }
  return launch.deployBlock ? String(BigInt(launch.deployBlock) - 1n) : undefined
}
const forkBlock = option('fork-block') ?? blockBeforeTheLaunch()
const titheOn = !flag('no-tithe')
const keepFork = flag('keep-fork')
const date = new Date().toISOString().slice(0, 10)
const recordName = option('name')
if (recordName !== undefined && !/^[a-z0-9-]+$/.test(recordName))
  throw new Error(`--name ${recordName}: lowercase letters, digits and dashes only`)
const recordDir = resolve(
  contractsDir,
  `deployments/fork-rehearsal-${date}${recordName ? `-${recordName}` : ''}`,
)

/** The CULT Uni vault converts this twice on the rotated acquirer: the demo-sized contribution. */
const ROTATION_CONVERT_ETH = parseEther('0.05')
const CULT = '0x0000000000c5dc95539589fbD24BE07c6C14eCa4' as Address

const chain = defineChain({
  id: 1,
  name: 'Mainnet Fork',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [rpcUrl] } },
})
const publicClient = createPublicClient({ chain, transport: http(rpcUrl) })
const testClient = createTestClient({ mode: 'anvil', chain, transport: http(rpcUrl) })
const walletClient = createWalletClient({ chain, transport: http(rpcUrl) })

/**
 * Every forge child: storage caching off (the fork reports chain id 1, so a cached read would answer
 * from mainnet rather than the fork), broadcast logs out of `broadcast/`, and the Timelock delay at
 * the mainnet default whatever the calling shell exported.
 */
const forgeEnv: NodeJS.ProcessEnv = {
  ...process.env,
  FOUNDRY_NO_STORAGE_CACHING: 'true',
  FOUNDRY_BROADCAST: BROADCAST_DIR,
}
// Set rather than deleted: forge loads `contracts/.env` itself, and an unset variable there would be
// filled back in. The rehearsal asserts the deployed Timelock carries it.
const MAINNET_TIMELOCK_DELAY = 86_400n
forgeEnv.TIMELOCK_MIN_DELAY = MAINNET_TIMELOCK_DELAY.toString()

// ───────────────────────────── helpers ─────────────────────────────

function solidityLiteral(path: string, pattern: RegExp, what: string): string {
  const match = pattern.exec(readFileSync(resolve(contractsDir, path), 'utf8'))
  if (!match?.[1]) throw new Error(`could not read ${what} out of contracts/${path}`)
  return match[1]
}

function forge(args: string[], env: NodeJS.ProcessEnv = forgeEnv): void {
  console.log(`\n▶ forge ${args.slice(0, 4).join(' ')}`)
  execFileSync('forge', args, { cwd: contractsDir, stdio: 'inherit', env })
}

/** `forge script <path> --broadcast` from one impersonated sender. */
function broadcast(script: string, sender: Address, extra: string[] = [], env = forgeEnv): void {
  forge(
    [
      'script',
      script,
      ...extra,
      '--rpc-url',
      rpcUrl,
      '--broadcast',
      '--slow',
      '--unlocked',
      '--sender',
      sender,
    ],
    env,
  )
}

interface BroadcastLog {
  transactions: {
    transactionType: string
    contractName?: string
    contractAddress?: string
    additionalContracts?: { address: string }[]
  }[]
  receipts: { gasUsed: string; transactionHash: string; contractAddress?: string | null }[]
}

/** The run log forge wrote for one script: `run-latest.json`, or `<fn>-latest.json` under `--sig`. */
function broadcastLog(script: string, sig?: string): BroadcastLog {
  const dir = resolve(BROADCAST_DIR, script, '1')
  const named = sig ? resolve(dir, `${sig.replace(/\(.*$/, '')}-latest.json`) : undefined
  const path = named && existsSync(named) ? named : resolve(dir, 'run-latest.json')
  return JSON.parse(readFileSync(path, 'utf8')) as BroadcastLog
}

const gasLedger: { step: string; txs: number; gas: bigint }[] = []
function ledger(step: string, log: BroadcastLog): void {
  const gas = log.receipts.reduce((sum, r) => sum + BigInt(r.gasUsed), 0n)
  gasLedger.push({ step, txs: log.receipts.length, gas })
  console.log(`  ⛽ ${step}: ${log.receipts.length} tx, ${gas} gas`)
}

async function send(step: string, from: Address, to: Address, data: Hex, value = 0n, gas?: bigint) {
  const hash = await walletClient.sendTransaction({ account: from, to, data, value, gas, chain })
  const receipt = await publicClient.waitForTransactionReceipt({ hash })
  if (receipt.status !== 'success') throw new Error(`${step}: transaction ${hash} reverted`)
  gasLedger.push({ step, txs: 1, gas: receipt.gasUsed })
  console.log(`  ⛽ ${step}: 1 tx, ${receipt.gasUsed} gas`)
  return receipt
}

/** Propose a batch as the Safe, cross the Timelock's delay, execute it from the open executor role. */
async function governed(
  step: string,
  safe: Address,
  timelock: Address,
  calls: { to: Address; data: Hex }[],
) {
  const executionData = encodeAbiParameters(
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
    [calls.map((c) => ({ to: c.to, value: 0n, data: c.data }))],
  )
  const delay = await publicClient.readContract({
    address: timelock,
    abi: timelockAbi,
    functionName: 'minDelay',
  })
  await send(
    `${step}: Safe proposes`,
    safe,
    timelock,
    encodeFunctionData({
      abi: timelockAbi,
      functionName: 'propose',
      args: [BATCH_MODE, executionData, delay],
    }),
  )
  await testClient.increaseTime({ seconds: Number(delay) + 1 })
  await testClient.mine({ blocks: 1 })
  console.log(`  [FORK ONLY] crossed the ${delay}s Timelock delay with evm_increaseTime`)
  await send(
    `${step}: Timelock executes`,
    EXECUTOR,
    timelock,
    encodeFunctionData({
      abi: timelockAbi,
      functionName: 'execute',
      args: [BATCH_MODE, executionData],
    }),
  )
}

function stamp(record: Record<string, unknown>, forkBlockNumber: bigint): Record<string, unknown> {
  return {
    forkRehearsal: {
      channel: 'mainnet-fork',
      forkBlock: forkBlockNumber.toString(),
      stampedAt: new Date().toISOString(),
      note: 'Written against a local mainnet FORK. Every address below the six registries is fork-ephemeral and does not exist on mainnet.',
    },
    ...record,
  }
}

function startAnvil(rpc: string): ChildProcess {
  const args = [
    '--fork-url',
    rpc,
    '--port',
    String(port),
    '--host',
    '127.0.0.1',
    '--auto-impersonate',
    '--silent',
  ]
  if (forkBlock) args.push('--fork-block-number', forkBlock)
  const child = spawn('anvil', args, { stdio: ['ignore', 'ignore', 'ignore'], detached: keepFork })
  if (keepFork) child.unref()
  return child
}

async function waitForRpc(): Promise<void> {
  for (let i = 0; i < 120; i++) {
    try {
      await publicClient.getChainId()
      return
    } catch {
      await new Promise((r) => setTimeout(r, 500))
    }
  }
  throw new Error(`anvil did not answer on ${rpcUrl}`)
}

async function portIsFree(): Promise<boolean> {
  try {
    await publicClient.getChainId()
    return false
  } catch {
    return true
  }
}

// ───────────────────────────── the rehearsal ─────────────────────────────

/** `MigrateOwnership`'s inputs, read off the deploy record. The script's own table is the source. */
function migrationEnv(record: DeployRecord, timelock: Address): NodeJS.ProcessEnv {
  const c = record.contracts
  const f = record.factories
  const env: Record<string, string> = {
    TIMELOCK_ADDRESS: timelock,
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
    // ZROUTER is left unset: mainnet reuses the canonical router, which the deployer does not own.
  }
  const out: NodeJS.ProcessEnv = { ...forgeEnv }
  for (const [k, v] of Object.entries(env)) if (v && BigInt(v) !== 0n) out[k] = v
  delete out.ZROUTER
  return out
}

interface DeployRecord {
  chainId: number
  deployer: Address
  contracts: Record<string, Address>
  factories: Record<string, Address>
  /** A JSON string in the record, not an array: `DeployCore._writeDeploymentJson` builds it by hand. */
  vaults: string
}

/** The six CREATE3 registries, by the record's names. */
const REGISTRIES = [
  'MasterRegistry',
  'ProtocolTreasury',
  'FeaturedQueueManager',
  'GlobalMessageRegistry',
  'AlignmentRegistry',
  'ComponentRegistry',
] as const

async function ownerOf(address: Address): Promise<Address | undefined> {
  try {
    return await publicClient.readContract({ address, abi: ownableAbi, functionName: 'owner' })
  } catch {
    return undefined
  }
}

const vaultAbi = parseAbi([
  'function acquirer() view returns (address)',
  'function convertAndAddLiquidity(uint256 minOutTarget) returns (uint256)',
  'function totalLPUnits() view returns (uint256)',
  'function totalPendingETH() view returns (uint256)',
  'event LiquidityAdded(uint256 ethSwapped, uint256 tokenReceived, uint256 lpPositionValue, uint256 sharesIssued)',
])

interface CallFrame {
  from: string
  to?: string
  value?: string
  calls?: CallFrame[]
}

/** Every call `from` made to `to`, anywhere in the trace. */
function callsTo(frame: CallFrame, from: Address, to: Address): CallFrame[] {
  const here =
    frame.from.toLowerCase() === from.toLowerCase() && frame.to?.toLowerCase() === to.toLowerCase()
      ? [frame]
      : []
  return [...here, ...(frame.calls ?? []).flatMap((c) => callsTo(c, from, to))]
}
const factoryAbi = parseAbi(['function defaultAcquirer() view returns (address)'])
const erc20Abi = parseAbi(['function balanceOf(address) view returns (uint256)'])

/**
 * The repair a routing defect gets after launch: a second acquirer, and one governed batch that moves
 * every vault onto it. The batch is the one `RotateAcquirer.printRotationBatch()` writes, the
 * same calls the runbook has the Safe propose, and `verify()` reads the result back. Then the CULT Uni
 * vault, the case the first acquirer was built for, converts 0.05 ETH twice through the new one.
 */
async function rotateAcquirer(
  record: DeployRecord,
  safe: Address,
  timelock: Address,
  deployer: Address,
) {
  const recordPath = resolve(recordDir, 'mainnet.json')
  const previous = record.contracts.RouteAcquirer
  if (!previous || BigInt(previous) === 0n) throw new Error('the record names no RouteAcquirer')

  broadcast('script/RotateAcquirer.s.sol', deployer, ['--sig', 'deployAcquirer()'])
  const deployLog = broadcastLog('RotateAcquirer.s.sol', 'deployAcquirer()')
  ledger('acquirer rotation: deploy the second acquirer', deployLog)
  const next = deployLog.receipts.find((r) => r.contractAddress)?.contractAddress as
    | Address
    | undefined
  if (!next) throw new Error('RotateAcquirer.deployAcquirer() created no contract')
  if (next.toLowerCase() === previous.toLowerCase())
    throw new Error('the second acquirer is the first')
  console.log(`✓ second RouteAcquirer at ${next} (the deploy's is ${previous})`)

  // Under the record directory: forge may write only below `deployments/`. Removed once read.
  const batchPath = resolve(recordDir, 'rotation-batch.json')
  const rotateEnv = {
    ...forgeEnv,
    DEPLOY_RECORD: recordPath,
    NEW_ACQUIRER: next,
    TIMELOCK_ADDRESS: timelock,
    ROTATION_BATCH_OUT: batchPath,
  }
  forge(
    ['script', 'script/RotateAcquirer.s.sol', '--sig', 'printRotationBatch()', '--rpc-url', rpcUrl],
    rotateEnv,
  )
  const calls = JSON.parse(readFileSync(batchPath, 'utf8')) as { to: Address; data: Hex }[]
  rmSync(batchPath)
  await governed('acquirer rotation', safe, timelock, calls)
  forge(
    ['script', 'script/RotateAcquirer.s.sol', '--sig', 'verify()', '--rpc-url', rpcUrl],
    rotateEnv,
  )

  // Read back here as well as in verify(): every vault in the record, by family.
  const vaults = JSON.parse(record.vaults) as {
    address: Address
    type: string
    alignmentToken: Address
    targetId: number
  }[]
  const acquiring = vaults.filter((v) => v.type === 'UNIv4' || v.type === 'ZAMM')
  for (const v of acquiring) {
    const held = await publicClient.readContract({
      address: v.address,
      abi: vaultAbi,
      functionName: 'acquirer',
    })
    if (held.toLowerCase() !== next.toLowerCase())
      throw new Error(`vault ${v.address} (${v.type}) acquires through ${held}, not ${next}`)
  }
  const defaults: Record<string, Address> = {}
  for (const name of ['UNI', 'ZAMM']) {
    defaults[name] = await publicClient.readContract({
      address: record.factories[name],
      abi: factoryAbi,
      functionName: 'defaultAcquirer',
    })
    if (defaults[name].toLowerCase() !== next.toLowerCase())
      throw new Error(`the ${name} factory's default acquirer is ${defaults[name]}, not ${next}`)
  }
  console.log(
    `✓ ${acquiring.length} vaults and both factory defaults acquire through ${next}, read back off the chain`,
  )

  const cultVault = acquiring.find(
    (v) => v.type === 'UNIv4' && v.alignmentToken.toLowerCase() === CULT.toLowerCase(),
  )
  if (!cultVault) throw new Error('the record has no CULT Uni vault')

  // The converts price their floor off CULT's reference pool, which `DeployMainnet` pinned; step 9
  // reads every target's pin back.
  const converts: Record<string, string>[] = []
  for (const n of [1, 2]) {
    const lpBefore = await publicClient.readContract({
      address: cultVault.address,
      abi: vaultAbi,
      functionName: 'totalLPUnits',
    })
    await send(
      `acquirer rotation: CULT Uni vault, contribution ${n}`,
      BUYER,
      cultVault.address,
      '0x',
      ROTATION_CONVERT_ETH,
    )
    const convertData = encodeFunctionData({
      abi: vaultAbi,
      functionName: 'convertAndAddLiquidity',
      args: [1n],
    })
    // Half again over the estimate: anvil's estimate for a convert that collects fees and re-adds
    // liquidity has been seen to land under what the reentrancy guard's last SSTORE needs.
    const estimate = await publicClient.estimateGas({
      account: EXECUTOR,
      to: cultVault.address,
      data: convertData,
    })
    const receipt = await send(
      `acquirer rotation: CULT Uni vault, convert ${n}`,
      EXECUTOR,
      cultVault.address,
      convertData,
      0n,
      (estimate * 3n) / 2n,
    )
    // The swap's tokens go from the pool straight to the vault, so the route is read off the call
    // trace (the vault called the new acquirer, with value) and the amount off `LiquidityAdded`.
    const trace = await publicClient.request({
      method: 'debug_traceTransaction' as never,
      params: [receipt.transactionHash, { tracer: 'callTracer' }] as never,
    })
    const acquireCalls = callsTo(trace as CallFrame, cultVault.address, next)
    if (acquireCalls.length !== 1 || BigInt(acquireCalls[0]?.value ?? '0x0') === 0n)
      throw new Error(`convert ${n}: the vault did not pay the new acquirer exactly once`)
    const added = receipt.logs
      .filter((l) => l.address.toLowerCase() === cultVault.address.toLowerCase())
      .flatMap((l) => {
        try {
          return [decodeEventLog({ abi: vaultAbi, data: l.data, topics: l.topics })]
        } catch {
          return []
        }
      })
      .find((e) => e.eventName === 'LiquidityAdded')
    if (!added) throw new Error(`convert ${n}: no LiquidityAdded`)
    const bought = added.args.tokenReceived
    if (bought === 0n) throw new Error(`convert ${n}: the convert bought no CULT`)
    const lpAfter = await publicClient.readContract({
      address: cultVault.address,
      abi: vaultAbi,
      functionName: 'totalLPUnits',
    })
    if (lpAfter <= lpBefore) throw new Error(`convert ${n}: the vault's LP did not grow`)
    const pending = await publicClient.readContract({
      address: cultVault.address,
      abi: vaultAbi,
      functionName: 'totalPendingETH',
    })
    converts.push({
      contributionWei: ROTATION_CONVERT_ETH.toString(),
      ethPaidToNewAcquirerWei: BigInt(acquireCalls[0]?.value ?? '0x0').toString(),
      cultBoughtThroughNewAcquirer: bought.toString(),
      lpUnitsBefore: lpBefore.toString(),
      lpUnitsAfter: lpAfter.toString(),
      pendingEthAfterWei: pending.toString(),
      gasUsed: receipt.gasUsed.toString(),
    })
    console.log(`✓ convert ${n}: ${formatEther(bought)} CULT bought through ${next}, LP grew`)
  }
  const leftEth = await publicClient.getBalance({ address: next })
  const leftCult = await publicClient.readContract({
    address: CULT,
    abi: erc20Abi,
    functionName: 'balanceOf',
    args: [next],
  })
  if (leftEth !== 0n || leftCult !== 0n)
    throw new Error(`the new acquirer holds ${leftEth} wei and ${leftCult} CULT after the converts`)
  console.log('✓ the new acquirer holds no ETH and no CULT after both converts')

  return {
    previousAcquirer: previous,
    newAcquirer: next,
    batchCalls: calls.length,
    vaultsRotated: acquiring.map((v) => ({ address: v.address, type: v.type })),
    factoryDefaults: defaults,
    cultUniVault: cultVault.address,
    converts,
    newAcquirerResidual: { wei: leftEth.toString(), cult: leftCult.toString() },
  }
}

const registryAbi = parseAbi([
  'function getReferencePool(uint256 targetId, address token) view returns ((address pool, uint8 kind, uint32 twapWindow))',
])
const checkpointFactoryAbi = parseAbi([
  'function checkpointOf(address zamm, uint256 poolId) view returns (address)',
])
const convertAbi = parseAbi([
  'function convertAndAddLiquidity(uint256 minOutTarget) returns (uint256)',
  'error NoReferencePool()',
])
const zammVaultAbi = parseAbi([
  'function convertAndAddLiquidity(uint256 minTokenOut, uint256 minEth, uint256 minToken) returns (uint256)',
  'event LiquidityAdded(uint256 ethSwapped, uint256 tokenReceived, uint256 lpMinted)',
])

/** Every `address internal constant` a contracts source file names. */
function addressConstants(path: string): Map<string, Address> {
  const source = readFileSync(resolve(contractsDir, path), 'utf8')
  const constants = new Map<string, Address>()
  for (const m of source.matchAll(/address internal constant (\w+) = (0x[0-9a-fA-F]{40});/g))
    constants.set(m[1] as string, m[2] as Address)
  return constants
}

type LaunchReference =
  | { name: string; token: Address; via: 'v3'; pool: Address }
  | { name: string; token: Address; via: 'zamm-v0'; zamm: Address; poolId: bigint }
  | { name: string; token: Address; via: 'none' }

/**
 * The reference pools as `DeployMainnet` states them: every `<NAME>_TOKEN` constant, pinned to the
 * `<NAME>_REFERENCE_POOL` beside it, or, where it names a `<NAME>_V0_FEE_OR_HOOK` instead, to the
 * checkpoint of the token's ZAMM V0 pool against native ETH, keyed by its Coins entry; or to none.
 */
function launchReferencePools(): LaunchReference[] {
  const constants = addressConstants('script/DeployMainnet.s.sol')
  const mainnet = addressConstants('script/MainnetAddresses.sol')
  const source = readFileSync(resolve(contractsDir, 'script/DeployMainnet.s.sol'), 'utf8')
  const v0Fees = new Map<string, bigint>()
  for (const m of source.matchAll(/uint256 internal constant (\w+)_V0_FEE_OR_HOOK = (\d+);/g))
    v0Fees.set(m[1] as string, BigInt(m[2] as string))
  const targets = [...constants.keys()]
    .filter((k) => k.endsWith('_TOKEN'))
    .map((k): LaunchReference => {
      const name = k.slice(0, -'_TOKEN'.length)
      const token = constants.get(k) as Address
      const pool = constants.get(`${name}_REFERENCE_POOL`)
      if (pool) return { name, token, via: 'v3', pool }
      const fee = v0Fees.get(name)
      if (fee === undefined) return { name, token, via: 'none' }
      const coins = mainnet.get('COINS')
      const zamm = mainnet.get('ZAMM_V0')
      if (!coins || !zamm) throw new Error('MainnetAddresses names no COINS or ZAMM_V0')
      // `ZAMMPoolKey` (id0, id1, token0, token1, feeOrHook): native ETH against the token's Coins entry.
      const poolId = BigInt(
        keccak256(
          encodeAbiParameters(
            [
              { type: 'uint256' },
              { type: 'uint256' },
              { type: 'address' },
              { type: 'address' },
              { type: 'uint256' },
            ],
            [0n, BigInt(token), zeroAddress, coins, fee],
          ),
        ),
      )
      return { name, token, via: 'zamm-v0', zamm, poolId }
    })
  if (targets.length !== 5)
    throw new Error(`DeployMainnet names ${targets.length} launch tokens, the rehearsal expects 5`)
  return targets
}

/** The innermost revert a call raised, decoded against `abi`, or `undefined` if it succeeded. */
async function revertOf(to: Address, data: Hex): Promise<string | undefined> {
  try {
    await publicClient.call({ account: EXECUTOR, to, data })
    return undefined
  } catch (err) {
    // The revert data sits on the innermost error that carries it; anything else is a failure.
    const raw =
      err instanceof BaseError
        ? err.walk((e) => typeof (e as { data?: unknown }).data === 'string')
        : undefined
    const data = (raw as { data?: Hex } | undefined)?.data
    return data ? decodeErrorResult({ abi: convertAbi, data }).errorName : String(err)
  }
}

/** Sends a vault's convert, gas estimated first, and returns the `LiquidityAdded` it emitted. */
async function convertOnce(
  step: string,
  vault: Address,
  data: Hex,
  abi: typeof vaultAbi | typeof zammVaultAbi,
) {
  const estimate = await publicClient.estimateGas({ account: EXECUTOR, to: vault, data })
  const receipt = await send(step, EXECUTOR, vault, data, 0n, (estimate * 3n) / 2n)
  const added = receipt.logs
    .filter((l) => l.address.toLowerCase() === vault.toLowerCase())
    .flatMap((l) => {
      try {
        return [decodeEventLog({ abi, data: l.data, topics: l.topics })]
      } catch {
        return []
      }
    })
    .find((e) => e.eventName === 'LiquidityAdded')
  if (!added) throw new Error(`${step}: the convert emitted no LiquidityAdded`)
  return { receipt, args: added.args as Record<string, bigint> }
}

/**
 * The reference pools are pinned by the deploy itself, so this reads each launch target's pin back off
 * the registry against the pool `DeployMainnet` names, then has every launch Uni vault take 0.05 ETH and
 * convert once. A pinned target's vault must buy and add liquidity; an unpinned one's convert must
 * revert `NoReferencePool`, the state the runbook says it launches in. A target priced from a ZAMM pool
 * has its ZAMM vault convert once too, since that vault reads the same checkpoint.
 */
async function referencePoolsAndConverts(record: DeployRecord) {
  const vaults = JSON.parse(record.vaults) as {
    address: Address
    type: string
    alignmentToken: Address
    targetId: number
  }[]
  const pins: Record<string, unknown>[] = []
  for (const t of launchReferencePools()) {
    const vaultOf = (type: string) => {
      const v = vaults.find(
        (v) => v.type === type && v.alignmentToken.toLowerCase() === t.token.toLowerCase(),
      )
      if (!v) throw new Error(`the record has no ${t.name} ${type} vault`)
      return v
    }
    const uni = vaultOf('UNIv4')
    const ref = await publicClient.readContract({
      address: record.contracts.AlignmentRegistry,
      abi: registryAbi,
      functionName: 'getReferencePool',
      args: [BigInt(uni.targetId), t.token],
    })
    let expected: Address = zeroAddress
    if (t.via === 'v3') expected = t.pool
    if (t.via === 'zamm-v0') {
      expected = await publicClient.readContract({
        address: record.contracts.ZAMMReferenceCheckpointFactory,
        abi: checkpointFactoryAbi,
        functionName: 'checkpointOf',
        args: [t.zamm, t.poolId],
      })
      if (expected === zeroAddress)
        throw new Error(`${t.name}: the deploy created no checkpoint for its ZAMM V0 pool`)
    }
    if (ref.pool.toLowerCase() !== expected.toLowerCase())
      throw new Error(`${t.name}: the registry pins ${ref.pool}, DeployMainnet names ${expected}`)
    const kind = t.via === 'zamm-v0' ? 1 : 0
    if (t.via !== 'none' && (ref.kind !== kind || ref.twapWindow === 0))
      throw new Error(`${t.name}: pinned as kind ${ref.kind} over ${ref.twapWindow}s`)

    await send(
      `reference pools: ${t.name} Uni vault, contribution`,
      BUYER,
      uni.address,
      '0x',
      ROTATION_CONVERT_ETH,
    )
    const convertData = encodeFunctionData({
      abi: convertAbi,
      functionName: 'convertAndAddLiquidity',
      args: [1n],
    })
    const pin: Record<string, unknown> = {
      symbol: t.name,
      token: t.token,
      targetId: uni.targetId,
      pool: ref.pool,
      kind: ref.kind,
      twapWindow: ref.twapWindow,
      uniVault: uni.address,
    }
    if (t.via === 'none') {
      const reverted = await revertOf(uni.address, convertData)
      if (reverted !== 'NoReferencePool')
        throw new Error(
          `${t.name}: an unpinned vault's convert did not revert NoReferencePool (${reverted ?? 'it succeeded'})`,
        )
      pin.convert = { reverted }
      console.log(
        `✓ ${t.name}: no reference pool pinned, and its Uni vault's convert reverts NoReferencePool`,
      )
      pins.push(pin)
      continue
    }

    const lpBefore = await publicClient.readContract({
      address: uni.address,
      abi: vaultAbi,
      functionName: 'totalLPUnits',
    })
    const { receipt, args } = await convertOnce(
      `reference pools: ${t.name} Uni vault, convert`,
      uni.address,
      convertData,
      vaultAbi,
    )
    if (args.tokenReceived === 0n) throw new Error(`${t.name}: the convert bought nothing`)
    const lpAfter = await publicClient.readContract({
      address: uni.address,
      abi: vaultAbi,
      functionName: 'totalLPUnits',
    })
    if (lpAfter <= lpBefore) throw new Error(`${t.name}: the vault's LP did not grow`)
    pin.convert = {
      contributionWei: ROTATION_CONVERT_ETH.toString(),
      ethSwappedWei: String(args.ethSwapped),
      tokenReceived: String(args.tokenReceived),
      lpUnitsBefore: lpBefore.toString(),
      lpUnitsAfter: lpAfter.toString(),
      gasUsed: receipt.gasUsed.toString(),
    }
    console.log(
      `✓ ${t.name}: reference pool ${ref.pool} pinned by the deploy, and its Uni vault converted once`,
    )

    if (t.via === 'zamm-v0') {
      const zammVault = vaultOf('ZAMM')
      await send(
        `reference pools: ${t.name} ZAMM vault, contribution`,
        BUYER,
        zammVault.address,
        '0x',
        ROTATION_CONVERT_ETH,
      )
      const zammConvert = await convertOnce(
        `reference pools: ${t.name} ZAMM vault, convert`,
        zammVault.address,
        encodeFunctionData({
          abi: zammVaultAbi,
          functionName: 'convertAndAddLiquidity',
          args: [1n, 0n, 0n],
        }),
        zammVaultAbi,
      )
      if (zammConvert.args.tokenReceived === 0n)
        throw new Error(`${t.name}: the ZAMM vault's convert bought nothing`)
      if (zammConvert.args.lpMinted === 0n)
        throw new Error(`${t.name}: the ZAMM vault's convert minted no LP`)
      pin.zammVault = zammVault.address
      pin.zammConvert = {
        contributionWei: ROTATION_CONVERT_ETH.toString(),
        ethSwappedWei: String(zammConvert.args.ethSwapped),
        tokenReceived: String(zammConvert.args.tokenReceived),
        lpMinted: String(zammConvert.args.lpMinted),
        gasUsed: zammConvert.receipt.gasUsed.toString(),
      }
      console.log(`✓ ${t.name}: its ZAMM vault converted once off the same checkpoint`)
    }
    pins.push(pin)
  }
  return pins
}

/** `ValidateMainnet.run()` against the fork: the message it failed with, or `undefined` when green. */
function runValidator(env: NodeJS.ProcessEnv): string | undefined {
  try {
    execFileSync('forge', ['script', 'script/ValidateMainnet.s.sol', '--rpc-url', rpcUrl], {
      cwd: contractsDir,
      stdio: 'pipe',
      env,
    })
    return undefined
  } catch (err) {
    // forge prints the revert reason to stderr and the trace to stdout.
    const { stdout, stderr } = err as { stdout?: Buffer; stderr?: Buffer }
    const out = `${String(stdout ?? '')}${String(stderr ?? '')}`
    return /script failed: (.*)/.exec(out)?.[1]?.trim() ?? 'failed with no message'
  }
}

/**
 * The read-only validator the live deploy is checked with after launch (`ValidateMainnet`), run here
 * against the state the rehearsal leaves: it must read green. Then the validator is shown to read
 * red, once per thing it checks, each on a fork altered in one place and reverted afterwards with
 * `evm_snapshot` / `evm_revert`:
 *
 *   - registry: the MasterRegistry proxy's implementation slot cleared;
 *   - presets:  NICHE's rung moved to HYPE's, the change the preset-ladder fix undid;
 *   - owners:   one contract's ownership handed from the Timelock to an outside address;
 *   - acquirer: one roster vault moved back onto the deploy's first acquirer, a rotation that left a
 *               vault behind.
 *
 * The alterations are fork-only writes made as the Timelock by impersonation; nothing in them is a
 * procedure. A red that does not name what was altered fails the rehearsal, as does a green one.
 */
async function validateDeploy(record: DeployRecord, timelock: Address) {
  const env = {
    ...forgeEnv,
    DEPLOY_RECORD: resolve(recordDir, 'mainnet.json'),
    TIMELOCK_ADDRESS: timelock,
  }
  console.log('\n▶ forge script script/ValidateMainnet.s.sol')
  const green = runValidator(env)
  if (green !== undefined)
    throw new Error(`ValidateMainnet reads the rehearsed deploy red: ${green}`)
  console.log('✓ ValidateMainnet reads the rehearsed deploy green')

  const uniVaults = (JSON.parse(record.vaults) as { address: Address; type: string }[]).filter(
    (v) => v.type === 'UNIv4',
  )
  const leftBehind = uniVaults[uniVaults.length - 1]
  if (!leftBehind) throw new Error('the record has no Uni vault')
  const asTimelock = (to: Address, data: Hex) => async () => {
    await testClient.setBalance({ address: timelock, value: parseEther('1') })
    const hash = await walletClient.sendTransaction({ account: timelock, to, data, chain })
    const receipt = await publicClient.waitForTransactionReceipt({ hash })
    if (receipt.status !== 'success') throw new Error(`alteration ${hash} reverted`)
  }
  const alterations: { name: string; expect: RegExp; alter: () => Promise<void> }[] = [
    {
      name: 'registry: the MasterRegistry proxy points at no implementation',
      expect: /^MasterRegistry: the proxy points at no implementation/,
      alter: () =>
        testClient.setStorageAt({
          address: record.contracts.MasterRegistry,
          index: IMPLEMENTATION_SLOT,
          value: `0x${'00'.repeat(32)}`,
        }),
    },
    {
      name: "presets: NICHE carries HYPE's rung",
      expect: /^preset 0: unitPerNFT is not the shipped rung/,
      alter: asTimelock(
        record.contracts.LaunchManager,
        encodeFunctionData({
          abi: parseAbi([
            'function setPreset(uint256 presetId, (uint256 targetETH, uint256 unitPerNFT, uint256 liquidityReserveBps, address curveComputer, bool active) preset)',
          ]),
          functionName: 'setPreset',
          args: [
            0n,
            {
              targetETH: parseEther('5'),
              unitPerNFT: 1000n,
              liquidityReserveBps: 1000n,
              curveComputer: record.contracts.CurveParamsComputer,
              active: true,
            },
          ],
        }),
      ),
    },
    {
      name: 'owners: CurveParamsComputer handed to an outside address',
      expect: /^CurveParamsComputer: owned by 0x[0-9a-fA-F]{40}, not the Timelock/,
      alter: asTimelock(
        record.contracts.CurveParamsComputer,
        encodeFunctionData({
          abi: parseAbi(['function transferOwnership(address)']),
          functionName: 'transferOwnership',
          args: [labelAddress('fork-rehearsal.outsider')],
        }),
      ),
    },
    {
      name: "acquirer: one Uni vault left on the deploy's first acquirer",
      expect: /: left on another acquirer$/,
      alter: asTimelock(
        record.factories.UNI,
        encodeFunctionData({
          abi: parseAbi(['function setVaultAcquirer(address vault, address acquirer)']),
          functionName: 'setVaultAcquirer',
          args: [leftBehind.address, record.contracts.RouteAcquirer],
        }),
      ),
    },
  ]

  const reds: { alteration: string; validatorSaid: string }[] = []
  for (const a of alterations) {
    const id = await testClient.snapshot()
    try {
      await a.alter()
      const said = runValidator(env)
      if (said === undefined)
        throw new Error(`ValidateMainnet reads green on a fork where ${a.name}`)
      if (!a.expect.test(said))
        throw new Error(
          `ValidateMainnet reads red where ${a.name}, but for another reason: ${said}`,
        )
      reds.push({ alteration: a.name, validatorSaid: said })
      console.log(`✓ red where ${a.name}: ${said}`)
    } finally {
      await testClient.revert({ id })
    }
  }
  const after = runValidator(env)
  if (after !== undefined) throw new Error(`ValidateMainnet reads red after the reverts: ${after}`)
  console.log('✓ green again once every alteration is reverted')
  return { green: true, redOnAlteredFork: reds }
}

async function main(): Promise<void> {
  // The live record, if the launch has committed one: `DeployMainnet` writes to its path, so it is
  // lifted out for the deploy step and put back the moment the rehearsal's record is moved out, on
  // every exit path.
  const liveRecord = existsSync(LIVE_RECORD) ? readFileSync(LIVE_RECORD) : undefined
  const restoreLiveRecord = () => {
    if (liveRecord && !existsSync(LIVE_RECORD)) writeFileSync(LIVE_RECORD, liveRecord)
  }
  process.on('exit', restoreLiveRecord)
  if (existsSync(recordDir) && !flag('overwrite')) {
    throw new Error(`${relative(repoRoot, recordDir)} exists; pass --overwrite to replace it`)
  }

  if (!process.env.MAINNET_RPC_URL && existsSync(resolve(repoRoot, '.env'))) {
    for (const line of readFileSync(resolve(repoRoot, '.env'), 'utf8').split('\n')) {
      const m = /^\s*MAINNET_RPC_URL\s*=\s*"?([^"\s]+)"?\s*$/.exec(line)
      if (m) process.env.MAINNET_RPC_URL = m[1]
    }
  }
  const upstream = process.env.MAINNET_RPC_URL
  if (!upstream)
    throw new Error('MAINNET_RPC_URL not set (export it or add it to the repo-root .env)')
  if (!(await portIsFree()))
    throw new Error(`something already answers on ${rpcUrl}; pick another --port`)

  const deployer = solidityLiteral(
    'script/SepoliaSalts.sol',
    /address internal constant DEPLOYER = (0x[0-9a-fA-F]{40});/,
    'the deployer',
  ) as Address
  const safe = solidityLiteral(
    'script/DeployMainnet.s.sol',
    /cfg\.safe = (0x[0-9a-fA-F]{40});/,
    'the governance Safe',
  ) as Address
  const commit = execFileSync('git', ['rev-parse', 'HEAD'], {
    cwd: repoRoot,
    encoding: 'utf8',
  }).trim()
  const dirty =
    execFileSync('git', ['status', '--porcelain'], { cwd: repoRoot, encoding: 'utf8' }).trim() !==
    ''

  console.log('🌐 starting anvil: mainnet fork, chain id 1, mainnet code-size limit')
  const anvil = startAnvil(upstream)
  const stop = () => {
    if (!keepFork) anvil.kill('SIGTERM')
  }
  process.on('exit', stop)
  process.on('SIGINT', () => process.exit(130))

  let deployRecord: DeployRecord | undefined
  let forkBlockNumber = 0n
  const startedAt = new Date().toISOString()
  try {
    await waitForRpc()
    const chainId = await publicClient.getChainId()
    if (chainId !== 1) throw new Error(`the fork reports chain ${chainId}, expected 1`)
    forkBlockNumber = await publicClient.getBlockNumber()
    const baseFee = (await publicClient.getBlock()).baseFeePerGas ?? 0n

    console.log('══════════════════════════════════════════════════════════')
    console.log('MAINNET FORK REHEARSAL')
    console.log(
      `  fork       : ${rpcUrl} at block ${forkBlockNumber}, base fee ${formatEther(baseFee, 'gwei')} gwei`,
    )
    console.log(`  commit     : ${commit}${dirty ? ' (working tree dirty)' : ''}`)
    console.log(`  deployer   : ${deployer} (impersonated)`)
    console.log(`  safe       : ${safe} (impersonated as the Timelock's proposer)`)
    console.log(
      `  tithe      : ${titheOn ? 'switched on through governance before the graduation' : 'left off'}`,
    )
    console.log('══════════════════════════════════════════════════════════')

    // ── Preflight, as launch day's (Sepolia §3): nonce 0, the salt set unspent ──
    const nonce = await publicClient.getTransactionCount({ address: deployer })
    if (nonce !== 0)
      throw new Error(
        `the deployer's mainnet nonce is ${nonce}, not 0; since the launch, fork a block before its first transaction (--fork-block)`,
      )
    const saltSource = readFileSync(resolve(contractsDir, 'script/SepoliaSalts.sol'), 'utf8')
    const registryAddrs = [...saltSource.matchAll(/=> (0x[0-9a-fA-F]{40})/g)].map(
      (m) => m[1] as Address,
    )
    for (const a of registryAddrs) {
      if (((await publicClient.getCode({ address: a })) ?? '0x') !== '0x') {
        throw new Error(`${a} already holds code on mainnet; the salt set is spent`)
      }
    }
    console.log(`✓ preflight: deployer nonce 0, ${registryAddrs.length} registry addresses empty`)

    await testClient.setBalance({ address: deployer, value: DEPLOYER_FUNDING })
    for (const a of [safe, CREATOR, BUYER, EXECUTOR])
      await testClient.setBalance({ address: a, value: parseEther('20') })
    console.log(
      `✓ funded the deployer with ${formatEther(DEPLOYER_FUNDING)} ETH (the runbook's launch funding)`,
    )

    // ── 1. DeployMainnet ──
    if (liveRecord) rmSync(LIVE_RECORD)
    try {
      broadcast('script/DeployMainnet.s.sol', deployer)
    } finally {
      if (existsSync(LIVE_RECORD)) {
        mkdirSync(recordDir, { recursive: true })
        const raw = JSON.parse(readFileSync(LIVE_RECORD, 'utf8')) as Record<string, unknown>
        writeFileSync(
          resolve(recordDir, 'mainnet.json'),
          `${JSON.stringify(stamp(raw, forkBlockNumber), null, 2)}\n`,
        )
        rmSync(LIVE_RECORD)
        console.log(
          `✓ moved the deploy record to ${relative(repoRoot, recordDir)}/mainnet.json, stamped`,
        )
      }
      restoreLiveRecord()
      if (liveRecord) console.log('✓ put the live record back where the deploy wrote')
    }
    ledger('DeployMainnet', broadcastLog('DeployMainnet.s.sol'))
    deployRecord = JSON.parse(
      readFileSync(resolve(recordDir, 'mainnet.json'), 'utf8'),
    ) as DeployRecord
    const record = deployRecord

    // ── 2. DeployTimelock ──
    broadcast('script/DeployTimelock.s.sol', deployer, [], { ...forgeEnv, SAFE_ADDRESS: safe })
    const timelockLog = broadcastLog('DeployTimelock.s.sol')
    ledger('DeployTimelock', timelockLog)
    const timelock = timelockLog.receipts.find((r) => r.contractAddress)?.contractAddress as
      | Address
      | undefined
    if (!timelock) throw new Error('DeployTimelock created no contract')
    const delay = await publicClient.readContract({
      address: timelock,
      abi: timelockAbi,
      functionName: 'minDelay',
    })
    if (delay !== MAINNET_TIMELOCK_DELAY)
      throw new Error(
        `the Timelock's delay is ${delay}s, not the mainnet ${MAINNET_TIMELOCK_DELAY}s`,
      )
    console.log(`✓ Timelock at ${timelock}, delay ${delay}s`)

    // ── 3. Phase 1, as the Timelock ──
    const safeOwnable = [
      record.contracts.ProtocolTreasury,
      record.contracts.FeaturedQueueManager,
      record.contracts.QueryAggregator,
      record.contracts.GlobalMessageRegistry,
      record.contracts.ComponentRegistry,
      record.contracts.AlignmentRegistry,
      record.contracts.MasterRegistry,
    ]
    await governed(
      'MigrateOwnership phase 1',
      safe,
      timelock,
      safeOwnable.map((to) => ({
        to,
        data: encodeFunctionData({
          abi: parseAbi(['function requestOwnershipHandover()']),
          functionName: 'requestOwnershipHandover',
        }),
      })),
    )
    for (const a of safeOwnable) {
      const expires = await publicClient.readContract({
        address: a,
        abi: ownableAbi,
        functionName: 'ownershipHandoverExpiresAt',
        args: [timelock],
      })
      if (expires === 0n) throw new Error(`phase 1: no handover request from the Timelock on ${a}`)
    }
    console.log(
      `✓ phase 1: the Timelock holds a handover request on all ${safeOwnable.length} SafeOwnableUUPS contracts`,
    )

    // ── 4. Phase 2 as the deployer, then verify() ──
    const migrate = migrationEnv(record, timelock)
    broadcast('script/MigrateOwnership.s.sol', deployer, [], migrate)
    ledger('MigrateOwnership phase 2', broadcastLog('MigrateOwnership.s.sol'))
    forge(
      ['script', 'script/MigrateOwnership.s.sol', '--sig', 'verify()', '--rpc-url', rpcUrl],
      migrate,
    )

    // ── 5. The ownership sweep ──
    //
    // verify() asserts the contracts it was told about. This asks every contract the deploy created,
    // which is how a contract the record leaves out is caught.
    // Keyed lowercase: forge's log writes addresses lowercase and the record checksums them, so a
    // mixed-case set would count one contract twice.
    const created = new Set<Address>()
    const add = (a: string) => created.add(a.toLowerCase() as Address)
    // CREATE transactions and the contracts created inside any transaction; a CALL's
    // `contractAddress` is its target, which the deploy did not create.
    for (const t of broadcastLog('DeployMainnet.s.sol').transactions) {
      if (t.transactionType.startsWith('CREATE') && t.contractAddress) add(t.contractAddress)
      for (const c of t.additionalContracts ?? []) add(c.address)
    }
    for (const a of Object.values(record.contracts)) if (BigInt(a) !== 0n) add(a)
    for (const a of Object.values(record.factories)) if (BigInt(a) !== 0n) add(a)
    const registryOwners: Record<string, Address | undefined> = {}
    for (const name of REGISTRIES) registryOwners[name] = await ownerOf(record.contracts[name])
    // The UUPS implementations behind the proxies are MigrateOwnership's stated exclusion: their
    // owner powers are unreachable (`upgradeToAndCall` is `onlyProxy`) and they hold no state.
    const implementations = new Set<string>()
    for (const a of created) {
      const slot = await publicClient.getStorageAt({ address: a, slot: IMPLEMENTATION_SLOT })
      if (slot && BigInt(slot) !== 0n) implementations.add(`0x${slot.slice(-40)}`.toLowerCase())
    }
    const stillDeployer: Address[] = []
    let swept = 0
    for (const a of created) {
      if (implementations.has(a)) continue
      swept++
      if ((await ownerOf(a))?.toLowerCase() === deployer.toLowerCase()) stillDeployer.push(a)
    }
    const badRegistries = REGISTRIES.filter(
      (n) => registryOwners[n]?.toLowerCase() !== timelock.toLowerCase(),
    )
    if (badRegistries.length > 0)
      throw new Error(`registry owner is not the Timelock: ${badRegistries.join(', ')}`)
    console.log(`✓ all ${REGISTRIES.length} registries are owned by the Timelock`)
    if (stillDeployer.length > 0) {
      console.error(
        `✗ ${stillDeployer.length} contract(s) the deploy created are still owned by the deployer:`,
      )
      for (const a of stillDeployer) console.error(`    ${a}`)
    } else {
      console.log(
        `✓ none of the ${swept} contracts the deploy created (less ${created.size - swept} proxy implementations) is still owned by the deployer`,
      )
    }

    // ── 6. The tithe, through governance ──
    if (titheOn) {
      await governed('alignment tithe on', safe, timelock, [
        {
          to: record.contracts.ModuleUniV4Deployer,
          data: encodeFunctionData({
            abi: parseAbi(['function setAlignmentHookFactory(address)']),
            functionName: 'setAlignmentHookFactory',
            args: [record.contracts.UniTitheHookFactory],
          }),
        },
      ])
      forge(
        ['script', 'script/EnableAlignmentTithe.s.sol', '--sig', 'verify()', '--rpc-url', rpcUrl],
        {
          ...forgeEnv,
          MODULE_UNIV4_DEPLOYER: record.contracts.ModuleUniV4Deployer,
          COMPONENT_REGISTRY: record.contracts.ComponentRegistry,
        },
      )
    }

    // ── 7. The collections ──
    const statePath = resolve(recordDir, 'collections.json')
    const collectionsEnv = {
      ...forgeEnv,
      REHEARSAL_RECORD: resolve(recordDir, 'mainnet.json'),
      REHEARSAL_STATE: statePath,
      REHEARSAL_CREATOR: CREATOR,
      REHEARSAL_BUYER: BUYER,
    }
    broadcast(
      'script/ForkRehearsalCollections.s.sol',
      CREATOR,
      ['--sig', 'create()'],
      collectionsEnv,
    )
    ledger('collections: create', broadcastLog('ForkRehearsalCollections.s.sol', 'create()'))
    await testClient.increaseTime({ seconds: 120 })
    await testClient.mine({ blocks: 1 })
    console.log('  [FORK ONLY] crossed the bonding open time with evm_increaseTime')
    // The graduation deploys the tithe hook at a CREATE2 salt mined from a block-derived offset, so
    // the gas it needs varies from block to block: forge's default limit (the simulated use x1.3),
    // taken one block early, has been seen to starve the hook's creation. 4x covers the scan.
    broadcast(
      'script/ForkRehearsalCollections.s.sol',
      CREATOR,
      ['--sig', 'exercise()', '--gas-estimate-multiplier', '400'],
      collectionsEnv,
    )
    ledger(
      'collections: mint, withdraw, buy out, graduate',
      broadcastLog('ForkRehearsalCollections.s.sol', 'exercise()'),
    )
    const collections = JSON.parse(readFileSync(statePath, 'utf8')) as Record<string, unknown>
    // The script's figures come from its own simulation. The residual is read back off the chain
    // after the broadcast too, and the two must agree.
    const module = record.contracts.ModuleUniV4Deployer
    const coin = collections.erc404 as Address
    const chainEth = await publicClient.getBalance({ address: module })
    const chainCoin = await publicClient.readContract({
      address: coin,
      abi: parseAbi(['function balanceOf(address) view returns (uint256)']),
      functionName: 'balanceOf',
      args: [module],
    })
    collections.moduleEthResidualOnChain = chainEth.toString()
    collections.moduleCoinResidualOnChain = chainCoin.toString()
    if (
      chainEth.toString() !== collections.moduleEthResidual ||
      chainCoin.toString() !== collections.moduleCoinResidual
    ) {
      throw new Error(
        `A-C5: the chain reads ${chainEth} wei / ${chainCoin} coin in the module, the simulation said otherwise`,
      )
    }
    console.log(
      `✓ A-C5 read back off the chain: the module holds ${chainEth} wei and ${chainCoin} coin`,
    )

    // ── 8. The acquirer rotation ──
    const acquirerRotation = await rotateAcquirer(record, safe, timelock, deployer)

    // ── 9. The reference pools, and a convert on every launch Uni vault ──
    const referencePools = await referencePoolsAndConverts(record)

    // ── 10. The post-launch validator ──
    const validation = await validateDeploy(record, timelock)

    // ── The record ──
    const deployerSpent = DEPLOYER_FUNDING - (await publicClient.getBalance({ address: deployer }))
    const deployerSteps = ['DeployMainnet', 'DeployTimelock', 'MigrateOwnership phase 2']
    const deployerGas = gasLedger
      .filter((g) => deployerSteps.includes(g.step))
      .reduce((s, g) => s + g.gas, 0n)
    const deployerTxs = gasLedger
      .filter((g) => deployerSteps.includes(g.step))
      .reduce((s, g) => s + g.txs, 0)
    const rehearsal = {
      forkRehearsal: {
        channel: 'mainnet-fork',
        note: 'Fork only. Nothing here was broadcast to mainnet.',
      },
      startedAt,
      finishedAt: new Date().toISOString(),
      commit,
      workingTreeDirty: dirty,
      forkBlock: forkBlockNumber.toString(),
      forkBaseFeeWei: baseFee.toString(),
      deployer,
      safe,
      timelock,
      titheOn,
      registryOwners,
      ownershipSweep: {
        contractsCreated: created.size,
        proxyImplementationsExcluded: created.size - swept,
        swept,
      },
      contractsStillOwnedByDeployer: stillDeployer,
      gas: {
        steps: gasLedger.map((g) => ({ ...g, gas: g.gas.toString() })),
        deployer: {
          txs: deployerTxs,
          gas: deployerGas.toString(),
          spentAtForkBaseFeeWei: deployerSpent.toString(),
          at1GweiEth: formatEther(deployerGas * 10n ** 9n),
          at30GweiEth: formatEther(deployerGas * 30n * 10n ** 9n),
        },
        total: gasLedger.reduce((s, g) => s + g.gas, 0n).toString(),
      },
      collections,
      acquirerRotation,
      referencePools,
      validation,
    }
    writeFileSync(resolve(recordDir, 'rehearsal.json'), `${JSON.stringify(rehearsal, null, 2)}\n`)
    rmSync(statePath)
    console.log(`\n✓ record written to ${relative(repoRoot, recordDir)}/`)
    console.log(
      `  deployer: ${deployerTxs} tx, ${deployerGas} gas (${formatEther(deployerGas * 30n * 10n ** 9n)} ETH at 30 gwei)`,
    )

    if (stillDeployer.length > 0) {
      throw new Error(
        `${stillDeployer.length} contract(s) left owned by the deployer after the handover`,
      )
    }
    console.log('\nREHEARSAL GREEN')
  } finally {
    stop()
  }
}

main().then(
  () => {
    if (keepFork) console.log(`fork left running on ${rpcUrl} (--keep-fork); stop it with kill`)
  },
  (err: unknown) => {
    console.error(err instanceof Error ? `\n✗ ${err.message}` : err)
    if (keepFork) console.error(`fork left running on ${rpcUrl} (--keep-fork) for inspection`)
    process.exit(1)
  },
)
