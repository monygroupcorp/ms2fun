/**
 * VaultHarvestPanel: the ZAMM-only harvest trigger, and the warm-up notice it shares with the Uni
 * claim control and the sweep panel.
 *
 * ZAMM's `claimFees` never collects fresh fees itself (unlike Uni's) — `harvest` is the only call
 * that does, and until this panel the app had no surface that sent it. The panel's own job is small:
 * render for ZAMM only, say why a cold reference would pay ETH-only, and send `harvest(1)`.
 */
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, expect, test, vi } from 'vitest'
import { VaultHarvestPanel } from './VaultHarvestPanel'
import type { SweepReference } from './useV4Reference'

const mockSend = vi.hoisted(() => vi.fn())
vi.mock('../ui/useTxAction', () => ({
  useTxAction: () => ({
    send: mockSend,
    reset: vi.fn(),
    state: 'idle',
    isBusy: false,
    hash: undefined,
    reason: undefined,
  }),
}))

const VAULT = '0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' as const
const T0 = 1_700_000_000
const CHECKPOINT = '0xcccccccccccccccccccccccccccccccccccccccc' as const
const POOL = `0x${'ba'.repeat(32)}` as const

function coldV4(): SweepReference {
  return {
    kind: 'v4',
    checkpoint: CHECKPOINT,
    poolId: POOL,
    twapWindow: 1800,
    readyNow: false,
    records: [],
  }
}

afterEach(() => {
  cleanup()
  mockSend.mockReset()
})

test('not a ZAMM vault, no panel', () => {
  render(<VaultHarvestPanel vault={VAULT} isZammLP={false} reference={undefined} now={T0} />)
  expect(screen.queryByTestId('vault-harvest')).not.toBeInTheDocument()
})

test('a ZAMM vault sends harvest(1), permissionless, no destination to choose', () => {
  render(<VaultHarvestPanel vault={VAULT} isZammLP reference={{ kind: 'oracle' }} now={T0} />)
  fireEvent.click(screen.getByTestId('vault-harvest-btn'))
  expect(mockSend).toHaveBeenCalledWith(
    expect.objectContaining({ address: VAULT, functionName: 'harvest', args: [1n] }),
  )
})

test('an unpinned reference cannot be harvested against, and says why', () => {
  render(<VaultHarvestPanel vault={VAULT} isZammLP reference={{ kind: 'unpinned' }} now={T0} />)
  expect(screen.getByTestId('vault-harvest-btn')).toBeDisabled()
  expect(screen.getByText(/no price reference pinned yet/)).toBeInTheDocument()
})

test('a cold V4 reference explains the partial payout with the same warm-up notice', () => {
  render(<VaultHarvestPanel vault={VAULT} isZammLP reference={coldV4()} now={T0} />)
  expect(screen.getByTestId('vault-reference-warmup-notice')).toHaveTextContent(
    /token side stays in the vault/,
  )
  expect(screen.getByTestId('vault-harvest-btn')).toBeEnabled()
})

test('a warm reference leaves nothing to explain', () => {
  render(
    <VaultHarvestPanel
      vault={VAULT}
      isZammLP
      reference={{
        kind: 'v4',
        checkpoint: CHECKPOINT,
        poolId: POOL,
        twapWindow: 1800,
        readyNow: true,
        records: [],
      }}
      now={T0}
    />,
  )
  expect(screen.queryByTestId('vault-reference-warmup-notice')).not.toBeInTheDocument()
})
