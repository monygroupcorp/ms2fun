/**
 * The benefactor's own position on a vault page: when it appears, what it states, and what it sends.
 *
 * The point of the section is that every other figure on the page is the vault's. So the tests that
 * matter are the ones that keep it honest about WHOSE numbers these are: it renders only for a
 * connected wallet, only on a liquidity family, and it says plainly when the connected wallet has no
 * stake rather than showing an empty position as if it were a real one.
 *
 * The endowment case is the load-bearing one. That family implements claimFees, delegateBenefactor
 * and claimFeesAsDelegate by reverting NotSupported, so a rendered panel would be three buttons that
 * cannot do anything but fail.
 */
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, expect, test, vi } from 'vitest'
import { BenefactorPosition, parseAddressList } from './BenefactorPosition'
import type { SweepReference } from './useV4Reference'

type Result = { status: 'success'; result: unknown } | { status: 'failure' }

const mockReads = vi.hoisted(() =>
  vi.fn<() => { data: Result[] | undefined; refetch: () => void }>(),
)
const mockAccount = vi.hoisted(() => vi.fn<() => { address: string | undefined }>())
vi.mock('wagmi', () => ({ useReadContracts: mockReads, useAccount: mockAccount }))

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
const WALLET = '0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' as const
const DELEGATE = '0xcccccccccccccccccccccccccccccccccccccccc' as const
const ZERO = '0x0000000000000000000000000000000000000000' as const

const ok = (v: unknown): Result => ({ status: 'success', result: v })
const failed: Result = { status: 'failure' }

function position(
  opts: {
    contribution?: Result
    shares?: Result
    delegate?: Result
    claimable?: Result
    pendingUni?: Result
    pendingZamm?: Result
  } = {},
) {
  mockReads.mockReturnValue({
    data: [
      opts.contribution ?? ok(10n ** 18n),
      opts.shares ?? ok(500n),
      opts.delegate ?? ok(ZERO),
      opts.claimable ?? ok(2n * 10n ** 15n),
      opts.pendingUni ?? failed,
      opts.pendingZamm ?? failed,
    ],
    refetch: vi.fn(),
  })
}

afterEach(() => {
  cleanup()
  mockReads.mockReset()
  mockAccount.mockReset()
  mockSend.mockReset()
})

test('an endowment vault reverts every write here, so it gets no panel at all', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment />)
  expect(screen.queryByTestId('vault-benefactor-position')).not.toBeInTheDocument()
})

test('with no wallet connected there is no "your position" to state', () => {
  mockAccount.mockReturnValue({ address: undefined })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.queryByTestId('vault-benefactor-position')).not.toBeInTheDocument()
})

test('a vault that answers none of the reads is not a liquidity family, and is skipped', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ contribution: failed, shares: failed, delegate: failed, claimable: failed })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.queryByTestId('vault-benefactor-position')).not.toBeInTheDocument()
})

test('the four per-benefactor reads are stated as the reader’s own', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ delegate: ok(DELEGATE) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)

  expect(screen.getByTestId('vault-position-contribution')).toHaveTextContent('1 ETH')
  expect(screen.getByTestId('vault-position-shares')).toHaveTextContent('500')
  expect(screen.getByTestId('vault-position-delegate')).toHaveTextContent(DELEGATE)
  expect(screen.getByTestId('vault-position-claimable')).toHaveTextContent('0.002 ETH')
})

test('a wallet with no stake is told so, rather than shown a zero position as a real one', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ contribution: ok(0n), shares: ok(0n), claimable: ok(0n) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByTestId('vault-position-empty')).toBeInTheDocument()
})

// ZAMMAlignmentVault only credits `benefactorContribution` (getBenefactorContribution's backing)
// when a conversion settles the dragnet; a wallet that sent ETH since the last conversion sits in
// `pendingContribution` instead, which getBenefactorContribution never reflects. The panel must
// read that separate, pre-conversion mapping too, or a benefactor who just contributed is told they
// never did.
test('a wallet with an uncoverted ZAMM pending contribution is NOT told it has no stake', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({
    contribution: ok(0n),
    shares: ok(0n),
    claimable: ok(0n),
    pendingZamm: ok(10n ** 18n),
  })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.queryByTestId('vault-position-empty')).not.toBeInTheDocument()
  expect(screen.getByTestId('vault-position-contribution')).toHaveTextContent('1 ETH')
})

// Same bug, UniAlignmentVault's name for the equivalent pre-conversion mapping.
test('a wallet with an unconverted Uni pending contribution is NOT told it has no stake', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({
    contribution: ok(0n),
    shares: ok(0n),
    claimable: ok(0n),
    pendingUni: ok(10n ** 18n),
  })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.queryByTestId('vault-position-empty')).not.toBeInTheDocument()
  expect(screen.getByTestId('vault-position-contribution')).toHaveTextContent('1 ETH')
})

test('no delegate set reads as this wallet, not as a blank', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ delegate: ok(ZERO) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByTestId('vault-position-delegate')).toHaveTextContent('this wallet')
})

