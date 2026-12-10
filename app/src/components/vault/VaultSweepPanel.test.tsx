/**
 * The sweep panel's view: what a sweeper is told to do next, for each kind of reference.
 *
 * The V4 case is the one that needs walking: from cold a team sends three warming sweeps five minutes
 * apart and a fourth half an hour after the first, which converts. The panel's job is to say which step
 * is next, when, and to hold the button until the step opens, so a sweeper never pays for a sweep that
 * would count for nothing.
 */
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, expect, test, vi } from 'vitest'
import { VaultSweepView, type VaultSweepViewProps } from './VaultSweepPanel'
import type { SweepReference } from './useVaultSweep'

const T0 = 1_700_000_000
const CHECKPOINT = '0xcccccccccccccccccccccccccccccccccccccccc' as const
const POOL = `0x${'ba'.repeat(32)}` as const

function v4(records: number[] | undefined, readyNow: boolean | undefined): SweepReference {
  return { kind: 'v4', checkpoint: CHECKPOINT, poolId: POOL, twapWindow: 1800, readyNow, records }
}

function view(props: Partial<VaultSweepViewProps>) {
  const onSweep = vi.fn()
  render(
    <VaultSweepView
      vaultName="MS2 vault"
      pendingEth={10n ** 16n}
      reference={{ kind: 'oracle' }}
      now={T0}
      txState="idle"
      onSweep={onSweep}
      onReset={vi.fn()}
      {...props}
    />,
  )
  return onSweep
}

afterEach(cleanup)

test('a vault priced by an oracle reference sweeps at once', () => {
  const onSweep = view({})
  expect(screen.getByTestId('vault-sweep-pending')).toHaveTextContent('0.01 ETH')
  expect(screen.queryByTestId('vault-sweep-warmup')).not.toBeInTheDocument()
  fireEvent.click(screen.getByTestId('vault-sweep-btn'))
  expect(onSweep).toHaveBeenCalledOnce()
})

test('nothing pending means no sweep to send', () => {
  view({ pendingEth: 0n })
  expect(screen.getByTestId('vault-sweep-btn')).toBeDisabled()
  expect(screen.getByText('nothing is waiting to be converted')).toBeInTheDocument()
})

test('an unpinned reference cannot convert, and says why', () => {
  view({ reference: { kind: 'unpinned' } })
  expect(screen.getByTestId('vault-sweep-btn')).toBeDisabled()
  expect(screen.getByText(/no price reference pinned yet/)).toBeInTheDocument()
})

test('a cold V4 reference lays out four sweeps, the first one now', () => {
  const onSweep = view({ reference: v4([], false) })
  expect(screen.getByTestId('vault-sweep-warmup')).toHaveTextContent('no price history yet')
  const steps = screen.getAllByTestId('vault-sweep-step')
  expect(steps).toHaveLength(4)
  expect(steps[0]).toHaveTextContent('warming sweep')
  expect(steps[0]).toHaveTextContent('now')
  expect(steps[3]).toHaveTextContent('sweep that converts')
  expect(steps[3]).toHaveTextContent('in 30:00')
  expect(screen.getByTestId('vault-sweep-window')).toBeInTheDocument()
  expect(screen.getByTestId('vault-sweep-calendar')).toBeInTheDocument()
  expect(screen.getByTestId('vault-sweep-copy')).toBeInTheDocument()

  const button = screen.getByTestId('vault-sweep-btn')
  expect(button).toHaveTextContent('send warming sweep')
  fireEvent.click(button)
  expect(onSweep).toHaveBeenCalledOnce()
})

test('between steps the button waits for the next one, with a countdown', () => {
  view({ reference: v4([T0], false), now: T0 + 120 })
  expect(screen.getAllByTestId('vault-sweep-step')).toHaveLength(3)
  expect(screen.getByTestId('vault-sweep-btn')).toBeDisabled()
  expect(screen.getByText(/the next sweep opens at .* \(in 3:00\)/)).toBeInTheDocument()
})

test('a stale V4 history is named as stale and planned from cold', () => {
  const lastWeek = T0 - 7 * 24 * 3600
  view({ reference: v4([lastWeek], false) })
  expect(screen.getByTestId('vault-sweep-warmup')).toHaveTextContent('too old to use')
  expect(screen.getAllByTestId('vault-sweep-step')).toHaveLength(4)
})

test('once three records stand, the next step is the converting sweep', () => {
  view({ reference: v4([T0, T0 + 300, T0 + 600], false), now: T0 + 1800 })
  const steps = screen.getAllByTestId('vault-sweep-step')
  expect(steps).toHaveLength(1)
  expect(steps[0]).toHaveTextContent('sweep that converts')
  expect(screen.getByTestId('vault-sweep-btn')).toHaveTextContent('sweep: convert to liquidity')
  expect(screen.getByTestId('vault-sweep-btn')).toBeEnabled()
})

test('a warm V4 reference sweeps at once', () => {
  view({ reference: v4([], true) })
  expect(screen.getByTestId('vault-sweep-ready')).toBeInTheDocument()
  expect(screen.queryByTestId('vault-sweep-warmup')).not.toBeInTheDocument()
  expect(screen.getByTestId('vault-sweep-btn')).toBeEnabled()
})
