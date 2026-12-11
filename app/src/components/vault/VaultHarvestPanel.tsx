/**
 * VaultHarvestPanel — the harvest on a ZAMM liquidity vault: crystallize its LP fee growth so a
 * benefactor's `calculateClaimableAmount`/`claimFees` on `BenefactorPosition` has something fresh to
 * pay out.
 *
 * Unlike `UniAlignmentVault.claimFees`, which collects fresh fees itself before paying,
 * `ZAMMAlignmentVault.claimFees` only pays what `harvest` has already crystallized — the ZAMM family
 * has no app surface that calls it today, so a ZAMM benefactor's claim could only ever pay out
 * whatever a `convertAndAddLiquidity` happened to harvest as a side effect of someone else's deposit.
 * This panel is that surface: permissionless, pays its caller nothing, and is safe to press whenever
 * — `harvest` no-ops (returns 0) with nothing accrued to collect.
 *
 * `harvest` marks a cold V4 reference exactly as a sweep does and, when the read still fails, pays
 * the ETH side of what it collects and leaves the token side in the vault for a later harvest
 * (docs/MAINNET-DEPLOY-RUNBOOK.md §"Fee collection marks the pool too"). `ReferenceWarmupNotice`
 * states that, reusing `VaultSweepPanel`'s own warm-up computation over the same checkpoint.
 */
import { forkChainId } from '../../lib/addresses'
import { zammHarvestAbi } from '../../lib/vaults/zammHarvestAbi'
import { TxButton } from '../ui/TxButton'
import { useTxAction } from '../ui/useTxAction'
import { ReferenceWarmupNotice } from './ReferenceWarmupNotice'
import type { SweepReference } from './useV4Reference'
import styles from './VaultHarvestPanel.module.css'

export interface VaultHarvestPanelProps {
  vault: `0x${string}`
  /** Only the ZAMM liquidity family harvests this way; anything else renders nothing. */
  isZammLP: boolean
  reference: SweepReference | undefined
  now: number | undefined
  onHarvested?: () => void
}

export function VaultHarvestPanel({
  vault,
  isZammLP,
  reference,
  now,
  onHarvested,
}: VaultHarvestPanelProps) {
  const tx = useTxAction(onHarvested ? { onSuccess: onHarvested } : {})
  if (!isZammLP) return null

  const unpinned = reference?.kind === 'unpinned'
  const disabledHint = unpinned
    ? 'this token has no price reference pinned yet, so the vault cannot price its fees'
    : undefined

  return (
    <section className={styles.section} data-testid="vault-harvest">
      <h2 className={styles.title}>Harvest</h2>
      <p className={styles.note}>
        Crystallizes this vault&rsquo;s LP fee growth into the benefactor, community and protocol
        cuts. Anyone may send it and nobody is paid for it; it costs only gas if nothing has accrued
        yet.
      </p>

      <ReferenceWarmupNotice
        reference={reference}
        now={now}
        note="This harvest would pay the ETH side of what it collects only; the token side stays in the vault until a later harvest can price it."
      />

      <TxButton
        state={tx.state}
        onClick={() =>
          tx.send({
            address: vault,
            abi: zammHarvestAbi,
            functionName: 'harvest',
            args: [1n],
            chainId: forkChainId,
          })
        }
        label="harvest fees"
        className="btn btn-primary"
        disabled={disabledHint !== undefined}
        {...(disabledHint ? { disabledHint } : {})}
        successLabel="harvested — tx confirmed."
        errorText="harvest failed — try again"
        onReset={tx.reset}
        testId="vault-harvest-btn"
      />
    </section>
  )
}
