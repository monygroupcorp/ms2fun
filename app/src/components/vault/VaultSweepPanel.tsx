/**
 * VaultSweepPanel — the sweep on a Uniswap V4 liquidity vault: turn its pending ETH into liquidity.
 *
 * `convertAndAddLiquidity` is permissionless and pays its caller nothing, so whoever wants the vault's
 * ETH working sends it. The panel passes a minimum of 1 and lets the vault's own floor bind: the vault
 * raises any minimum to its reference price less its deviation band, so a caller can tighten the bound
 * but never loosen it, and this button gives nobody a bound a direct call could not.
 *
 * Most references price a convert at once. A V4 reference (kind 2, MS2's) does not: its checkpoint
 * knows only what sweeps have recorded, and a sweep records in its own block, where the record cannot
 * count. From cold a team sends three warming sweeps five minutes apart, each of which records the
 * price and converts nothing, then a fourth half an hour after the first, which converts, and only for
 * about five minutes unless someone keeps sweeping. That is a process measured in minutes across
 * several transactions, so the panel walks it: which step is next, when, a countdown, and reminders a
 * sweeper can put in a calendar or a team chat. Progress is read from the chain, so a team can share
 * the steps between wallets.
 */
import { useState } from 'react'
import { formatEther } from 'viem'
import { forkChainId } from '../../lib/addresses'
import { useChainNow } from '../../lib/time/useChainNow'
import { vaultSweepAbi } from '../../lib/vaults/vaultSweepAbi'
import {
  planSweeps,
  readAt,
  warmupCalendar,
  warmupText,
  type WarmupPlan,
  type WarmupReason,
} from '../../lib/vaults/v4Warmup'
import { TxButton } from '../ui/TxButton'
import { useTxAction } from '../ui/useTxAction'
import { useVaultSweep, type SweepReference } from './useVaultSweep'
import styles from './VaultSweepPanel.module.css'

function eth(value: bigint | undefined): string {
  if (value === undefined) return '—'
  const [whole, frac] = formatEther(value).split('.')
  return frac ? `${whole}.${frac.slice(0, 4).replace(/0+$/, '') || '0'}` : (whole ?? '0')
}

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

export interface VaultSweepPanelProps {
  vault: `0x${string}`
  /** Only the Uniswap V4 liquidity family is swept here; anything else renders nothing. */
  isUniV4: boolean
  vaultName: string
}

export function VaultSweepPanel({ vault, isUniV4, vaultName }: VaultSweepPanelProps) {
  const sweep = useVaultSweep(vault, isUniV4)
  const now = Number(useChainNow())
  const tx = useTxAction({ onSuccess: sweep.refetch })
  if (!isUniV4) return null
  return (
    <VaultSweepView
      vaultName={vaultName}
      pendingEth={sweep.pendingEth}
      reference={sweep.reference}
      now={now}
      txState={tx.state}
      onReset={tx.reset}
      onSweep={() =>
        tx.send({
          address: vault,
          abi: vaultSweepAbi,
          functionName: 'convertAndAddLiquidity',
          args: [1n],
          chainId: forkChainId,
        })
      }
    />
  )
}

export interface VaultSweepViewProps {
  vaultName: string
  pendingEth: bigint | undefined
  reference: SweepReference
  now: number
  txState: ReturnType<typeof useTxAction>['state']
  onSweep: () => void
  onReset: () => void
}

