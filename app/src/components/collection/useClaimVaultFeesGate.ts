/**
 * Whether an instance's `claimVaultFees()` would pay right now, for the creator panels' claim row.
 *
 * The instance forwards to its vault's `claimFees()` and reverts `NoFeesToClaim` when nothing came
 * back. The vault reverts first in the common cases: `NoShares` while the instance's delivered cut
 * has not been converted into shares yet, and `NoFeesToClaim` while the position has earned nothing
 * since its last claim. None of that is visible from a read the app can trust — a Uni vault collects
 * fresh pool fees inside the claim itself, so a zero claimable read does not mean a zero claim — so
 * the row asks the chain directly: it simulates the claim as the connected owner and greys the
 * button only when the simulation REVERTS. A simulation that could not run at all (no wallet, an RPC
 * hiccup) leaves the button live; hiding a claim that would pay is the worse mistake.
 */
import { BaseError, ContractFunctionRevertedError, type Abi } from 'viem'
import { useAccount, useSimulateContract } from 'wagmi'
import { useCollectionChainId } from './useCollectionChain'

/** The vault-side reverts that bubble through `claimVaultFees`, so the simulation can name them. */
const vaultClaimErrors = [
  { type: 'error', name: 'NoShares', inputs: [] },
  { type: 'error', name: 'NoFeesToClaim', inputs: [] },
] as const satisfies Abi

export const NO_SHARES_HINT =
  'nothing to claim yet — this collection’s vault cut becomes vault shares at the vault’s next conversion'
export const NO_FEES_HINT =
  'nothing to claim yet — the vault pays from trading fees its pool has earned since the last claim'

/** The reason a simulated claim reverted, or undefined when it did not revert (or never ran). */
export function claimBlockedReason(error: unknown): string | undefined {
  if (!(error instanceof BaseError)) return undefined
  const revert = error.walk((e) => e instanceof ContractFunctionRevertedError)
  if (!(revert instanceof ContractFunctionRevertedError)) return undefined
  const name = revert.data?.errorName
  if (name === 'NoShares') return NO_SHARES_HINT
  if (name === 'NoFeesToClaim') return NO_FEES_HINT
  return name ? `the claim would fail right now (${name})` : 'the claim would fail right now'
}

export function useClaimVaultFeesGate(
  instance: `0x${string}`,
  abi: Abi,
): { blockedReason: string | undefined; recheck: () => void } {
  const chainId = useCollectionChainId()
  const { address } = useAccount()
  const sim = useSimulateContract({
    address: instance,
    abi: [...abi, ...vaultClaimErrors],
    functionName: 'claimVaultFees',
    account: address,
    chainId,
    query: { enabled: address !== undefined },
  })
  return {
    blockedReason: claimBlockedReason(sim.error),
    recheck: () => {
      void sim.refetch()
    },
  }
}