// Delegation on these vaults redirects the payout: claimFees pays benefactorDelegate[caller] when
// one is set, and claimFeesAsDelegate pays its lump sum to msg.sender. All three families agree.
// "Delegate" reads like a permission, so the panel has to say otherwise or it misleads about money.
test('the delegate input warns that it moves the money, not just the button', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByTestId('vault-position-delegate-warning')).toHaveTextContent(
    /redirects the money/i,
  )
})

test('with a delegate set, the claim says the delegate is paid — not this wallet', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ delegate: ok(DELEGATE) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByText(/pays the delegate below/i)).toBeInTheDocument()
})

test('with no delegate set, the claim says it pays this wallet', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ delegate: ok(ZERO) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByText(/It pays this wallet\./)).toBeInTheDocument()
})

test('claimFees takes no argument — a delegate presses it, nobody redirects it', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)

  fireEvent.click(screen.getByTestId('vault-position-claim'))
  expect(mockSend).toHaveBeenLastCalledWith(
    expect.objectContaining({ address: VAULT, functionName: 'claimFees' }),
  )
  expect(mockSend.mock.calls[0]?.[0]).not.toHaveProperty('args')
})

test('no shares is the one certain revert, so that is what greys the claim', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ shares: ok(0n), contribution: ok(10n ** 18n) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByTestId('vault-position-claim')).toBeDisabled()
})

test('a zero settled figure does NOT grey the claim — the claim sweeps fresh fees first', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ shares: ok(500n), claimable: ok(0n) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByTestId('vault-position-claim')).not.toBeDisabled()
})

test('the claimable figure is presented as a floor, never as a quote', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ claimable: ok(2n * 10n ** 15n) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByText(/claimable — at least/)).toBeInTheDocument()
})

test('setting a delegate sends the typed address', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)

  fireEvent.change(screen.getByTestId('vault-position-delegate-input'), {
    target: { value: DELEGATE },
  })
  fireEvent.click(screen.getByTestId('vault-position-delegate-btn'))
  expect(mockSend).toHaveBeenLastCalledWith(
    expect.objectContaining({ functionName: 'delegateBenefactor', args: [DELEGATE] }),
  )
})

test('an empty delegate box revokes, which the contract spells as the zero address', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position({ delegate: ok(DELEGATE) })
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)

  fireEvent.click(screen.getByTestId('vault-position-delegate-btn'))
  expect(mockSend).toHaveBeenLastCalledWith(
    expect.objectContaining({ functionName: 'delegateBenefactor', args: [ZERO] }),
  )
})

test('a delegate box that is not an address cannot be sent', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)

  fireEvent.change(screen.getByTestId('vault-position-delegate-input'), {
    target: { value: 'not-an-address' },
  })
  expect(screen.getByTestId('vault-position-delegate-btn')).toBeDisabled()
})

test('claiming as a delegate sends the named benefactors as a list', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)

  fireEvent.change(screen.getByTestId('vault-position-claim-for-input'), {
    target: { value: `${DELEGATE}, ${WALLET}` },
  })
  fireEvent.click(screen.getByTestId('vault-position-claim-for-btn'))
  expect(mockSend).toHaveBeenLastCalledWith(
    expect.objectContaining({
      functionName: 'claimFeesAsDelegate',
      args: [[DELEGATE, WALLET]],
    }),
  )
})

test('claiming for nobody is not offered', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} />)
  expect(screen.getByTestId('vault-position-claim-for-btn')).toBeDisabled()
})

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

test('a Uni claim against a cold V4 reference says the token side is waiting on warm-up', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(
    <BenefactorPosition vault={VAULT} isEndowment={false} isUniV4 reference={coldV4()} now={T0} />,
  )
  expect(screen.getByTestId('vault-reference-warmup-notice')).toHaveTextContent(
    /token side stays in the vault/,
  )
})

test('off a Uni vault, the same cold reference says nothing — the notice is Uni-only', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(<BenefactorPosition vault={VAULT} isEndowment={false} reference={coldV4()} now={T0} />)
  expect(screen.queryByTestId('vault-reference-warmup-notice')).not.toBeInTheDocument()
})

test('a Uni vault with a warm reference has nothing to explain', () => {
  mockAccount.mockReturnValue({ address: WALLET })
  position()
  render(
    <BenefactorPosition
      vault={VAULT}
      isEndowment={false}
      isUniV4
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

test('the address list takes commas, spaces and newlines, and drops what is not an address', () => {
  expect(parseAddressList(`${DELEGATE}, ${WALLET}`)).toEqual([DELEGATE, WALLET])
  expect(parseAddressList(`${DELEGATE}\n${WALLET}`)).toEqual([DELEGATE, WALLET])
  expect(parseAddressList(`${DELEGATE} nonsense 0x1234`)).toEqual([DELEGATE])
  expect(parseAddressList('')).toEqual([])
})
