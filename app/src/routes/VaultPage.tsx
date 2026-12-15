/**
 * VaultPage (`/vault/:address`) — one vault's detail: family + bound alignment target, live stats
 * (honest TVL — real principal for endowment vaults, pool status for LP), the connected wallet's own
 * contribution/shares/delegate/claimable and the writes that act on them (`BenefactorPosition`),
 * where the community's cut is owed and the permissionless calls that deliver it
 * (`CommunityPayoutPanel`), the protocol's own accrued cut (`VaultDeliveries`), the collections
 * aligned to it, and a board channel (post about the vault). The board channel is free:
 * GlobalMessageRegistry's
 * post/postBatch accept ANY address as a channel, so it's just MessageFeed + MessageComposer keyed on
 * the vault address.
 */
import { ART_BOX } from '../lib/metadata'
import { useMemo } from 'react'
import { Link, useParams } from 'wouter'
import { formatEther } from 'viem'
import { truncateAddress } from '../lib/format'
import { useAllCollections } from '../lib/discovery'
import { useVaultOverview, vaultFamilyLabel } from '../components/vault/useVaultOverview'
import { useV4Reference } from '../components/vault/useV4Reference'
import { useChainNow } from '../lib/time/useChainNow'
import { communityCutSentence } from '../lib/vaults/alignmentWording'
import { CommunityPayoutPanel } from '../components/vault/CommunityPayoutPanel'
import { VaultDeliveries } from '../components/vault/VaultDeliveries'
import { BenefactorPosition } from '../components/vault/BenefactorPosition'
import { VaultSweepPanel } from '../components/vault/VaultSweepPanel'
import { VaultHarvestPanel } from '../components/vault/VaultHarvestPanel'
import { useCollectionMetadata } from '../components/useCollectionMetadata'
import { IpfsImage } from '../components/ui/IpfsImage'
import { MessageFeed } from '../components/MessageFeed'
import { MessageComposer } from '../components/MessageComposer'
import { StateBlock } from '../components/ui/StateBlock'
import styles from './VaultPage.module.css'

function toAddress(raw: string | undefined): `0x${string}` | undefined {
  if (!raw) return undefined
  return /^0x[0-9a-fA-F]{40}$/.test(raw) ? (raw as `0x${string}`) : undefined
}

function eth(value: bigint | undefined): string {
  if (value === undefined) return '—'
  const s = formatEther(value)
  const [whole, frac] = s.split('.')
  return frac ? `${whole}.${frac.slice(0, 4).replace(/0+$/, '') || '0'}` : (whole ?? s)
}

/**
 * The benefactor stat is one contract call, `totalShares()`, but not one unit. The endowment vault
 * and the two ETH-settled LP vaults accumulate it out of wei; the Uniswap v4 vault accumulates raw
 * v4 liquidity units. Printed bare under a single label, a vault holding 1 ETH of support read as a
 * quintillion of something, sitting between two stats that were both denominated in ETH — so the
 * unit, and with it the label, is a per-family call, and a family we do not recognise is given
 * neither a unit nor a claim about what the number counts.
 */
function benefactorStat(
  vaultType: string | undefined,
  totalShares: bigint | undefined,
): { label: string; value: string } {
  const raw = totalShares !== undefined ? totalShares.toString() : '—'
  switch (vaultType) {
    case 'AaveEndowment':
    case 'CypherLP':
    case 'ZAMMLP':
      return {
        label: 'Benefactor principal',
        value: totalShares !== undefined ? `${eth(totalShares)} ETH` : '—',
      }
    case 'UniswapV4LP':
      return { label: 'LP shares', value: raw }
    default:
      return { label: 'Benefactor shares', value: raw }
  }
}