export function VaultSweepView({
  vaultName,
  pendingEth,
  reference,
  now,
  txState,
  onSweep,
  onReset,
}: VaultSweepViewProps) {
  const hasPending = pendingEth !== undefined && pendingEth > 0n
  const v4 = reference.kind === 'v4' ? reference : undefined
  const warming = v4 !== undefined && v4.readyNow === false
  // Records not loaded yet (or unreadable) plan as cold: the first step is "now", which is always safe.
  const records = v4?.records ?? []
  // Planning is a short scan over a handful of records; it reruns each second as the clock moves.
  const plan: WarmupPlan | undefined =
    v4 && warming ? planSweeps(records, v4.twapWindow, now) : undefined
  const reason = v4 && warming ? readAt(records, v4.twapWindow, now) : undefined
  const why = reason && reason !== 'ready' ? WHY[reason] : 'the next record is not in yet'
  const next = plan?.steps[0]
  const nextOpen = next === undefined || now >= next.at

  const unpinned = reference.kind === 'unpinned'
  const disabledHint = !hasPending
    ? 'nothing is waiting to be converted'
    : unpinned
      ? 'this token has no price reference pinned yet, so the vault cannot convert'
      : warming && !nextOpen && next
        ? `the next sweep opens at ${clock(next.at)} (${countdown(next.at - now)})`
        : undefined
  const label =
    warming && next && !next.converts ? 'send warming sweep' : 'sweep: convert to liquidity'

  return (
    <section className={styles.section} data-testid="vault-sweep">
      <h2 className={styles.title}>Sweep</h2>
      <p className={styles.note}>
        Turns the ETH this vault holds into liquidity. Anyone may send it and nobody is paid for it.
        The vault sets its own minimum from its reference price, so the swap is protected whoever
        presses this.
      </p>

      <div className={styles.row}>
        <span className={styles.label}>waiting to convert</span>
        <span className={styles.amount} data-testid="vault-sweep-pending">
          {eth(pendingEth)} ETH
        </span>
      </div>

      {v4 && warming && plan && (
        <div className={styles.warmup} data-testid="vault-sweep-warmup">
          <p className={styles.status}>The price reference is warming up: {why}.</p>
          <p className={styles.note}>
            This vault prices its swap from a pool that keeps no price history, so each sweep
            records the price first. A sweep converts once the records cover the last{' '}
            {Math.round(v4.twapWindow / 60)} minutes. Until then a sweep records, converts nothing,
            and costs only its gas. Anyone on your team can send any step: progress is read from the
            chain, not from this browser.
          </p>
          <ol className={styles.steps} data-testid="vault-sweep-steps">
            {plan.steps.map((step, i) => {
              const due = step.at - now
              return (
                <li
                  key={`${step.at}-${i}`}
                  className={i === 0 ? styles.stepNext : styles.step}
                  data-testid="vault-sweep-step"
                >
                  <span className={styles.stepWhat}>
                    {step.converts ? 'sweep that converts' : 'warming sweep'}
                  </span>
                  <span className={styles.stepWhen}>
                    at {clock(step.at)} · {countdown(due)}
                  </span>
                </li>
              )
            })}
          </ol>
          {plan.readyUntil !== undefined && plan.steps.length > 0 && (
            <p className={styles.note} data-testid="vault-sweep-window">
              The converting sweep works from {clock(plan.steps[plan.steps.length - 1]!.at)} until
              about {clock(plan.readyUntil)}. If your team will miss that, keep sending a sweep
              every five minutes: each one keeps the window open.
            </p>
          )}
          <p className={styles.timer}>
            The steps are minutes apart: set a timer for each one, or keep this tab open and it
            counts down for you.
          </p>
          <div className={styles.reminders}>
            <button
              type="button"
              className="btn btn-secondary"
              onClick={() => downloadCalendar(plan, vaultName, now)}
              data-testid="vault-sweep-calendar"
            >
              add reminders to my calendar
            </button>
            <CopyPlan plan={plan} vaultName={vaultName} />
          </div>
        </div>
      )}

      {v4 && v4.readyNow === true && (
        <p className={styles.note} data-testid="vault-sweep-ready">
          The price reference is warm: a sweep now converts.
        </p>
      )}

      <TxButton
        state={txState}
        onClick={onSweep}
        label={label}
        className="btn btn-primary"
        disabled={disabledHint !== undefined}
        {...(disabledHint ? { disabledHint } : {})}
        successLabel={
          warming
            ? 'sweep confirmed — the steps above have updated.'
            : 'sweep confirmed — tx confirmed.'
        }
        errorText="sweep failed — try again"
        onReset={onReset}
        testId="vault-sweep-btn"
      />
    </section>
  )
}

function pageUrl(): string {
  return typeof window === 'undefined' ? '' : window.location.href
}

function downloadCalendar(plan: WarmupPlan, vaultName: string, now: number): void {
  const blob = new Blob([warmupCalendar(plan, vaultName, pageUrl(), now)], {
    type: 'text/calendar',
  })
  const url = URL.createObjectURL(blob)
  const a = document.createElement('a')
  a.href = url
  a.download = 'sweep-reminders.ics'
  a.click()
  URL.revokeObjectURL(url)
}

function CopyPlan({ plan, vaultName }: { plan: WarmupPlan; vaultName: string }) {
  const [copied, setCopied] = useState(false)
  return (
    <button
      type="button"
      className="btn btn-secondary"
      data-testid="vault-sweep-copy"
      onClick={() => {
        void navigator.clipboard
          ?.writeText(warmupText(plan, vaultName, pageUrl()))
          .then(() => setCopied(true))
      }}
    >
      {copied ? 'plan copied' : 'copy the plan for your team'}
    </button>
  )
}
