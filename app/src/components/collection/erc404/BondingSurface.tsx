/**
 * Phase-aware ERC404 bonding surface (W-B4). Orchestrates the swap / free-mint / reroll / gating /
 * graduate panels around the pure `derivePhase` machine:
 *   preopen   → "opens at …" + live countdown, no trading
 *   bonding   → buy/sell + free-mint + reroll, plus a graduate affordance when canDeployLiquidity
 *   graduated → "graduated to DEX" notice + a mount point for the pool view (W-B5)
 *
 * SCOPE: the curve/candle CHART (W-B5) and STAKING (W-B7) are intentionally NOT built here — their
 * mount points are marked below.
 */
import { formatEther } from 'viem'
import {
  useReadErc404BondingInstanceDecimals,
  useReadErc404BondingInstanceDeclaredMaxAllowanceBps,
  useReadErc404BondingInstanceGatingActive,
} from '../../../generated/contracts'
import { useCarveSettlement } from '../../../lib/carveReceipt'
import { useCollectionChainId } from '../useCollectionChain'
import { derivePhase } from './bondingPhase'
import { formatCountdown, formatOpenTime } from './bondingFormat'
import { FreeMintPanel } from './FreeMintPanel'
import { GraduatedSwapPanel } from './GraduatedSwapPanel'
import { useGraduatedVenue } from './useGraduatedVenue'
import { StakingPanel } from './StakingPanel'
import { SwapPanel } from './SwapPanel'
import { useBondingData } from './useBondingData'
import { useCurveComputer } from './useCurveComputer'
import { useNowSec } from './useNowSec'
import styles from './BondingSurface.module.css'

interface BondingSurfaceProps {
  instance: `0x${string}`
}

/** Default DN404 token decimals — used until the on-chain `decimals()` read resolves. */
const DEFAULT_DECIMALS = 18

/**
 * Pre-buy creator-carve disclosure (immutable, set at create). Buyers see the ceiling BEFORE the
 * first buy so the carve is priced in: the fraction of the protocol carve allowance the creator
 * may take at graduation.
 *
 * A ZERO CEILING IS NOT "the creator gets nothing". It bounds the carve leg and nothing else. The
 * other leg is not declared and cannot be waived: graduation sizes the pool at the curve's parity
 * price, and LP-share ETH the pool cannot absorb at that price rides the same 80/19/1 rail as the
 * carve (`excessEth` in `GraduationEthDiverted`, `GraduationExcessTithed` from the deployer module),
 * so 80% of it reaches the creator with the declared maximum at 0. That is the common case, not a
 * corner: the carve request defaults to 0. The zero branch therefore states what the ceiling does
 * and points at the post-graduation receipt for what actually left, instead of promising a
 * settlement it cannot see yet.
 */
function CarveDisclosureNote({ instance }: { instance: `0x${string}` }) {
  const chainId = useCollectionChainId()
  const { data: declaredMax } = useReadErc404BondingInstanceDeclaredMaxAllowanceBps({
    address: instance,
    chainId,
  })
  if (declaredMax === undefined) return null
  const pct = declaredMax / 100
  return (
    <p className={styles.note} data-testid="erc404-carve-disclosure">
      {declaredMax === 0
        ? 'creator carve: waived — the declared maximum is 0%, so no carve is taken at graduation. LP-share ETH the pool cannot absorb at the curve price is still tithed 80/19/1 (creator / vault / protocol); the receipt shown after graduation is what says whether any reached the creator.'
        : `creator carve disclosure: at graduation the creator may take up to ${pct % 1 === 0 ? pct : pct.toFixed(2)}% of the protocol carve allowance (bracket-bounded, pool-floor capped, tithed 80/19/1). Set immutably at create.`}
    </p>
  )
}

/**
 * Post-graduation carve receipt, read from chain history rather than from a transaction
 * in flight — so it survives a reload and is visible to EVERY visitor, not only the wallet that
 * clicked graduate. A buyer who priced the declared ceiling in before buying can see what actually
 * left the pool. The zero case renders its own sentence: silence there is indistinguishable from a
 * failed read, and a zero carve is a real choice the creator made.
 */
