/**
 * CreatorAdminPanel — withdraw row vault-cut notice.
 *
 * `withdraw(amount)` applies RevenueSplitLib's 1/19/80 split; the 19% vault leg is sent to the
 * alignment vault via `receiveContribution`, which reverts `ContributionBelowMinimum` under the
 * vault's 0.001 ETH `MIN_CONTRIBUTION` floor. The instance catches that revert and stashes the cut
 * in `pendingVaultCut` for later retry — but the retry itself reverts the same way until enough
 * stashed cuts add up to clear the floor (see goal: noesis/small-withdraw-strands-vault-cut).
 *
 * This asserts the panel tells the creator about that BEFORE they submit a withdraw whose computed
 * cut would land under the floor, computed from the same typed amount the submit button is about to
 * send — and says nothing when the cut clears the floor.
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

vi.mock('../useEditions', () => ({
  useEditions: () => ({ data: [], isPending: false, isError: false, refetch: vi.fn() }),
}))

vi.mock('../../useCollection', () => ({
  useCollection: () => ({ data: { metadataURI: 'ipfs://placeholder' } }),
}))
vi.mock('../../useCollectionMetadata', () => ({ useCollectionMetadata: () => undefined }))
// The claim-fees row simulates its claim as the connected wallet; these cases are about the
// withdraw row, so the claim is left unblocked.
vi.mock('../useClaimVaultFeesGate', () => ({
  useClaimVaultFeesGate: () => ({ blockedReason: undefined, recheck: vi.fn() }),
}))

vi.mock('../useCollectionChain', () => ({
  useCollectionChainId: () => 1,
  useCollectionAddresses: () => ({
    MasterRegistryV1: '0x4444444444444444444444444444444444444444',
  }),
}))

const mockInvalidateQueries = vi.hoisted(() => vi.fn())
vi.mock('@tanstack/react-query', () => ({
  useQueryClient: () => ({ invalidateQueries: mockInvalidateQueries }),
  useQuery: () => ({ data: undefined, isPending: false }),
}))

const mockWriteContract = vi.hoisted(() => vi.fn())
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
}))

// totalProceeds - totalWithdrawn = withdrawable; the row's default (empty field) sends this whole
// amount, so these also drive the no-input case.
const TOTAL_PROCEEDS = vi.hoisted(() => vi.fn<() => bigint>())
const TOTAL_WITHDRAWN = vi.hoisted(() => vi.fn<() => bigint>())

vi.mock('../../../generated/contracts', () => ({
  erc1155InstanceAbi: [],
  masterRegistryV1Abi: [],
  merkleGatingModuleAbi: [],
  useReadErc1155InstanceAgentDelegationEnabled: () => ({ data: false, refetch: vi.fn() }),
  useReadErc1155InstanceGatingModule: () => ({ data: undefined }),
  useReadErc1155InstancePendingVaultCut: () => ({ data: 0n, refetch: vi.fn() }),
  useReadErc1155InstanceTotalProceeds: () => ({ data: TOTAL_PROCEEDS(), refetch: vi.fn() }),
  useReadErc1155InstanceTotalWithdrawn: () => ({ data: TOTAL_WITHDRAWN(), refetch: vi.fn() }),
}))

const INSTANCE = '0x2222222222222222222222222222222222222222' as const

afterEach(() => {
  cleanup()
  mockWriteContract.mockReset()
  mockInvalidateQueries.mockReset()
  TOTAL_PROCEEDS.mockReset()
  TOTAL_WITHDRAWN.mockReset()
})

function mount() {
  TOTAL_PROCEEDS.mockReturnValue(0n)
  TOTAL_WITHDRAWN.mockReturnValue(0n)
  render(<CreatorAdminPanel instance={INSTANCE} />)
}

const NOTICE_TEST_ID = 'erc1155-withdraw-vault-cut-notice'

test('a withdraw amount whose 19% vault cut is under the 0.001 ETH minimum shows the hold-for-retry notice', () => {
  mount()
  // 0.0052 ETH * 19% = 0.000988 ETH, under the 0.001 ETH floor.
  fireEvent.change(screen.getByLabelText('withdraw amount in ETH'), { target: { value: '0.0052' } })
  const notice = screen.getByTestId(NOTICE_TEST_ID)
  expect(notice).toHaveTextContent(/held for retry/i)
  expect(notice).toHaveTextContent(/retry.*won.t succeed until held cuts add up past the minimum/i)
  expect(notice).toHaveTextContent('0.001 ETH')
})

test('a withdraw amount whose 19% vault cut clears the 0.001 ETH minimum shows no notice', () => {
  mount()
  // 0.0053 ETH * 19% = 0.001007 ETH, at/above the 0.001 ETH floor.
  fireEvent.change(screen.getByLabelText('withdraw amount in ETH'), { target: { value: '0.0053' } })
  expect(screen.queryByTestId(NOTICE_TEST_ID)).not.toBeInTheDocument()
})

test('an empty amount field (withdraw-all) is checked against the withdrawable balance, not skipped', () => {
  TOTAL_PROCEEDS.mockReturnValue(5_000_000_000_000_000n) // 0.005 ETH
  TOTAL_WITHDRAWN.mockReturnValue(0n)
  render(<CreatorAdminPanel instance={INSTANCE} />)
  // Field left empty: withdrawable (0.005 ETH) * 19% = 0.00095 ETH, under the floor.
  expect(screen.getByTestId(NOTICE_TEST_ID)).toBeInTheDocument()
})

test('a zero amount shows no notice (nothing to submit yet)', () => {
  mount()
  fireEvent.change(screen.getByLabelText('withdraw amount in ETH'), { target: { value: '0' } })
  expect(screen.queryByTestId(NOTICE_TEST_ID)).not.toBeInTheDocument()
})
