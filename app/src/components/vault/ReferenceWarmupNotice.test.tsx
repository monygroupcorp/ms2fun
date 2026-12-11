/**
 * ReferenceWarmupNotice: renders only for a V4 reference that is cold right now, and says why plus
 * when the next record that can price it lands — the same math `VaultSweepPanel` already walks.
 */
import { cleanup, render, screen } from '@testing-library/react'
import { afterEach, expect, test } from 'vitest'
import { ReferenceWarmupNotice } from './ReferenceWarmupNotice'
import type { SweepReference } from './useV4Reference'

const T0 = 1_700_000_000
const CHECKPOINT = '0xcccccccccccccccccccccccccccccccccccccccc' as const
const POOL = `0x${'ba'.repeat(32)}` as const

function v4(records: number[] | undefined, readyNow: boolean | undefined): SweepReference {
  return { kind: 'v4', checkpoint: CHECKPOINT, poolId: POOL, twapWindow: 1800, readyNow, records }
}

afterEach(cleanup)

test('with no reference or clock yet, nothing renders', () => {
  render(<ReferenceWarmupNotice reference={undefined} now={T0} note="x" />)
  expect(screen.queryByTestId('vault-reference-warmup-notice')).not.toBeInTheDocument()
  render(<ReferenceWarmupNotice reference={v4([], false)} now={undefined} note="x" />)
  expect(screen.queryByTestId('vault-reference-warmup-notice')).not.toBeInTheDocument()
})

test('an oracle reference never leaves anything to explain', () => {
  render(<ReferenceWarmupNotice reference={{ kind: 'oracle' }} now={T0} note="x" />)
  expect(screen.queryByTestId('vault-reference-warmup-notice')).not.toBeInTheDocument()
})

test('a warm V4 reference has nothing stuck either', () => {
  render(<ReferenceWarmupNotice reference={v4([], true)} now={T0} note="x" />)
  expect(screen.queryByTestId('vault-reference-warmup-notice')).not.toBeInTheDocument()
})

test('a cold V4 reference explains why, states the surface-specific note, and counts down', () => {
  render(
    <ReferenceWarmupNotice
      reference={v4([], false)}
      now={T0}
      note="a claim right now pays the ETH side only"
    />,
  )
  const notice = screen.getByTestId('vault-reference-warmup-notice')
  expect(notice).toHaveTextContent('no price history yet')
  expect(notice).toHaveTextContent('a claim right now pays the ETH side only')
  expect(screen.getByTestId('vault-reference-warmup-next')).toHaveTextContent(
    /the next warming record lands.*\(now\)/,
  )
})

test('a stale history is named as stale', () => {
  const lastWeek = T0 - 7 * 24 * 3600
  render(<ReferenceWarmupNotice reference={v4([lastWeek], false)} now={T0} note="x" />)
  expect(screen.getByTestId('vault-reference-warmup-notice')).toHaveTextContent('too old to use')
})

test('once enough records stand, the countdown points at the record that prices it', () => {
  render(
    <ReferenceWarmupNotice
      reference={v4([T0, T0 + 300, T0 + 600], false)}
      now={T0 + 1800}
      note="x"
    />,
  )
  expect(screen.getByTestId('vault-reference-warmup-next')).toHaveTextContent('now')
})
