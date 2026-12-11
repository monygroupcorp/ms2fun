/**
 * ReferenceWarmupNotice — why a collect just paid (or would pay) ETH only, on a vault priced by a
 * V4 reference (registry kind 2).
 *
 * `VaultSweepPanel` already walks a cold V4 reference's warm-up for the sweep that converts pending
 * ETH into liquidity. The same checkpoint gates a Uni vault's `claimFees`/`claimFeesAsDelegate` and a
 * ZAMM vault's `harvest`: each records the pool first and, when the read still fails, collects and
 * pays the ETH side only, leaving the token side in the vault for a later collect that can price it
 * (`ReferenceQuote.v4Ready`, docs/MAINNET-DEPLOY-RUNBOOK.md §"Fee collection marks the pool too"). A
 * benefactor who sees a partial payout with no explanation reads it as a shortfall; this says why,
 * reusing the sweep panel's own warm-up math (`planSweeps`/`readAt`) so the countdown agrees with the
 * one the sweep panel shows for the same vault.
 *
 * Renders nothing outside the one case it exists for: a V4 reference that is cold right now. A
 * reference that answers at once (an oracle pool) or is already warm never leaves anything behind to
 * explain.
 */
import { planSweeps, readAt, type WarmupReason } from '../../lib/vaults/v4Warmup'
import type { SweepReference } from './useV4Reference'
import styles from './ReferenceWarmupNotice.module.css'

function clock(unix: number): string {
  return new Date(unix * 1000).toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit' })
}

function countdown(seconds: number): string {
  if (seconds <= 0) return 'now'
  const m = Math.floor(seconds / 60)
  const s = seconds % 60
  return `in ${m}:${String(s).padStart(2, '0')}`
}

const WHY: Record<Exclude<WarmupReason, 'ready'>, string> = {
  'no-history': 'no price history yet',
  stale: 'its price history is too old to use',
  thin: 'not enough recent price records yet',
}

export interface ReferenceWarmupNoticeProps {
  reference: SweepReference | undefined
  /** Unix seconds; omit while the chain clock has not resolved yet and nothing renders. */
  now: number | undefined
  /** The one sentence specific to the surface this notice sits on — what pays, and what waits. */
  note: string
}

export function ReferenceWarmupNotice({ reference, now, note }: ReferenceWarmupNoticeProps) {
  if (reference === undefined || now === undefined) return null
  const v4 = reference.kind === 'v4' ? reference : undefined
  if (v4 === undefined || v4.readyNow !== false) return null

  const records = v4.records ?? []
  const plan = planSweeps(records, v4.twapWindow, now)
  const reason = readAt(records, v4.twapWindow, now)
  const why = reason !== 'ready' ? WHY[reason] : 'the next record is not in yet'
  const next = plan.steps[0]

  return (
    <div className={styles.notice} data-testid="vault-reference-warmup-notice">
      <p className={styles.status}>The price reference is warming up: {why}.</p>
      <p className={styles.note}>{note}</p>
      {next && (
        <p className={styles.step} data-testid="vault-reference-warmup-next">
          {next.converts
            ? 'the next record that can price it lands'
            : 'the next warming record lands'}{' '}
          at {clock(next.at)} ({countdown(next.at - now)})
        </p>
      )}
    </div>
  )
}
