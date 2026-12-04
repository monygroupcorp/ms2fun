/**
 * CreatorAdminPanel — WithdrawRow must warn, before a withdraw whose 19% vault cut would round
 * under the liquidity vaults' 0.001 ETH intake floor, that the cut will be held for retry and
 * that retry itself fails until held cuts clear the floor. Without the warning the creator sees
 * only a plain "withdrawn — confirmed." and has no way to know a 19% slice never reached the
 * vault at all.
 */
import { cleanup, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { WithdrawRow } from './CreatorAdminPanel'

const INSTANCE = '0x1111111111111111111111111111111111111111' as const

const readState = vi.hoisted(() => ({
  totalProceeds: undefined as bigint | undefined,
  totalWithdrawn: undefined as bigint | undefined,
}))

vi.mock('../useCollectionChain', () => ({
  useCollectionChainId: () => 1337,
  useCollectionAddresses: () => ({}),
}))

vi.mock('../../useCollection', () => ({ useCollection: () => ({ data: undefined }) }))
vi.mock('../../useCollectionMetadata', () => ({ useCollectionMetadata: () => undefined }))
vi.mock('../useClaimVaultFeesGate', () => ({
  useClaimVaultFeesGate: () => ({ recheck: vi.fn() }),
}))
vi.mock('../../../lib/metadata', () => ({ collectionToDataUri: () => '' }))
vi.mock('../ArtPointerNotice', () => ({ ArtPointerNotice: () => null }))
vi.mock('../../../lib/collection/allowlistConfig', () => ({
  buildAllowlistFromPaste: vi.fn(),
  buildAllowlistFromUri: vi.fn(),
  isAllowlistBuildError: () => false,
  patchAllowlistRow: vi.fn(),
  toMerkleConfig: vi.fn(),
}))
vi.mock('../../../lib/merkle', () => ({ NO_QTY_SCALE: 0n }))
vi.mock('./gatingMint', () => ({ hasGatingModule: () => false }))
vi.mock('../../ui/useOwnerGate', () => ({ useOwnerGate: () => ({ isOwner: true }) }))
vi.mock('../useEditions', () => ({ useEditions: () => ({ data: [], refetch: vi.fn() }) }))

vi.mock('../../ui/useTxAction', () => ({
  useTxAction: () => ({
    send: vi.fn(),
    reset: vi.fn(),
    state: 'idle',
    isBusy: false,
    hash: undefined,
    reason: undefined,
  }),
}))

vi.mock('../../../generated/contracts', () => ({
  erc1155InstanceAbi: [],
  masterRegistryV1Abi: [],
  merkleGatingModuleAbi: [],
  useReadErc1155InstanceAgentDelegationEnabled: () => ({ data: undefined }),
  useReadErc1155InstanceGatingModule: () => ({ data: undefined }),
  useReadErc1155InstancePendingVaultCut: () => ({ data: undefined, refetch: vi.fn() }),
  useReadErc1155InstanceTotalProceeds: () => ({
    data: readState.totalProceeds,
    refetch: vi.fn(),
  }),
  useReadErc1155InstanceTotalWithdrawn: () => ({
    data: readState.totalWithdrawn,
    refetch: vi.fn(),
  }),
}))

afterEach(() => {
  cleanup()
  readState.totalProceeds = undefined
  readState.totalWithdrawn = undefined
})

describe('WithdrawRow — vault cut stranding warning', () => {
  it('warns when the full withdrawable balance would strand its 19% vault cut', () => {
    // 5_200_000_000_000_000n (0.0052 ETH) * 19 / 100 = 988_000_000_000_000n, under the vault's
    // 0.001 ETH intake floor.
    readState.totalProceeds = 5_200_000_000_000_000n
    readState.totalWithdrawn = 0n
    render(<WithdrawRow instance={INSTANCE} />)

    const warning = screen.getByTestId('erc1155-withdraw-vault-cut-warning').textContent ?? ''
    expect(warning).toContain('0.001 ETH minimum')
    expect(warning).toContain('held for retry')
    expect(warning.toLowerCase()).toContain('retry fails until held cuts reach')
  })

  it('does not warn once the withdrawable balance clears the floor', () => {
    readState.totalProceeds = 1_000_000_000_000_000_000n // 1 ETH
    readState.totalWithdrawn = 0n
    render(<WithdrawRow instance={INSTANCE} />)

    expect(screen.queryByTestId('erc1155-withdraw-vault-cut-warning')).toBeNull()
  })

  it('does not warn while the balance is still loading (nothing parsed yet)', () => {
    render(<WithdrawRow instance={INSTANCE} />)

    expect(screen.queryByTestId('erc1155-withdraw-vault-cut-warning')).toBeNull()
  })
})