export function VaultPage() {
  const params = useParams<{ address?: string }>()
  const vault = toAddress(params.address)

  const overview = useVaultOverview(vault)
  // Shared by BenefactorPosition's claim notice and VaultHarvestPanel's harvest notice — both explain
  // the same checkpoint state VaultSweepPanel's sweep already walks for this vault.
  const { reference, refetch: refetchReference } = useV4Reference(vault, vault !== undefined)
  const now = Number(useChainNow())
  const { data: collections } = useAllCollections(vault ? { vault } : undefined)
  // Every message in this feed is posted to the vault's own channel, so the one address it needs to
  // recognise as a vault is known here — no collections-wide vault index required.
  const vaultChannel = useMemo(() => (vault ? new Set([vault.toLowerCase()]) : undefined), [vault])
  // The target's display art lives in its metadataURI (data:/ipfs:/ar:).
  const targetMeta = useCollectionMetadata(overview.target?.metadataURI)

  if (!vault) {
    return (
      <div className={styles.page}>
        <StateBlock variant="error" boxed>
          invalid vault address.
        </StateBlock>
      </div>
    )
  }

  const family = vaultFamilyLabel(overview.vaultType)
  const title = overview.name || `Vault ${truncateAddress(vault)}`
  const aligned = collections ?? []
  const benefactor = benefactorStat(overview.vaultType, overview.totalShares)

  return (
    <div className={styles.page}>
      <nav className={styles.crumb}>
        <Link href="/vaults" className={styles.back}>
          ← Vaults
        </Link>
      </nav>

      <header className={styles.head}>
        <p className={styles.kicker}>Alignment vault · {family}</p>
        <h1 className={styles.title}>{title}</h1>
        <p className={styles.addr}>{vault}</p>
      </header>

      <div className={styles.layout}>
        <main className={styles.mainCol}>
          {/* Stats */}
          <section className={styles.stats} data-testid="vault-stats">
            <div className={styles.stat}>
              <span className={styles.statLabel}>
                {overview.isEndowment ? 'TVL (principal)' : 'Model'}
              </span>
              <span className={styles.statValue}>
                {overview.isEndowment ? `${eth(overview.totalPrincipal)} ETH` : `${family} pool`}
              </span>
            </div>
            <div className={styles.stat}>
              <span className={styles.statLabel}>Fees accrued</span>
              <span className={styles.statValue}>{eth(overview.accumulatedFees)} ETH</span>
            </div>
            <div className={styles.stat} data-testid="vault-benefactor-stat">
              <span className={styles.statLabel}>{benefactor.label}</span>
              <span className={styles.statValue}>{benefactor.value}</span>
            </div>
            <div className={styles.stat}>
              <span className={styles.statLabel}>Aligned collections</span>
              <span className={styles.statValue}>{aligned.length}</span>
            </div>
          </section>

          {/* The connected wallet's own stake, and the claim/delegate calls that act on it. Every
              figure above this point is the vault's; these are the reader's. */}
          <BenefactorPosition
            vault={vault}
            isEndowment={overview.isEndowment}
            isUniV4={overview.vaultType === 'UniswapV4LP'}
            reference={reference}
            now={now}
          />

          {/* The vault's pending ETH and the permissionless sweep that converts it (Uni V4 only),
              including the guided warm-up a V4-priced reference needs. */}
          <VaultSweepPanel
            vault={vault}
            isUniV4={overview.vaultType === 'UniswapV4LP'}
            vaultName={title}
          />

          {/* The permissionless harvest that crystallizes LP fee growth (ZAMM only) — the equivalent
              of the Uni claim's own fresh-collect, surfaced on its own since ZAMM's claimFees does
              not call it. */}
          <VaultHarvestPanel
            vault={vault}
            isZammLP={overview.vaultType === 'ZAMMLP'}
            reference={reference}
            now={now}
            onHarvested={refetchReference}
          />

          {/* The protocol's 1%, accrued here and not yet pushed to its treasury (liquidity only). */}
          <VaultDeliveries vault={vault} isEndowment={overview.isEndowment} />

          {/* Bound alignment target */}
          {overview.target && (
            <section className={styles.target} data-testid="vault-target">
              <h2 className={styles.sectionTitle}>Bound to</h2>
              <div className={styles.targetCard}>
                <div className={styles.targetArt}>
                  <IpfsImage
                    width={ART_BOX.thumb}
                    uri={targetMeta?.image ?? ''}
                    alt={`${overview.target.title} art`}
                    className={styles.targetImg}
                    fallback={
                      <span className={styles.targetGlyph} aria-hidden>
                        ◈
                      </span>
                    }
                  />
                </div>
                <div className={styles.targetBody}>
                  <p className={styles.targetName}>{overview.target.title}</p>
                  {overview.target.description && (
                    <p className={styles.targetDesc}>{overview.target.description}</p>
                  )}
                  {/* Family-aware, because one sentence is not true of both: an LP vault splits the
                      fees its liquidity earns, an endowment vault splits the YIELD on a corpus that
                      is itself the 19% tithe. See `lib/vaults/alignmentWording`. */}
                  <p className={styles.targetWho} data-testid="vault-community-cut">
                    {communityCutSentence(
                      overview.isEndowment ? 'yield' : 'lp',
                      overview.target.title,
                    )}
                  </p>
                </div>
              </div>
            </section>
          )}

          {/* Where the community's cut is owed, and the permissionless calls that deliver it. */}
          <CommunityPayoutPanel
            vault={vault}
            targetId={overview.targetId}
            isEndowment={overview.isEndowment}
          />

          {/* Aligned collections */}
          <section data-testid="vault-collections">
            <h2 className={styles.sectionTitle}>Aligned collections</h2>
            {aligned.length === 0 ? (
              <p className={styles.note}>no collections align to this vault yet.</p>
            ) : (
              <ul className={styles.collList}>
                {aligned.map((c) => (
                  <li key={c.instance}>
                    <Link href={`/collection/${c.instance}`} className={styles.collRow}>
                      <span className={styles.collName}>
                        {c.name || truncateAddress(c.instance)}
                      </span>
                      <span className={styles.collType}>{c.contractType}</span>
                    </Link>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {/* Board channel — post about the vault (channel = the vault address). */}
          <section data-testid="vault-board">
            <MessageFeed
              filter={{ instance: vault }}
              vaults={vaultChannel}
              footer={<MessageComposer channel={vault} />}
            />
          </section>
        </main>
      </div>
    </div>
  )
}
