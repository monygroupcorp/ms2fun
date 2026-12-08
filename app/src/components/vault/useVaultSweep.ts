/**
 * useVaultSweep — what the sweep panel needs to know about a Uniswap V4 liquidity vault's convert.
 *
 * The vault's pending ETH, and the registry reference its convert prices against. For a V4 reference
 * (kind 2) it also reads whether the checkpoint can price a convert right now (`consult`), and the
 * checkpoint's recent records (`Checkpointed` events for the pool) so the panel can plan the sweeps
 * still needed. Records come from the chain, not this browser, so everyone on a team sweeping one
 * vault sees the same progress.
 */
import { useCallback } from 'react'
import { useQuery } from '@tanstack/react-query'
import { usePublicClient, useReadContract } from 'wagmi'
import {
  useReadAlignmentRegistryV1GetReferencePool,
  useReadAlignmentRegistryV1GetV4ReferenceLeg,
} from '../../generated/contracts'
import { forkAddresses, forkChainId } from '../../lib/addresses'
import { vaultSweepAbi } from '../../lib/vaults/vaultSweepAbi'
import { v4CheckpointAbi } from '../../lib/vaults/v4CheckpointAbi'
import { MAX_RECORD_WEIGHT } from '../../lib/vaults/v4Warmup'

const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000'
/** `AlignmentRegistryV1.V4_REFERENCE`. */
const V4_REFERENCE = 2
/** How often a warming reference is re-read: well under the five minutes between sweeps. */
const POLL_MS = 15_000
/**
 * Blocks of `Checkpointed` history to read: about three hours at mainnet's twelve seconds, which
 * covers any window the registry accepts plus the record a read may start from.
 */
const HISTORY_BLOCKS = 900n

export type SweepReference =
  | { kind: 'loading' }
  | { kind: 'unpinned' }
  | { kind: 'oracle' }
  | {
      kind: 'v4'
      checkpoint: `0x${string}`
      poolId: `0x${string}` | undefined
      twapWindow: number
      /** Undefined until the read lands. */
      readyNow: boolean | undefined
      /** Record timestamps (unix seconds) from the recent history; undefined until it loads. */
      records: number[] | undefined
    }

export interface VaultSweepState {
  pendingEth: bigint | undefined
  reference: SweepReference
  refetch: () => void
}

export function useVaultSweep(vault: `0x${string}`, enabled: boolean): VaultSweepState {
  const at = { address: vault, abi: vaultSweepAbi, chainId: forkChainId } as const
  const { data: pendingEth, refetch: refetchPending } = useReadContract({
    ...at,
    functionName: 'totalPendingETH',
    query: { enabled },
  })
  const { data: token } = useReadContract({
    ...at,
    functionName: 'alignmentToken',
    query: { enabled },
  })
  const { data: targetId } = useReadContract({
    ...at,
    functionName: 'alignmentTargetId',
    query: { enabled },
  })

  const refArgs =
    token !== undefined && targetId !== undefined ? ([targetId, token] as const) : undefined
  const { data: ref } = useReadAlignmentRegistryV1GetReferencePool({
    address: forkAddresses.AlignmentRegistryV1,
    chainId: forkChainId,
    args: refArgs,
    query: { enabled: enabled && refArgs !== undefined },
  })
  const isV4 = ref !== undefined && ref.pool !== ZERO_ADDRESS && ref.kind === V4_REFERENCE
  const { data: leg } = useReadAlignmentRegistryV1GetV4ReferenceLeg({
    address: forkAddresses.AlignmentRegistryV1,
    chainId: forkChainId,
    args: refArgs,
    query: { enabled: enabled && isV4 },
  })
  const poolId = leg?.poolId
  const twapWindow = ref?.twapWindow ?? 0

  const consult = useReadContract({
    address: ref?.pool,
    abi: v4CheckpointAbi,
    functionName: 'consult',
    args: poolId !== undefined ? [poolId, twapWindow] : undefined,
    chainId: forkChainId,
    query: {
      enabled: enabled && isV4 && poolId !== undefined,
      retry: false,
      refetchInterval: POLL_MS,
    },
  })

  const client = usePublicClient({ chainId: forkChainId })
  const records = useQuery({
    queryKey: ['v4-checkpoint-records', forkChainId, ref?.pool, poolId],
    enabled: enabled && isV4 && poolId !== undefined && client !== undefined,
    refetchInterval: POLL_MS,
    queryFn: async () => {
      const latest = await client!.getBlockNumber()
      const logs = await client!.getLogs({
        address: ref!.pool,
        event: v4CheckpointAbi[1],
        args: { poolId: poolId! },
        fromBlock: latest > HISTORY_BLOCKS ? latest - HISTORY_BLOCKS : 0n,
        toBlock: latest,
      })
      const block = await client!.getBlock({ blockNumber: latest })
      // Only records that can still reach a read matter; anything older reads the same as none.
      const oldest = Number(block.timestamp) - twapWindow - 2 * MAX_RECORD_WEIGHT
      return logs.map((l) => Number(l.args.timestamp ?? 0)).filter((t) => t >= oldest)
    },
  })

  const { refetch: refetchConsult } = consult
  const { refetch: refetchRecords } = records
  const refetch = useCallback(() => {
    void refetchPending()
    void refetchConsult()
    void refetchRecords()
  }, [refetchPending, refetchConsult, refetchRecords])

  let reference: SweepReference
  if (ref === undefined) reference = { kind: 'loading' }
  else if (ref.pool === ZERO_ADDRESS) reference = { kind: 'unpinned' }
  else if (!isV4) reference = { kind: 'oracle' }
  else
    reference = {
      kind: 'v4',
      checkpoint: ref.pool,
      poolId,
      twapWindow,
      readyNow: consult.isSuccess ? true : consult.isError ? false : undefined,
      records: records.data,
    }

  return { pendingEth, reference, refetch }
}
