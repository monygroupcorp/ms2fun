/**
 * The creator panels' "claim fees" row (noesis/claim-fees-offered-to-revert).
 *
 * `claimVaultFees` reverts `NoShares` until the instance's vault cut has been converted into shares,
 * and `NoFeesToClaim` until the position has earned something since its last claim. The row used to
 * offer the button anyway, spend the creator's gas, and read "claim failed — try again". Each panel
 * now simulates the claim first and greys the button with the reason while it would revert — and
 * only then: a simulation that could not run leaves the claim live.
 */
import { cleanup, render, screen } from '@testing-library/react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import type { ReactNode } from 'react'
import {
  BaseError,
  ContractFunctionExecutionError,
  ContractFunctionRevertedError,
  encodeErrorResult,
  type Abi,
} from 'viem'
import { afterEach, describe, expect, test, vi } from 'vitest'
import { ClaimFeesRow } from './erc1155/CreatorAdminPanel'
import { ClaimVaultFeesRow } from './erc721/Erc721AdminPanel'
import { NO_FEES_HINT, NO_SHARES_HINT, claimBlockedReason } from './useClaimVaultFeesGate'

const INSTANCE = '0x1111111111111111111111111111111111111111' as const
const OWNER = '0x2222222222222222222222222222222222222222' as const

const errorsAbi = [
  { type: 'error', name: 'NoShares', inputs: [] },
  { type: 'error', name: 'NoFeesToClaim', inputs: [] },
  { type: 'error', name: 'Unauthorized', inputs: [] },
] as const satisfies Abi

/** The error wagmi's simulation surfaces when the claim reverts with `name`. */
function reverted(name: 'NoShares' | 'NoFeesToClaim' | 'Unauthorized'): Error {
  const cause = new ContractFunctionRevertedError({
    abi: errorsAbi,
    data: encodeErrorResult({ abi: errorsAbi, errorName: name }),
    functionName: 'claimVaultFees',
  })
  return new ContractFunctionExecutionError(cause, {
    abi: errorsAbi,
    functionName: 'claimVaultFees',
    contractAddress: INSTANCE,
  })
}

const sim = vi.hoisted(() => ({ error: null as Error | null }))

vi.mock('wagmi', async (importOriginal) => ({
  ...(await importOriginal<typeof import('wagmi')>()),
  useAccount: () => ({ isConnected: true, address: OWNER }),
  useSimulateContract: () => ({ error: sim.error, refetch: vi.fn() }),
  useWriteContract: () => ({
    writeContract: vi.fn(),
    data: undefined,
    isPending: false,
    isError: false,
    reset: vi.fn(),
  }),
  useWaitForTransactionReceipt: () => ({ isLoading: false, isSuccess: false }),
}))
vi.mock('./useCollectionChain', () => ({
  useCollectionChainId: () => 31337,
  useCollectionAddresses: () => ({}),
}))

afterEach(() => {
  cleanup()
  sim.error = null
})

function wrap(node: ReactNode) {
  return render(<QueryClientProvider client={new QueryClient()}>{node}</QueryClientProvider>)
}

describe('claimBlockedReason', () => {
  test('names the two vault reverts', () => {
    expect(claimBlockedReason(reverted('NoShares'))).toBe(NO_SHARES_HINT)
    expect(claimBlockedReason(reverted('NoFeesToClaim'))).toBe(NO_FEES_HINT)
  })
  test('any other revert still blocks, saying which', () => {
    expect(claimBlockedReason(reverted('Unauthorized'))).toContain('Unauthorized')
  })
  test('a simulation that never ran does not block', () => {
    expect(claimBlockedReason(null)).toBeUndefined()
    expect(claimBlockedReason(new BaseError('fetch failed'))).toBeUndefined()
  })
})

const panels = [
  { name: 'ERC-1155', Row: ClaimFeesRow, testId: 'erc1155-claim-fees' },
  { name: 'ERC-721', Row: ClaimVaultFeesRow, testId: 'erc721-claim-fees' },
] as const

describe.each(panels)('$name creator panel claim row', ({ Row, testId }) => {
  test('greys the claim while the instance holds no vault shares', () => {
    sim.error = reverted('NoShares')
    wrap(<Row instance={INSTANCE} />)
    expect(screen.getByTestId(testId)).toBeDisabled()
    expect(screen.getByText(NO_SHARES_HINT)).toBeInTheDocument()
  })
  test('greys the claim while the position has nothing to pay', () => {
    sim.error = reverted('NoFeesToClaim')
    wrap(<Row instance={INSTANCE} />)
    expect(screen.getByTestId(testId)).toBeDisabled()
    expect(screen.getByText(NO_FEES_HINT)).toBeInTheDocument()
  })
  test('offers the claim when the simulation passes', () => {
    wrap(<Row instance={INSTANCE} />)
    expect(screen.getByTestId(testId)).toBeEnabled()
  })
})
