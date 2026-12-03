/**
 * CreatorAdminPanel — claim vault fees gating.
 *
 * `claimVaultFees()` forwards to the alignment vault's own `claimFees()`, which reverts
 * `NoShares()` when this instance holds no shares in the vault, and `NoFeesToClaim()` when its
 * crystallized position has nothing to pay. Before this fix the "claim fees" button was always
 * enabled, so a creator whose instance had neither could press it and watch a transaction revert
 * with "claim failed — try again" — a doomed send, not a real offer. The button must instead read
 * the vault's own `getBenefactorShares`/`calculateClaimableAmount` and disable itself with a stated
 * reason under either condition, only sending when both are known to be nonzero.
 */
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, expect, test, vi } from 'vitest'
import { CreatorAdminPanel } from './CreatorAdminPanel'

vi.mock('../../ui/useOwnerGate', () => ({
  useOwnerGate: () => ({
    isOwner: true,
    owner: '0x1111111111111111111111111111111111111111',
    connected: '0x1111111111111111111111111111111111111111',
  }),
}))

vi.mock('../useEditions', () => ({ useEditions: () => ({ data: [], refetch: vi.fn() }) }))

vi.mock('../../useCollection', () => ({
  useCollection: () => ({ data: { metadataURI: 'ipfs://placeholder' } }),
}))
vi.mock('../../useCollectionMetadata', () => ({ useCollectionMetadata: () => undefined }))

vi.mock('../useCollectionChain', () => ({
  useCollectionChainId: () => 1,
  useCollectionAddresses: () => ({
    MasterRegistryV1: '0x4444444444444444444444444444444444444444',
  }),
}))

const mockInvalidateQueries = vi.hoisted(() => vi.fn())
vi.mock('@tanstack/react-query', () => ({
  useQueryClient: () => ({ invalidateQueries: mockInvalidateQueries }),
  // ArtPointerNotice probes the art pointer through react-query; the panel mounts it as part of
  // the full creator-actions section, so it must resolve. An idle query is enough here — none of
  // these tests assert on its content.
  useQuery: () => ({ data: undefined, isPending: false }),
}))

const mockWriteContract = vi.hoisted(() => vi.fn())
const VAULT = '0x5555555555555555555555555555555555555555' as const

// The row's own position reads — `getBenefactorShares` / `calculateClaimableAmount` against the
// vault, in that order. Per-test fixtures point this at whatever the row should see.
const mockPositionRead = vi.hoisted(() =>
  vi.fn<() => { shares: bigint | undefined; claimable: bigint | undefined }>(() => ({
    shares: undefined,
    claimable: undefined,
  })),
)

vi.mock('wagmi', () => ({
  useWriteContract: () => ({
    writeContract: mockWriteContract,
    data: undefined,
    isPending: false,
    isError: false,
    error: null,
    reset: vi.fn(),
  }),
  useWaitForTransactionReceipt: () => ({
    isLoading: false,
    isSuccess: false,
    isError: false,
    error: null,
    data: undefined,
  }),
  useReadContracts: () => {
    const { shares, claimable } = mockPositionRead()
    return {
      data: [
        shares === undefined ? { status: 'pending' } : { status: 'success', result: shares },
        claimable === undefined ? { status: 'pending' } : { status: 'success', result: claimable },
      ],
    }
  },
}))

vi.mock('../../../generated/contracts', () => ({
  erc1155InstanceAbi: [],
  masterRegistryV1Abi: [],
  merkleGatingModuleAbi: [],
  useReadErc1155InstanceAgentDelegationEnabled: () => ({ data: true, refetch: vi.fn() }),
  useReadErc1155InstanceGatingModule: () => ({ data: undefined }),
  useReadErc1155InstancePendingVaultCut: () => ({ data: 0n, refetch: vi.fn() }),
  useReadErc1155InstanceTotalProceeds: () => ({ data: 0n, refetch: vi.fn() }),
  useReadErc1155InstanceTotalWithdrawn: () => ({ data: 0n, refetch: vi.fn() }),
  useReadErc1155InstanceVault: () => ({ data: VAULT }),
}))

const INSTANCE = '0x2222222222222222222222222222222222222222' as const

afterEach(() => {
  cleanup()
  mockWriteContract.mockReset()
  mockPositionRead.mockReset()
  mockPositionRead.mockReturnValue({ shares: undefined, claimable: undefined })
})

test('no shares: claim fees is disabled, says why, and never sends the doomed transaction', () => {
  mockPositionRead.mockReturnValue({ shares: 0n, claimable: 100n })
  render(<CreatorAdminPanel instance={INSTANCE} />)
  const button = screen.getByTestId('erc1155-claim-fees')
  expect(button).toBeDisabled()
  expect(screen.getByText(/no shares in the vault yet/i)).toBeInTheDocument()
  fireEvent.click(button)
  expect(mockWriteContract).not.toHaveBeenCalled()
})

test('shares but nothing to pay: claim fees is disabled and says there is nothing to claim yet', () => {
  mockPositionRead.mockReturnValue({ shares: 5n, claimable: 0n })
  render(<CreatorAdminPanel instance={INSTANCE} />)
  const button = screen.getByTestId('erc1155-claim-fees')
  expect(button).toBeDisabled()
  expect(screen.getByText(/no fees to claim yet/i)).toBeInTheDocument()
  fireEvent.click(button)
  expect(mockWriteContract).not.toHaveBeenCalled()
})

test('shares and a claimable position: claim fees is enabled and sends claimVaultFees', () => {
  mockPositionRead.mockReturnValue({ shares: 5n, claimable: 100n })
  render(<CreatorAdminPanel instance={INSTANCE} />)
  const button = screen.getByTestId('erc1155-claim-fees')
  expect(button).toBeEnabled()
  fireEvent.click(button)
  expect(mockWriteContract).toHaveBeenCalledTimes(1)
  expect(mockWriteContract.mock.calls[0]?.[0]).toMatchObject({
    address: INSTANCE,
    functionName: 'claimVaultFees',
  })
})

test('position still loading: claim fees stays enabled rather than blocking on a read', () => {
  mockPositionRead.mockReturnValue({ shares: undefined, claimable: undefined })
  render(<CreatorAdminPanel instance={INSTANCE} />)
  expect(screen.getByTestId('erc1155-claim-fees')).toBeEnabled()
})
