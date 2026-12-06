import { createPublicClient, createWalletClient, http, parseAbi, type Address, type Chain as ViemChain } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'
import { mainnet, sepolia } from 'viem/chains'
import type { Chain, Hex } from './keeper'

const CHECKPOINT_ABI = parseAbi([
  'function record(bytes32 poolId) returns (bool written)',
  'function latest(bytes32 poolId) view returns ((uint32 timestamp, int24 tick, int56 tickWeightCumulative, uint32 weightCumulative) newest, uint16 count)',
])

const CHAINS: Record<number, ViemChain> = { [mainnet.id]: mainnet, [sepolia.id]: sepolia }

export interface ChainEnv {
  RPC_URL?: string
  KEEPER_PRIVATE_KEY?: string
  CHECKPOINT?: string
  CHAIN_ID?: string
}

/** The keeper's chain over one RPC, signing with the keeper's own key. */
export function viemChain(env: ChainEnv): Chain {
  if (!env.RPC_URL) throw new Error('RPC_URL is not set')
  if (!env.KEEPER_PRIVATE_KEY) throw new Error('KEEPER_PRIVATE_KEY is not set')
  if (!env.CHECKPOINT || !/^0x[0-9a-fA-F]{40}$/.test(env.CHECKPOINT)) throw new Error('CHECKPOINT is not an address')
  const chain = CHAINS[Number(env.CHAIN_ID ?? mainnet.id)]
  if (!chain) throw new Error(`CHAIN_ID ${env.CHAIN_ID} is not one this keeper knows`)

  const checkpoint = env.CHECKPOINT as Address
  const account = privateKeyToAccount(env.KEEPER_PRIVATE_KEY as Hex)
  const transport = http(env.RPC_URL)
  const pub = createPublicClient({ chain, transport })
  const wallet = createWalletClient({ chain, transport, account })

  return {
    async now() {
      return Number((await pub.getBlock({ blockTag: 'latest' })).timestamp)
    },
    async baseFee() {
      return (await pub.getBlock({ blockTag: 'latest' })).baseFeePerGas ?? 0n
    },
    async latest(pool) {
      const [newest, count] = await pub.readContract({
        address: checkpoint,
        abi: CHECKPOINT_ABI,
        functionName: 'latest',
        args: [pool],
      })
      return { timestamp: newest.timestamp, count }
    },
    async record(pool) {
      // Simulating first turns a revert (an uninitialised pool) into an error here rather than a paid failure.
      const { request } = await pub.simulateContract({
        address: checkpoint,
        abi: CHECKPOINT_ABI,
        functionName: 'record',
        args: [pool],
        account,
      })
      // The fee cap is twice the base fee: what is paid is the base fee plus the tip, so the headroom costs
      // nothing and keeps the record from waiting out a few rising blocks. The nonce is the confirmed one,
      // so a record still pending from the last run is replaced at today's fees instead of queued behind.
      const [block, tip, nonce] = await Promise.all([
        pub.getBlock({ blockTag: 'latest' }),
        pub.estimateMaxPriorityFeePerGas(),
        pub.getTransactionCount({ address: account.address, blockTag: 'latest' }),
      ])
      const pending = await pub.getTransactionCount({ address: account.address, blockTag: 'pending' })
      // A replacement needs a higher tip than the transaction it replaces.
      const maxPriorityFeePerGas = pending > nonce ? tip * 2n : tip
      const maxFeePerGas = (block.baseFeePerGas ?? 0n) * 2n + maxPriorityFeePerGas
      return wallet.writeContract({
        address: checkpoint,
        abi: CHECKPOINT_ABI,
        functionName: 'record',
        args: [pool],
        gas: request.gas,
        nonce,
        maxFeePerGas,
        maxPriorityFeePerGas,
      })
    },
    async balance() {
      return pub.getBalance({ address: account.address })
    },
  }
}
