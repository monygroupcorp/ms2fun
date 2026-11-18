/**
 * `pnpm release:point <cid>` — the contract-steered replacement for "open the gwei.domains dapp,
 * paste the CID, sign" repeated once per managed name (see
 * `contracts/script/PublishFrontendRegistryRelease.s.sol` and
 * `docs/SEPOLIA-DEPLOY-RUNBOOK.md` §7.3). `FrontendRegistry.publishRelease` points every ENS node it
 * manages at the given CID in one call, so this wraps one broadcast instead of one wallet signature
 * per name.
 *
 * What it does NOT remove: the registry must already be deployed
 * (`DeployFrontendRegistrySepolia.s.sol`), its managed nodes must already be approved with the
 * resolver's own per-name approval call — ENS's own authorization step, which no contract can
 * perform for itself — and the broadcast below is still a real signature, from whichever keystore
 * account owns the registry.
 *
 * Run (from `app/`):
 *
 *   SEPOLIA_RPC_URL=<rpc> FRONTEND_REGISTRY_ACCOUNT=<keystore> \
 *   pnpm release:point <cid> [--version <v>] [--notes <text>] [--broadcast]
 *
 * Without `--broadcast` this only prints the command it would run and the contenthash it computed —
 * `forge script` simulates and signs nothing. `FRONTEND_REGISTRY` (the proxy address) defaults to
 * `contracts/deployments/sepolia-frontend-registry.json`'s `proxy` field; override it if that record
 * is stale.
 */
import { execFileSync } from 'node:child_process'
import { existsSync, readFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { CID } from 'multiformats/cid'

const here = dirname(fileURLToPath(import.meta.url))
const appDir = resolve(here, '..')
const contractsDir = resolve(appDir, '../contracts')
const deploymentRecordPath = resolve(contractsDir, 'deployments/sepolia-frontend-registry.json')

/** multicodec table code point for "ipfs-ns" — the ENSIP-7 namespace this registry's content hashes
 * are encoded under. See https://github.com/multiformats/multicodec/blob/master/table.csv. */
export const IPFS_NS_CODE = 0xe3

/** multiformats unsigned-varint: 7 payload bits per byte, MSB set while more bytes follow. */
export function encodeVarint(value: number): Uint8Array {
  if (!Number.isInteger(value) || value < 0) {
    throw new Error(`encodeVarint: not a non-negative integer: ${value}`)
  }
  const bytes: number[] = []
  let remaining = value
  while (remaining >= 0x80) {
    bytes.push((remaining & 0x7f) | 0x80)
    remaining >>>= 7
  }
  bytes.push(remaining)
  return Uint8Array.from(bytes)
}

/** ENSIP-7 `contenthash`, `ipfs-ns` namespace: `varint(0xe3) ++ <raw CID bytes>`. */
export function encodeIpfsContenthash(cid: string): `0x${string}` {
  const parsed = CID.parse(cid)
  const prefix = encodeVarint(IPFS_NS_CODE)
  return `0x${Buffer.concat([Buffer.from(prefix), Buffer.from(parsed.bytes)]).toString('hex')}`
}

function requireEnv(name: string): string {
  const value = process.env[name]
  if (!value) throw new Error(`release:point: ${name} is required (see this file's header comment)`)
  return value
}

function option(name: string): string | undefined {
  const index = process.argv.indexOf(`--${name}`)
  return index === -1 ? undefined : process.argv[index + 1]
}

function defaultVersion(): string {
  const sha = execFileSync('git', ['rev-parse', '--short', 'HEAD'], { cwd: appDir })
    .toString()
    .trim()
  return `commit-${sha}`
}

function defaultFrontendRegistry(): string | undefined {
  if (!existsSync(deploymentRecordPath)) return undefined
  const record = JSON.parse(readFileSync(deploymentRecordPath, 'utf-8'))
  return typeof record.proxy === 'string' ? record.proxy : undefined
}

async function main(): Promise<void> {
  const cid = process.argv[2]
  if (!cid || cid.startsWith('--')) {
    console.error('usage: pnpm release:point <cid> [--version <v>] [--notes <text>] [--broadcast]')
    process.exit(1)
  }

  const registry = process.env.FRONTEND_REGISTRY ?? defaultFrontendRegistry()
  if (!registry) {
    throw new Error(
      'release:point: FRONTEND_REGISTRY is not set and contracts/deployments/sepolia-frontend-registry.json ' +
        'has no proxy field — deploy the registry first (DeployFrontendRegistrySepolia.s.sol)',
    )
  }

  const contentHash = encodeIpfsContenthash(cid)
  const version = option('version') ?? defaultVersion()
  const notes = option('notes') ?? ''
  const broadcast = process.argv.includes('--broadcast')
  const rpcUrl = requireEnv('SEPOLIA_RPC_URL')
  const account = requireEnv('FRONTEND_REGISTRY_ACCOUNT')

  console.log(`release:point: cid ${cid}`)
  console.log(`release:point: contenthash ${contentHash}`)
  console.log(`release:point: registry ${registry}`)
  console.log(`release:point: version ${version}`)

  const args = [
    'script',
    'script/PublishFrontendRegistryRelease.s.sol',
    '--rpc-url',
    rpcUrl,
    '--account',
    account,
  ]
  if (broadcast) args.push('--broadcast')
  else console.log('release:point: simulating only — pass --broadcast to sign and send')

  execFileSync('forge', args, {
    cwd: contractsDir,
    stdio: 'inherit',
    env: {
      ...process.env,
      FRONTEND_REGISTRY: registry,
      CONTENT_HASH: contentHash,
      VERSION: version,
      NOTES: notes,
    },
  })
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  await main()
}
