/**
 * Helpers for the walk specs (`walk-*.spec.ts`): each one drives a manifest step's writes through the
 * page and holds the chain to account for every click.
 *
 * `sends` is the unit of a walk. It clicks a control and requires that a transaction was mined from
 * it and succeeded — not that a success label appeared, which a panel can render without the write
 * it describes. On the fork anvil mines one transaction per block, so the block after the click is
 * the one the page sent.
 */
import type { Locator } from '@playwright/test'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import {
  createPublicClient,
  createTestClient,
  encodeFunctionData,
  http,
  parseAbi,
  parseEther,
  zeroAddress,
  type Address,
  type Hex,
} from 'viem'
import { expect, ANVIL_RPC, ledgerSettled, TEST_ACCOUNT } from './anvilWallet'

export const forkChain = {
  id: 1337,
  name: 'anvil-fork',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [ANVIL_RPC] } },
} as const

export const client = createPublicClient({ chain: forkChain, transport: http(ANVIL_RPC) })
export const testClient = createTestClient({
  mode: 'anvil',
  chain: forkChain,
  transport: http(ANVIL_RPC),
})

const deployment = JSON.parse(
  readFileSync(
    fileURLToPath(new URL('../../src/config/local-deployment.json', import.meta.url)),
    'utf8',
  ),
) as { deployBlock: number; contracts: Record<string, Address> }

/** The deploy-generated frontend config: every address the app itself reads. */
export const deployed = deployment.contracts

/** ADR-0010 Tier 1B log-scan floor — never fromBlock: 0n (chain genesis on a mainnet fork). */
export const deployBlock = BigInt(deployment.deployBlock)

type SeedVault = { address: Address; type: string; targetId: number }
const seedVaults = JSON.parse(
  (
    JSON.parse(
      readFileSync(
        fileURLToPath(new URL('../../../contracts/deployments/anvil.json', import.meta.url)),
        'utf8',
      ),
    ) as { vaults: string }
  ).vaults,
) as SeedVault[]

/** A vault the deploy seeded, by family (`UNIv4`, `ZAMM`, `AaveEndowment`) and target id: target
 *  1 is MS2, target 2 is CULT. */
export function seedVault(type: string, targetId: number): Address {
  const hit = seedVaults.find((v) => v.type === type && v.targetId === targetId)
  if (!hit) throw new Error(`no seeded ${type} vault for target ${targetId}`)
  return hit.address
}

/** Click `control` and require that the page sent a transaction and the fork mined it successfully. */
export async function sends(control: Locator): Promise<void> {
  const before = await client.getBlockNumber({ cacheTime: 0 })
  await control.click({ timeout: 20_000 })
  await expect
    .poll(() => client.getBlockNumber({ cacheTime: 0 }), { timeout: 20_000 })
    .toBeGreaterThan(before)
  await ledgerSettled()
  const block = await client.getBlock({ blockNumber: before + 1n })
  for (const hash of block.transactions) {
    const receipt = await client.getTransactionReceipt({ hash })
    expect(receipt.status, `transaction ${hash} sent from the page`).toBe('success')
  }
}

/** A fresh address no earlier run has touched. */
export function freshAddress(): Address {
  const salt = BigInt(Date.now()) * 1000n + BigInt(Math.floor(Math.random() * 1000))
  return `0x${(0xe2en * 2n ** 140n + salt).toString(16).padStart(40, '0')}` as Address
}

/**
 * Plant, at a fresh address, a contract that answers every call with one 32-byte word: `word`.
 * It stands in where a walk needs a contract nobody has registered yet — a factory whose
 * `protocol()` is set, a vault whose alignment token is a target's — or a token whose transfer
 * succeeds. The registry and treasury calls the walk makes against it are the real ones.
 */
export async function plantStub(word: Address | bigint): Promise<Address> {
  const at = freshAddress()
  const hex = typeof word === 'bigint' ? word.toString(16) : word.slice(2)
  // PUSH32 word · PUSH1 0 · MSTORE · PUSH1 32 · PUSH1 0 · RETURN
  const code = `0x7f${hex.padStart(64, '0')}60005260206000f3` as const
  await testClient.setCode({ address: at, bytecode: code })
  return at
}

