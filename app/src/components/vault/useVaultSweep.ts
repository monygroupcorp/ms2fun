/**
 * useVaultSweep — what the sweep panel needs to know about a Uniswap V4 liquidity vault's convert.
 *
 * The vault's pending ETH, and the registry reference its convert prices against (`useV4Reference`,
 * which both this and the claim/harvest surfaces read from). Records come from the chain, not this
 * browser, so everyone on a team sweeping one vault sees the same progress.
 */
import { useCallback } from 'react'
import { useReadContract } from 'wagmi'
import { forkChainId } from '../../lib/addresses'
import { vaultSweepAbi } from '../../lib/vaults/vaultSweepAbi'
import { useV4Reference, type SweepReference } from './useV4Reference'

export type { SweepReference }

export interface VaultSweepState {
  pendingEth: bigint | undefined
  reference: SweepReference
  refetch: () => void
}

export function useVaultSweep(vault: `0x${string}`, enabled: boolean): VaultSweepState {
  const { data: pendingEth, refetch: refetchPending } = useReadContract({
    address: vault,
    abi: vaultSweepAbi,
    chainId: forkChainId,
    functionName: 'totalPendingETH',
    query: { enabled },
  })

  const { reference, refetch: refetchReference } = useV4Reference(vault, enabled)

  const refetch = useCallback(() => {
    void refetchPending()
    refetchReference()
  }, [refetchPending, refetchReference])

  return { pendingEth, reference, refetch }
}
