/**
 * useV4Reference — which registry reference prices a vault's swaps, and, for a V4 one (kind 2),
 * whether its checkpoint can price a read right now and the recent records behind that answer.
 *
 * Extracted out of `useVaultSweep` so more than the sweep panel can read the same state: a claim or
 * a harvest marks a cold V4 reference exactly the way a sweep does (`ReferenceQuote.v4Ready`, shared
 * by `UniAlignmentVault.claimFees`/`claimFeesAsDelegate` and `ZAMMAlignmentVault.harvest`), so the
 * same warm-up computation belongs wherever the app shows a benefactor what a collect just did — not
 * only on the sweep panel that triggers a convert.
 *
 * `alignmentToken()`/`alignmentTargetId()` answer identically on both liquidity families (both
 * implement `IAlignmentVault`), so the same two reads work on a Uni or a ZAMM vault; only the sweep
 * itself (`convertAndAddLiquidity`) differs between them, and that stays local to `useVaultSweep`.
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

export interface V4ReferenceState {
  reference: SweepReference
  refetch: () => void
}

export function useV4Reference(
  vault: `0x${string}` | undefined,
  enabled: boolean,
): V4ReferenceState {
  const on = enabled && vault !== undefined
  const at = { address: vault, abi: vaultSweepAbi, chainId: forkChainId } as const
  const { data: token } = useReadContract({
    ...at,
    functionName: 'alignmentToken',
    query: { enabled: on },
  })
  const { data: targetId } = useReadContract({
    ...at,
    functionName: 'alignmentTargetId',
    query: { enabled: on },
  })

  const refArgs =
    token !== undefined && targetId !== undefined ? ([targetId, token] as const) : undefined
  const { data: ref } = useReadAlignmentRegistryV1GetReferencePool({
    address: forkAddresses.AlignmentRegistryV1,
    chainId: forkChainId,
    args: refArgs,
    query: { enabled: on && refArgs !== undefined },
  })
  const isV4 = ref !== undefined && ref.pool !== ZERO_ADDRESS && ref.kind === V4_REFERENCE
  const { data: leg } = useReadAlignmentRegistryV1GetV4ReferenceLeg({
    address: forkAddresses.AlignmentRegistryV1,
    chainId: forkChainId,
    args: refArgs,
    query: { enabled: on && isV4 },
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
      enabled: on && isV4 && poolId !== undefined,
      retry: false,
      refetchInterval: POLL_MS,
    },
  })

  const client = usePublicClient({ chainId: forkChainId })
  const records = useQuery({
    queryKey: ['v4-checkpoint-records', forkChainId, ref?.pool, poolId],
    enabled: on && isV4 && poolId !== undefined && client !== undefined,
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
    void refetchConsult()
    void refetchRecords()
  }, [refetchConsult, refetchRecords])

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

  return { reference, refetch }
}
