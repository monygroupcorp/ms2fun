/**
 * The keeper against a real checkpoint on a mainnet fork, through the same `viemChain` the worker uses.
 * Skipped unless a fork is named:
 *
 *   anvil --fork-url <mainnet rpc> --port 8597
 *   forge create src/peripherals/V4PriceCheckpoint.sol:V4PriceCheckpoint --broadcast \
 *     --rpc-url http://127.0.0.1:8597 --private-key <anvil key> \
 *     --constructor-args 0x000000000004444c5dc75cB358380D2e3dE08A90
 *   KEEPER_FORK_RPC=http://127.0.0.1:8597 KEEPER_FORK_CHECKPOINT=<deployed address> pnpm test
 *
 * It runs the keeper once per simulated minute until the checkpoint's ring has wrapped, then reads the
 * hour the MS2 reference averages over. The gas it prints is what one record costs once the ring is full,
 * which is the keeper's running cost. A second test checks the fee cap against this same chain: a real
 * base fee read back, a cap below it skipping the call, and a cap above it recording.
 */
import { createPublicClient, http, parseAbi, type Address } from 'viem'
import { describe, expect, it } from 'vitest'
import { viemChain } from './chain'
import { MAX_RECORD_WEIGHT, tick, type Hex } from './keeper'

// The worker's types carry no Node globals; vitest runs this file under Node.
declare const process: { env: Record<string, string | undefined> }

const RPC = process.env.KEEPER_FORK_RPC
const CHECKPOINT = process.env.KEEPER_FORK_CHECKPOINT as Address | undefined
const MS2_POOL = '0xba85ae125f0da0e2c553db71525a16ba681b54ac9dce314c62b18f51ff197d33' as Hex
// Anvil's second default account; the fork funds it.
const KEEPER_KEY = '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d'

const ABI = parseAbi([
  'function consult(bytes32 poolId, uint32 window) view returns (int24 meanTick, uint32 weight)',
  'event Checkpointed(bytes32 indexed poolId, int24 tick, uint32 timestamp)',
])

describe.skipIf(!RPC || !CHECKPOINT)('keeper on a mainnet fork', () => {
  it('keeps the MS2 pool recorded within 300s through a full ring, and the hour reads', async () => {
    const pub = createPublicClient({ transport: http(RPC) })
    const rpc = (method: string, params: unknown[] = []) =>
      pub.request({ method: method as 'eth_chainId', params: params as never })
    const chain = viemChain({ RPC_URL: RPC, KEEPER_PRIVATE_KEY: KEEPER_KEY, CHECKPOINT, CHAIN_ID: '1' })
    const cfg = { pools: [MS2_POOL], recordAfter: 150, minBalanceWei: 0n }

    const times: number[] = []
    const gas: bigint[] = []
    for (let minute = 0; times.length < 150; minute++) {
      const [outcome] = await tick(cfg, chain)
      expect(outcome.outcome).not.toBe('failed')
      await rpc('evm_mine')
      if (outcome.outcome === 'recorded') {
        const receipt = await pub.waitForTransactionReceipt({ hash: outcome.tx })
        expect(receipt.status).toBe('success')
        const block = await pub.getBlock({ blockNumber: receipt.blockNumber })
        times.push(Number(block.timestamp))
        gas.push(receipt.gasUsed)
      }
      await rpc('evm_increaseTime', [60])
    }

    let widest = 0
    for (let i = 1; i < times.length; i++) widest = Math.max(widest, times[i] - times[i - 1])
    expect(widest).toBeLessThanOrEqual(MAX_RECORD_WEIGHT)

    await rpc('evm_mine')
    const [, weight] = await pub.readContract({
      address: CHECKPOINT!,
      abi: ABI,
      functionName: 'consult',
      args: [MS2_POOL, 3600],
    })
    // Every record in the hour stood under the cap, so the hour reads at full weight.
    expect(weight).toBeGreaterThanOrEqual(3600)

    const wrapped = gas.slice(145)
    console.log(
      JSON.stringify({
        records: times.length,
        widestGapSeconds: widest,
        firstRecordGas: gas[0].toString(),
        ringFillingGas: gas[10].toString(),
        ringFullGas: wrapped.map(String),
        hourWeight: weight,
      }),
    )
  }, 600_000)

  it('reads a real base fee, skips a due record below it, and records above it', async () => {
    const chain = viemChain({ RPC_URL: RPC, KEEPER_PRIVATE_KEY: KEEPER_KEY, CHECKPOINT, CHAIN_ID: '1' })
    const real = await chain.baseFee()
    expect(real).toBeGreaterThan(0n)

    const [low] = await tick({ pools: [MS2_POOL], recordAfter: 0, minBalanceWei: 0n, maxBaseFeeWei: 1n }, chain)
    expect(low).toMatchObject({ outcome: 'feeCapped', capWei: '1' })

    const [high] = await tick(
      { pools: [MS2_POOL], recordAfter: 0, minBalanceWei: 0n, maxBaseFeeWei: real * 10n },
      chain,
    )
    expect(high.outcome).toBe('recorded')
  }, 60_000)
})