function GraduationCarveReceipt({ instance }: { instance: `0x${string}` }) {
  const chainId = useCollectionChainId()
  const { data, isPending, isError } = useCarveSettlement(instance, chainId)

  if (isError) {
    return (
      <p className={styles.note} data-testid="erc404-carve-receipt">
        creator carve: the graduation record could not be read from chain history right now.
      </p>
    )
  }
  if (isPending || data === undefined) {
    return (
      <p className={styles.note} data-testid="erc404-carve-receipt">
        creator carve: reading the graduation record…
      </p>
    )
  }
  if (data.gross === 0n) {
    return (
      <p className={styles.note} data-testid="erc404-carve-receipt">
        graduated with no creator carve — the full LP share pooled.
      </p>
    )
  }
  return (
    <p className={styles.note} data-testid="erc404-carve-receipt">
      {`creator carve at graduation: ${formatEther(data.gross)} ETH gross left the LP share — ` +
        `${formatEther(data.creatorNet)} ETH net to the creator, ` +
        `${formatEther(data.vault)} ETH to the vault, ` +
        `${formatEther(data.protocol)} ETH to the protocol.`}
    </p>
  )
}

export function BondingSurface({ instance }: BondingSurfaceProps) {
  const chainId = useCollectionChainId()
  const nowSec = useNowSec()
  const { view, curveParams, unit, feeBps, isPending, isError, refetch } = useBondingData(instance)
  const curveComputer = useCurveComputer()

  const decimalsRead = useReadErc404BondingInstanceDecimals({
    address: instance,
    chainId: chainId,
  })
  const gatingRead = useReadErc404BondingInstanceGatingActive({
    address: instance,
    chainId: chainId,
  })

  const decimals = decimalsRead.data ?? DEFAULT_DECIMALS
  const gatingActive = gatingRead.data ?? false

  // Which AMM did this instance graduate to? Drives the embedded post-graduation swap (B19).
  const { venue } = useGraduatedVenue(instance)

  if (isError) {
    return (
      <div className={styles.surface}>
        <p className={styles.note}>could not load bonding data — no response from the network.</p>
      </div>
    )
  }

  if (isPending || view === undefined) {
    return (
      <div className={styles.surface}>
        <p className={styles.note}>loading bonding curve…</p>
      </div>
    )
  }

  const phase = derivePhase(view, nowSec)

  if (phase === 'preopen') {
    // `bondingOpenTime === 0n` is the unconfigured case (the creator has not scheduled an open
    // time yet, same reading FreeMintPanel already gives it below) — formatting it as a date would
    // render the unix epoch ("12/31/1969 …") with a countdown pinned at "now", which states a
    // schedule that does not exist. Say plainly that none is set yet instead.
    const isUnconfigured = view.bondingOpenTime === 0n
    const remaining = Number(view.bondingOpenTime - nowSec)
    return (
      <div className={styles.surface} data-testid="erc404-phase-preopen">
        <div className={styles.banner}>
          {isUnconfigured ? (
            <span className={styles.bannerValue} data-testid="erc404-preopen-unconfigured">
              bonding has not been scheduled yet
            </span>
          ) : (
            <>
              <span className={styles.bannerLabel}>bonding opens at</span>
              <span className={styles.bannerValue}>{formatOpenTime(view.bondingOpenTime)}</span>
              <span className={styles.countdown}>in {formatCountdown(remaining)}</span>
            </>
          )}
        </div>
        {/*
          Mounted here so a visitor can see a free allocation exists and when it opens. It is NOT
          claimable yet in any config — `claimFreeMint` reverts `TooEarly` below `bondingOpenTime`
          unconditionally — so the panel is passed the open time and renders the claim disabled
          until it passes. It still self-hides when there is no allocation or this wallet has one.
        */}
        <FreeMintPanel
          instance={instance}
          bondingOpenTime={view.bondingOpenTime}
          gatingActive={gatingActive}
          refetch={refetch}
        />
        <CarveDisclosureNote instance={instance} />
      </div>
    )
  }

  if (phase === 'graduated') {
    // The curve is closed, but the token is still an ERC-20 that trades on its graduated pool —
    // and every venue we can name trades IN-SITE: Uni-V4 and ZAMM both through
    // zRouter. A venue we cannot resolve gets a plain statement
    // of that fact rather than a redirect to an unrelated exchange, which would be a dead end for a
    // token with no pool there and would name a chain this collection may not even be on.
    // The candles below are the pre-graduation bonding history.
    const embeddable = venue !== undefined && venue.kind !== 'unknown'
    return (
      <div className={styles.surface} data-testid="erc404-phase-graduated">
        <div className={styles.banner}>
          <span className={styles.bannerLabel}>status</span>
          <span className={styles.bannerValue}>graduated to DEX</span>
          <span className={styles.countdown}>
            the bonding curve is closed — this token now trades on its liquidity pool.
          </span>
        </div>
        {embeddable ? (
          <GraduatedSwapPanel
            instance={instance}
            venue={venue}
            decimals={decimals}
            refetch={refetch}
          />
        ) : (
          <p className={styles.note} data-testid="erc404-graduated-no-route">
            {venue === undefined
              ? 'reading this collection’s graduated venue…'
              : 'this collection graduated to a pool we can’t resolve yet, so there’s no trade to offer here. The pool exists on chain — the token’s liquidity deployer is ' +
                `${venue.deployer ?? 'not readable right now'}.`}
          </p>
        )}
        {/* The immutable ceiling does not disappear the moment it becomes history, and the receipt
            below says what was actually taken against it. Both are public. */}
        <CarveDisclosureNote instance={instance} />
        <GraduationCarveReceipt instance={instance} />
        {/* Staking outlives the curve: stake, unstake and claim carry no graduation gate on chain,
            and the rewards are the fees swept in after graduation. Without this mount a stake made
            during bonding has no way back through the app. */}
        <div data-testid="erc404-staking-mount">
          <StakingPanel instance={instance} decimals={decimals} unit={unit} />
        </div>
        {/* Charts (bonding history) render full-width below the shell — see Erc404Charts. */}
      </div>
    )
  }

  // phase === 'bonding'
  return (
    <div className={styles.surface} data-testid="erc404-phase-bonding">
      {/* The curve + candles moved OUT to Erc404Charts (full-width, below the shell) — they were
          what made this column tower over the specimen rail. The trading widget leads here. */}
      <SwapPanel
        instance={instance}
        view={view}
        curveParams={curveParams}
        curveComputer={curveComputer.address}
        decimals={decimals}
        feeBps={feeBps}
        gatingActive={gatingActive}
        refetch={refetch}
      />

      {/* Pre-buy carve disclosure — buyers price the creator's declared max in before buying. */}
      <CarveDisclosureNote instance={instance} />

      <FreeMintPanel
        instance={instance}
        bondingOpenTime={view.bondingOpenTime}
        gatingActive={gatingActive}
        refetch={refetch}
      />

      {/* Reroll moved to the holder portfolio below the shell (T2 — a visual keep-selection over
          your owned pieces). Graduate (deploy liquidity) is a creator action, moved to admin (T3). */}

      {/* W-B7: staking panel (stake / unstake / claim rewards); self-hides when inactive. */}
      <div data-testid="erc404-staking-mount">
        <StakingPanel instance={instance} decimals={decimals} unit={unit} />
      </div>

      {curveComputer.address === undefined && !curveComputer.isPending && (
        <p className={styles.note}>
          quote unavailable: no approved curve computer found in the component registry.
        </p>
      )}
      {unit !== undefined && unit === 0n && (
        <p className={styles.note}>warning: token unit is zero — instance may be misconfigured.</p>
      )}
    </div>
  )
}