const liquidityVaultAbi = parseAbi([
  'function vaultType() view returns (string)',
  'function zRouter() view returns (address)',
  'function alignmentToken() view returns (address)',
  'function totalPendingETH() view returns (uint256)',
  'function pendingETH() view returns (uint256)',
  'function v4PoolKey() view returns (address, address, uint24, int24, address)',
  'function getPoolKey() view returns ((uint256 id0, uint256 id1, address token0, address token1, uint256 feeOrHook))',
  'function convertAndAddLiquidity(uint256 minOutTarget)',
  'function convertAndAddLiquidity(uint256 minTokenOut, uint256 minEth, uint256 minToken)',
  'function harvest(uint256 minEthOut)',
  'function swapV4(address to, bool exactOut, uint24 swapFee, int24 tickSpace, address tokenIn, address tokenOut, uint256 swapAmount, uint256 amountLimit, uint256 deadline) payable',
  'function swapVZ(address to, bool exactOut, uint256 feeOrHook, address tokenIn, address tokenOut, uint256 idIn, uint256 idOut, uint256 swapAmount, uint256 amountLimit, uint256 deadline) payable',
])

/** An off-app transaction, which must mine and succeed. */
async function offApp(from: Address, to: Address, data: Hex, value = 0n): Promise<void> {
  const hash = await testClient.sendUnsignedTransaction({ from, to, data, value })
  expect((await client.waitForTransactionReceipt({ hash })).status, `off-app call to ${to}`).toBe(
    'success',
  )
}

/**
 * Make a liquidity vault earn real LP fees, off the page, the way the live network does: a keeper
 * converts whatever is pending into the vault's position (`convertAndAddLiquidity` has no app
 * control — the manifest names it a keeper's call), then a trader who is not a benefactor buys the
 * alignment token through the vault's own pool, which is what LP fees are. The vault then holds fee
 * growth nobody has collected, so every write that pays out of it — a benefactor's claim, an
 * instance's claimVaultFees/claimAllFees, the protocol and community cuts — has something real to pay.
 *
 * Buys only: on the fork CULT's pools sit a little under the reference TWAP, and a buy lifts them
 * toward it, so the vault's own token→ETH sale clears its oracle floor. A Uni-V4 vault collects on a
 * claim only once a day, so the chain is moved a day on; a ZAMM vault books fees by `harvest`, which
 * the keeper calls (it is permissionless and, like the convert, has no app control).
 */
export async function earnVaultFees(vault: Address, buyEth = '0.2'): Promise<void> {
  const read = <T>(functionName: string) =>
    client.readContract({
      address: vault,
      abi: liquidityVaultAbi,
      functionName,
    } as never) as Promise<T>
  const isUni = (await read<string>('vaultType')) === 'UniswapV4LP'
  const [router, token] = await Promise.all([
    read<Address>('zRouter'),
    read<Address>('alignmentToken'),
  ])

  const pending = await read<bigint>(isUni ? 'totalPendingETH' : 'pendingETH')
  if (pending > 0n) {
    await offApp(
      TEST_ACCOUNT,
      vault,
      isUni
        ? encodeFunctionData({
            abi: liquidityVaultAbi,
            functionName: 'convertAndAddLiquidity',
            args: [1n],
          })
        : encodeFunctionData({
            abi: liquidityVaultAbi,
            functionName: 'convertAndAddLiquidity',
            args: [1n, 0n, 0n],
          }),
    )
  }

  const trader = freshAddress()
  const amount = parseEther(buyEth)
  await testClient.setBalance({ address: trader, value: amount + parseEther('1') })
  const { timestamp } = await client.getBlock()
  if (isUni) {
    const [, , fee, tickSpacing] =
      await read<[Address, Address, number, number, Address]>('v4PoolKey')
    await offApp(
      trader,
      router,
      encodeFunctionData({
        abi: liquidityVaultAbi,
        functionName: 'swapV4',
        args: [trader, false, fee, tickSpacing, zeroAddress, token, amount, 0n, timestamp + 3600n],
      }),
      amount,
    )
    await testClient.increaseTime({ seconds: 24 * 3600 + 1 })
    await testClient.mine({ blocks: 1 })
  } else {
    const key = await read<{ feeOrHook: bigint }>('getPoolKey')
    await offApp(
      trader,
      router,
      encodeFunctionData({
        abi: liquidityVaultAbi,
        functionName: 'swapVZ',
        // Not type(uint256).max: zRouter reads that deadline as "route to the hookless zAMM".
        args: [
          trader,
          false,
          key.feeOrHook,
          zeroAddress,
          token,
          0n,
          0n,
          amount,
          0n,
          timestamp + 3600n,
        ],
      }),
      amount,
    )
    await testClient.mine({ blocks: 1 })
    await offApp(
      TEST_ACCOUNT,
      vault,
      encodeFunctionData({ abi: liquidityVaultAbi, functionName: 'harvest', args: [0n] }),
    )
  }
}
