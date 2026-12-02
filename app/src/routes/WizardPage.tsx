import { useEffect, useMemo, useState } from 'react'
import { Link, useLocation } from 'wouter'
import { useAccount } from 'wagmi'
import { toHex } from 'viem'
import { useReadMasterRegistryV1IsAgent } from '../generated/contracts'
import { forkAddresses } from '../lib/addresses'
import { appHref } from '../lib/distTarget'
import {
  PROJECT_TYPES,
  artPointerError,
  getProjectType,
  getConfigSchema,
  collectDefaults,
  validateFields,
  buildCreateInstance,
  composePieceArtPreview,
  encodeMetadataConfig,
  validateMetadataConfig,
  advancedInEffect,
  defaultLiquidityDeployer,
  hasAdvancedSettings,
  useApprovedModules,
  visibleFields,
  visibleSlots,
  type MetadataModuleSelection,
  type ModuleSlot,
  type ProjectTypeSchema,
  type SelectedModules,
  type CreateCall,
} from '../lib/wizard'
import { embedBreakdown } from '../lib/wizard/deployGasBreakdown'
import { DeployGasBreakdown } from '../components/wizard/DeployGasBreakdown'
import { useDeployGasEstimate } from '../components/wizard/useDeployGasEstimate'
import { useGasPriceGwei } from '../components/wizard/useGasPriceGwei'
import { collectionToDataUri, type CollectionMetadata } from '../lib/metadata'
import { useReadDeployBondEscrowBondAmount } from '../generated/contracts'
import { forkChainId } from '../lib/addresses'
import { validateCollectionName } from '../lib/wizard/collectionName'
import { formatCount, supplyCeilingError } from '../lib/wizard/supplyCeiling'
import { useNameAvailability } from '../components/wizard/useNameAvailability'
import { usePresetSupplyCeiling } from '../components/wizard/usePresetSupplyCeiling'
import { CarveDisclosure } from '../components/wizard/CarveDisclosure'
import { BondNotice } from '../components/wizard/BondNotice'
import { TierSupplyHelper } from '../components/wizard/TierSupplyHelper'
import { SchemaForm } from '../components/wizard/SchemaForm'
import { PostCreateEditionStep } from '../components/wizard/PostCreateEditionStep'
import { ImageSourceInput } from '../components/wizard/ImageSourceInput'
import { ArtUploadPanel } from '../components/wizard/ArtUploadPanel'
import { artHostBase, bindHostedArt, isHostedArtUri } from '../lib/art/hostClient'
import { warmServiceUrl } from '../lib/metadata/uri'
import { ModuleSlotPicker } from '../components/wizard/ModuleSlotPicker'
import { CollectionMetaForm } from '../components/wizard/CollectionMetaForm'
import { StylePreviewControl } from '../components/wizard/StylePreviewControl'
import { CollectionHeroPreview } from '../components/wizard/CollectionHeroPreview'
import { AlignmentTargetPicker } from '../components/wizard/AlignmentTargetPicker'
import {
  NO_ROYALTY_NOTE,
  NO_ROYALTY_SENTENCE,
  secondaryEarnSentence,
  settlementMomentSentence,
  swapTitheSentence,
  type LaunchStandard,
} from '../lib/vaults/alignmentWording'
import { useRegisteredVaults } from '../components/wizard/useRegisteredVaults'
import { useSwapTithe } from '../components/wizard/useSwapTithe'
import { useCreateSubmit } from '../components/wizard/useCreateSubmit'
import { WalletButton } from '../components/WalletButton'
import { truncateAddress } from '../lib/format'
import { StateBlock } from '../components/ui/StateBlock'
import { LearnLink } from '../components/wizard/LearnLink'
import styles from './WizardPage.module.css'

/**
 * The `/learn` affordance on a type big-card. The card itself is a `<button>` that selects the type
 * on click; this is a nested anchor (LearnLink opens the doc in a new tab). We stop the click here so
 * that reading the explainer and selecting the standard stay two distinct actions — clicking the link
 * opens the doc without also picking that type.
 */
export function TypeLearnLink({ slug }: { slug: string }) {
  return (
    <span style={{ display: 'block', marginTop: '0.5rem' }} onClick={(e) => e.stopPropagation()}>
      <LearnLink slug={slug} label="What is this?" />
    </span>
  )
}

/** Metadata-stack slot keys whose selected module shows a per-instance config form (ADR-0006/0007).
 *  `resolver` is configless (its configType `metadata-resolver` has no fields), so only these two. */
const META_CONFIG_SLOTS = ['overlay', 'tier'] as const

const EMPTY_META: CollectionMetadata = {
  schemaVersion: 1,
  name: '',
  description: '',
  image: '',
  banner: '',
  category: '',
  links: [],
}

/** The launch is a guided composition ending in an irreversible on-chain act ("compose · commit ·
 * deploy"). The 7 canonical steps are fixed; the stepper ADAPTS to the chosen contract — N/A steps
 * grey out, never vanish (ERC-1155 has no Liquidity; ERC-721 auction has no Modules/Gating/
 * Liquidity). Step numbering stays stable (Alignment is always 05/07) so the index reads true. */
type StepKey = 'contract' | 'modules' | 'gating' | 'liquidity' | 'alignment' | 'page' | 'review'

const STEP_DEFS: { key: StepKey; label: string }[] = [
  { key: 'contract', label: 'Contract' },
  { key: 'modules', label: 'Modules' },
  { key: 'gating', label: 'Gating' },
  { key: 'liquidity', label: 'Liquidity' },
  { key: 'alignment', label: 'Alignment' },
  { key: 'page', label: 'Collection page' },
  { key: 'review', label: 'Review & deploy' },
]

const TYPE_LABEL: Record<string, string> = {
  erc404: 'ERC-404',
  erc1155: 'ERC-1155',
  erc721: 'ERC-721',
}

/**
 * The left cell of the bind diagram — what the 19% is actually taken OUT of, per standard.
 *
 * It used to read "your fees / fees" on every type, which is wrong on all three: `RevenueSplitLib`
 * splits the raise, the withdrawn mint proceeds, or the winning bid — the sale itself, never a fee
 * levied on top of one.
 */
const BIND_SOURCE: Record<LaunchStandard, { label: string; value: string }> = {
  erc404: { label: 'your raise, at graduation', value: 'raise' },
  erc1155: { label: 'your mint proceeds', value: 'mints' },
  erc721: { label: 'each winning bid', value: 'bids' },
}

const STEP_LABEL: Record<StepKey, string> = Object.fromEntries(
  STEP_DEFS.map((s) => [s.key, s.label]),
) as Record<StepKey, string>

/** One actionable deploy-blocker: a specific message + the step that owns the fix (for jump-to). */
export interface DeployBlocker {
  message: string
  step: StepKey
  /** The fix is an Advanced setting: jumping to it must also turn Advanced settings on, or the
   *  creator lands on a step where the offending input is hidden. */
  advanced?: boolean
}

/** Which step owns a given core field's input, so a core-field blocker deep-links to the right step.
 *  `styleUri` lives on the Collection-page step and `freeMint` on the Gating step; everything else is
 *  on the Contract step (see the per-step SchemaForm slices in `stepBody`). */
function coreFieldStep(fieldKey: string): StepKey {
  if (fieldKey === 'styleUri') return 'page'
  if (fieldKey === 'freeMint') return 'gating'
  return 'contract'
}

export interface DeployBlockerInput {
  /** Trimmed-or-not collection name (raw metadata.name). */
  metadataName: string
  /** `validateCollectionName(name)` result — a reason string when malformed, else null. */
  nameError: string | null
  /** Registry availability says the name is already claimed. */
  nameTaken: boolean
  walletConnected: boolean
  ownerNeedsAgent: boolean
  vaultSelected: boolean
  /** `validateFields(coreFields, values)` — ungated (deploy stays blocked regardless of `attempted`). */
  coreErrors: Record<string, string>
  /** `validateMetadataConfig(...)` — ungated; empty when no metadata module is selected. */
  metaErrors: Record<string, string>
  /** Creator-authored art pointers (cover, banner, piece-art base) with the step that owns each
   *  input. Judged by `artPointerError`, i.e. by the SAME allowlist the renderer applies when it
   *  reads the collection back — a pointer that would be blanked there is refused here instead of
   *  reaching the chain. A BLANK pointer is not an error (art stays optional throughout). */
  artPointers?: { label: string; uri: string; step: StepKey }[]
  /** `supplyCeilingError(...)` — ERC-404 only: `nftCount` above what the chosen preset's unit size
   *  admits under DN404's uint96 total supply. Null when it fits, or while the ceiling is unread. */
  supplyCeilingError?: string | null
  /** ERC-404 only: no liquidity deployer chosen. The factory needs one; an empty slot submits the
   *  zero address and the create reverts. Normally pre-selected, so this is the no-V4-chain case. */
  missingLiquidity?: boolean
  /** Core-field keys rendered only under Advanced settings — their blockers carry `advanced`. */
  advancedFieldKeys?: readonly string[]
}

/**
 * Everything that would make `handleSubmit` bail before it ever sends the create tx, expanded into
 * SPECIFIC, actionable lines (naming the missing field/row) — each carrying the step that owns the fix
 * so the Review summary can deep-link straight to it. Pure (no React/hooks) so it's unit-testable and
 * the single source of truth for both the deploy-disabled gate and the surfaced list.
 */
export function buildDeployBlockers(input: DeployBlockerInput): DeployBlocker[] {
  const out: DeployBlocker[] = []
  const name = input.metadataName.trim()
  if (!name) out.push({ message: 'Set a collection name.', step: 'page' })
  else if (input.nameError)
    out.push({ message: `Collection name: ${input.nameError.toLowerCase()}`, step: 'page' })
  else if (input.nameTaken)
    out.push({ message: `Collection name “${name}” is already taken.`, step: 'page' })

  if (!input.walletConnected) out.push({ message: 'Connect your wallet.', step: 'review' })
  if (input.ownerNeedsAgent)
    out.push({
      message:
        'Creator is a different address and your wallet isn’t a registered agent — clear it or use your own wallet.',
      step: 'contract',
    })
  if (!input.vaultSelected) out.push({ message: 'Select an alignment vault.', step: 'alignment' })
  if (input.missingLiquidity)
    out.push({ message: 'Choose a liquidity deployer.', step: 'liquidity' })

  // Expand each failing core field into its own line (naming the field via the validator message),
  // routed to the step that renders it.
  for (const [key, message] of Object.entries(input.coreErrors)) {
    const advanced = input.advancedFieldKeys?.includes(key) ?? false
    out.push({ message, step: coreFieldStep(key), ...(advanced ? { advanced } : {}) })
  }
  // The preset's supply ceiling. Not a `FieldSchema` rule because the bound is not static — it comes
  // from the selected preset's on-chain `unitPerNFT` — but it blocks deploy exactly like one, and it
  // belongs to the Contract step where both inputs live.
  if (input.supplyCeilingError) out.push({ message: input.supplyCeilingError, step: 'contract' })
  // Art pointers the app would refuse to render. Only an ENTERED pointer can fail — an empty one
  // returns no error, so an art-less launch stays deployable.
  for (const pointer of input.artPointers ?? []) {
    const message = artPointerError(pointer.uri)
    if (message) out.push({ message: `${pointer.label}: ${message}`, step: pointer.step })
  }
  // Expand each metadata-stack error (tier rows, router wiring…) — all owned by the Modules step,
  // and every metadata-stack slot is an Advanced setting.
  for (const message of Object.values(input.metaErrors)) {
    out.push({ message, step: 'modules', advanced: true })
  }
  return out
}

/** Count of unresolved validation errors that belong to one module slot, for its header badge. Keys
 *  are prefixed by slot (`tier…`, `overlay…`, `resolver`), so a prefix match buckets them per slot. */
export function slotErrorCount(slotKey: string, errors: Record<string, string>): number {
  return Object.keys(errors).filter((k) => k === slotKey || k.startsWith(slotKey)).length
}

/**
 * Launch wizard (Phase 3 / T2). Drives the ADR-0005 option schema → a real `createInstance`:
 * project type → core fields (generic `SchemaForm`) → module slots → alignment vault → collection
 * metadata → `buildCreateInstance` → `useCreateSubmit` → redirect to the new `/collection/:instance`.
 * Reskinned as the NOESIS stepped flow (stepper rail + accreting manifest + a reverent big-question
 * panel at the Contract/Alignment decisions + a live collection-page preview at Page/Review). The
 * step machine only gates *navigation*; behaviour, validation, and the create builder are unchanged.
 */
export function WizardPage() {
  const { address: wallet } = useAccount()
  const [, setLocation] = useLocation()

  const [typeKey, setTypeKey] = useState<ProjectTypeSchema['key']>('erc1155')
  const projectType = getProjectType(typeKey)
  // SEEDED with the type's field defaults, never `{}`. `SchemaForm` renders `field.default` when the
  // bag has no entry, so an unseeded bag makes a defaulted field LOOK chosen while `validateFields`
  // reads it as empty — ERC404's required `presetId` then blocked deploy on "Launch preset is
  // required" with NICHE visibly selected, and only re-picking the same option cleared it. Seeding at
  // mount + on every `pickType` keeps what is displayed and what is validated/submitted the same value.
  const [values, setValues] = useState<Record<string, string>>(() =>
    collectDefaults(getProjectType('erc1155')?.coreFields ?? []),
  )
  const [vault, setVault] = useState<`0x${string}` | undefined>(undefined)
  const [modules, setModules] = useState<Record<string, `0x${string}`>>({})
  // Metadata-stack (overlay/tier) per-slot configType + a SHARED values bag (the overlay/tier form
  // keys are disjoint — `overlay…` vs `tier…` — so one bag holds both without collision).
  const [metaConfigTypes, setMetaConfigTypes] = useState<Record<string, string>>({})
  const [metaValues, setMetaValues] = useState<Record<string, string>>({})
  const [metadata, setMetadata] = useState<CollectionMetadata>(EMPTY_META)
  const [attempted, setAttempted] = useState(false)
  const [stepKey, setStepKey] = useState<StepKey>('contract')
  // Simple mode by default: settings marked `advanced` on the schema stay hidden until the creator
  // asks for them. Turning it back off HIDES them without resetting them — anything already set
  // keeps submitting, and `advancedInEffect` below names it so nothing deploys unseen. Kept across
  // a change of project type: it is the creator's preference, not a property of the contract.
  const [advanced, setAdvanced] = useState(false)

  const submit = useCreateSubmit()
  const vaults = useRegisteredVaults()

  // Pre-select the Uniswap V4 liquidity deployer, the venue the alignment hook can tax. Taken from
  // this chain's deployment file and used only while the ComponentRegistry approves it; a chain with
  // no V4 deployer leaves the slot empty for the creator to choose. The slot is required and has no
  // "None", so once filled the creator can only swap it for another approved venue.
  const liquidityOptions = useApprovedModules('liquidity')
  const v4Deployer = defaultLiquidityDeployer(
    liquidityOptions.data,
    forkAddresses.ModuleUniV4Deployer,
  )
  useEffect(() => {
    if (typeKey !== 'erc404' || !v4Deployer) return
    setModules((m) => (m.liquidityDeployer ? m : { ...m, liquidityDeployer: v4Deployer }))
  }, [typeKey, v4Deployer, modules.liquidityDeployer])
  // What the chosen liquidity deployer actually does about the perpetual swap tithe. Only ERC-404
  // graduates into a pool, so it is the only standard that can have an answer; the other two are
  // covered by `secondaryEarnSentence`, which says flatly that nothing is taken after the sale.
  const swapTithe = useSwapTithe(modules.liquidityDeployer, typeKey === 'erc404')
  const titheSentence = swapTitheSentence(swapTithe)
  // Live deploy-bond (N12). 0 while the lever is OFF → create sends no bond (today's behavior).
  const { data: deployBondAmount } = useReadDeployBondEscrowBondAmount({
    address: forkAddresses.DeployBondEscrow,
    chainId: forkChainId,
  })

  // The instance owner. Defaults to the connected wallet; a creator MAY set a different owner ONLY if
  // their wallet is a MasterRegistry agent — the factories revert `NotAuthorizedAgent` otherwise
  // (ERC1155Factory.createInstance et al). We mirror that rule client-side so it fails in the form,
  // not on-chain.
  const creatorOverride = (values.creator ?? '').trim()
  const effectiveCreator = (creatorOverride || wallet || '') as `0x${string}`
  const { data: walletIsAgent } = useReadMasterRegistryV1IsAgent({
    address: forkAddresses.MasterRegistryV1,
    args: wallet ? [wallet] : undefined,
    query: { enabled: Boolean(wallet) },
  })
  const settingOtherOwner =
    Boolean(creatorOverride) &&
    Boolean(wallet) &&
    creatorOverride.toLowerCase() !== wallet!.toLowerCase()
  const ownerNeedsAgent = settingOtherOwner && walletIsAgent === false

  // The post-create step this project type declares, and whether it is one the wizard can actually
  // run. `postCreate` is declared for erc1155 (Editions, `addEdition`) and for erc721 (Auction
  // pieces, `queuePiece` — a payable call whose msg.value is the reserve). Only the first is
  // rendered here; erc721 keeps today's behaviour of going straight to the collection page, and
  // wiring its step is its own piece of work because the reserve is money on the call.
  const postCreateStep = projectType?.key === 'erc1155' ? projectType.postCreate : undefined
  const offersPostCreate = Boolean(postCreateStep)

  // Prefill the Creator field with the connected wallet so the common case (own collection) needs no
  // typing, and the on-chain `creator == msg.sender` check passes without thought.
  useEffect(() => {
    if (wallet && !values.creator) setValues((v) => ({ ...v, creator: wallet }))
  }, [wallet, values.creator])

  // Name is authored in CollectionMetaForm; mirror it into `values.name` so the create builder (which
  // reads `values.name`) and the manifest stay in sync with the single source of truth.
  function handleMetadata(next: CollectionMetadata) {
    setMetadata(next)
    setValues((v) => (v.name === next.name ? v : { ...v, name: next.name }))
  }

  // Set when the post-create step is finished with — by a confirmed edition or by skipping it. It
  // exists so the redirect below has one condition rather than two, and so a creator who skips is
  // not offered the step again by a re-render.
  const [postCreateDone, setPostCreateDone] = useState(false)

  // Redirect to the new collection once the InstanceCreated event is mined. Slug form — the
  // just-deployed name is in hand.
  //
  // Held back while the post-create step is on screen: `postCreate` offers the creator the first
  // edition against the instance that has just been deployed, and leaving for the collection page
  // first is what made that step something a creator had to come back for.
  useEffect(() => {
    if (!submit.isSuccess || !submit.instance || !metadata.name.trim()) return
    if (offersPostCreate && !postCreateDone) return
    setLocation(`/${forkChainId}/${metadata.name.trim().toLowerCase()}`)
  }, [
    submit.isSuccess,
    submit.instance,
    metadata.name,
    offersPostCreate,
    postCreateDone,
    setLocation,
  ])

  // Hosted piece art: once the collection is deployed, tell the art host which instance uses the
  // upload, so it is kept rather than expiring as an unlaunched draft. The host checks the claim on
  // chain itself; this only asks it to look. Failure is quiet on purpose — the deploy has already
  // succeeded, and the bind can be retried by anyone later.
  const tokenBaseForBind = values['tokenBaseURI'] ?? ''
  useEffect(() => {
    const host = artHostBase()
    if (!submit.isSuccess || !submit.instance || host === null) return
    if (!isHostedArtUri(tokenBaseForBind, host)) return
    void bindHostedArt(host, submit.instance).catch(() => undefined)
  }, [submit.isSuccess, submit.instance, tokenBaseForBind])

  // Ask the art service to cache the new collection's first grid at every width, so the page the
  // redirect lands on is served from its cache rather than waiting on the gateways card by card.
  // `keepalive` because the redirect follows at once; failure is quiet because nothing depends on
  // it — an unwarmed grid is filled by its first visitor exactly as before.
  useEffect(() => {
    if (!submit.isSuccess || !submit.instance) return
    const url = warmServiceUrl(tokenBaseForBind)
    if (url === null) return
    void fetch(url, { method: 'POST', keepalive: true }).catch(() => undefined)
  }, [submit.isSuccess, submit.instance, tokenBaseForBind])

  // Reaching Review means the user is trying to finish, so surface field-level errors on every step
  // from here on. Otherwise the deploy button stays disabled while `deployBlockers` is non-empty, so a
  // click can never fire `handleSubmit` to set `attempted` — the blocker list says "Complete the
  // contract details" but the Contract/Modules tabs never mark which inputs are missing.
  useEffect(() => {
    if (stepKey === 'review') setAttempted(true)
  }, [stepKey])

  // NB: every hook below MUST run unconditionally, so the `if (!projectType) return null` guard is
  // deferred to just before the render body (below the last hook). Uses of `projectType` up here are
  // null-safe (`projectType?.coreFields ?? []`); they're inert while it's undefined (the component
  // still returns null in that case) and identical to `pt.coreFields` once it's non-null.
  const coreErrors = attempted ? validateFields(projectType?.coreFields ?? [], values) : {}
  const busy = submit.isPending || submit.isConfirming

  // Metadata-resolution stack: the selected resolver/overlay/tier module addresses + validation.
  const metaSelection: MetadataModuleSelection = {
    ...(modules.resolver ? { resolver: modules.resolver } : {}),
    ...(modules.overlay ? { overlay: modules.overlay } : {}),
    ...(modules.tier ? { tier: modules.tier } : {}),
  }
  const anyMetaModule = Boolean(modules.resolver || modules.overlay || modules.tier)
  // The ERC404 core supply, parsed to a whole-id bigint, threaded into tier validation so a tier
  // range that ends past the supply (dead ids) is caught. Blank/garbage → 0n (⊆-supply check skipped).
  const coreNftCount = ((): bigint => {
    const t = (values['nftCount'] ?? '').trim()
    if (!/^\d+$/.test(t)) return 0n
    try {
      return BigInt(t)
    } catch {
      return 0n
    }
  })()
  const metaErrors =
    attempted && anyMetaModule
      ? validateMetadataConfig(metaSelection, metaValues, coreNftCount)
      : {}

  const nameStatus = useNameAvailability(metadata.name)

  // ERC-404 only: the selected preset's `unitPerNFT` fixes a hard maximum `nftCount`, because create
  // initializes DN404 with `nftCount * unitPerNFT * 1e18` and that total supply is a uint96. Read live
  // (presets are DAO-settable) and enforced as a deploy blocker below — without it the wizard prices
  // and sends a create that reverts `TotalSupplyOverflow()`, surfacing only as "transaction failed".
  const presetLimit = usePresetSupplyCeiling(typeKey === 'erc404' ? values['presetId'] : undefined)
  const presetLabel =
    (typeKey === 'erc404'
      ? projectType?.coreFields
          .find((f) => f.key === 'presetId')
          ?.options?.find((o) => o.value === (values['presetId'] ?? '').trim())
          ?.label?.split('—')[0]
          ?.trim()
      : undefined) ?? 'selected'
  const supplyError =
    typeKey === 'erc404'
      ? supplyCeilingError(values['nftCount'], presetLimit.ceiling, presetLabel)
      : null

  // Everything that would make handleSubmit bail before it ever sends the create tx — surfaced on the
  // Review step so "Deploy" never silently no-ops. Ungated (independent of `attempted`): the deploy
  // button must stay disabled while any of these hold. Each line names the specific missing input and
  // carries the step that owns it (jump-to). Same validators the forms use — no new rules here.
  const deployCoreErrors = validateFields(projectType?.coreFields ?? [], values)
  const deployMetaErrors = anyMetaModule
    ? validateMetadataConfig(metaSelection, metaValues, coreNftCount)
    : {}
  const deployBlockers: DeployBlocker[] = buildDeployBlockers({
    metadataName: metadata.name,
    // The registry claims names globally + case-insensitively; both revert `createInstance` if let
    // through. Same query key as the form's — wagmi dedupes.
    nameError: metadata.name.trim() ? validateCollectionName(metadata.name) : null,
    nameTaken: nameStatus.state === 'taken',
    walletConnected: Boolean(wallet),
    ownerNeedsAgent,
    vaultSelected: Boolean(vault),
    coreErrors: deployCoreErrors,
    metaErrors: deployMetaErrors,
    supplyCeilingError: supplyError,
    missingLiquidity: typeKey === 'erc404' && !modules.liquidityDeployer,
    advancedFieldKeys: (projectType?.coreFields ?? []).filter((f) => f.advanced).map((f) => f.key),
    artPointers: [
      { label: 'Cover image', uri: metadata.image, step: 'page' },
      { label: 'Banner image', uri: metadata.banner, step: 'page' },
      // ERC-404 piece art is a BASE that composes as `<base><tokenId>`; appending an id cannot
      // change the scheme, so judging the base is the same verdict the composed URI gets.
      ...(typeKey === 'erc404'
        ? [{ label: 'Piece art', uri: values['tokenBaseURI'] ?? '', step: 'contract' as StepKey }]
        : []),
    ],
  })

  // Assemble the exact `createInstance` call from current wizard state. Shared by the deploy submit
  // (handleSubmit) and the Review-step gas estimate, so the tx we price is the tx we send.
  function assembleCall(vaultAddr: `0x${string}`, salt: `0x${string}`): CreateCall {
    const selected: SelectedModules = {
      vault: vaultAddr,
      ...(modules.gatingModule ? { gatingModule: modules.gatingModule } : {}),
      ...(modules.liquidityDeployer ? { liquidityDeployer: modules.liquidityDeployer } : {}),
      ...(modules.stakingModule ? { stakingModule: modules.stakingModule } : {}),
      ...(modules.resolver ? { resolver: modules.resolver } : {}),
      ...(modules.overlay ? { overlay: modules.overlay } : {}),
      ...(modules.tier ? { tier: modules.tier } : {}),
    }
    const metadataConfig = anyMetaModule
      ? encodeMetadataConfig(metaSelection, metaValues)
      : undefined
    return buildCreateInstance(typeKey, {
      values,
      creator: effectiveCreator,
      metadataURI: collectionToDataUri(metadata),
      salt,
      modules: selected,
      // Only ERC404 charges a deploy bond (N12); other builders ignore this field. Grafted onto the
      // assembleCall refactor during the wizard-tree rebase so the upstream deploy-bond wiring survives.
      ...(typeKey === 'erc404' && deployBondAmount ? { bondAmount: deployBondAmount } : {}),
      ...(metadataConfig ? { metadataConfig } : {}),
    })
  }

  // Stable salt for the estimate only (the real deploy mints a fresh one) — a new salt each render
  // would change the calldata and thrash the gas query.
  const estimateSalt = useMemo(() => toHex(crypto.getRandomValues(new Uint8Array(32))), [])
  const reviewCall =
    stepKey === 'review' && deployBlockers.length === 0 && vault
      ? assembleCall(vault, estimateSalt)
      : undefined
  const gasEstimate = useDeployGasEstimate(reviewCall, wallet)
  const gasPrice = useGasPriceGwei()
  const embedBreakdownData = useMemo(() => embedBreakdown(metadata), [metadata])

  // All hooks have run — safe to bail now. Stable non-null binding so the step-body / slot closures
  // below keep the narrowing.
  if (!projectType) return null
  const pt = projectType

  // Piece art: `tokenBaseURI` composes as `<base><tokenId>`, so the FIRST piece is
  // `<base>1` — exact concat, no inserted slash (a normalized preview would lie about the calldata).
  // A resolver, when wired, overrides the base entirely (ADR-0006/0007 precedence), so a blank base
  // with a resolver selected is not an art gap — only blank-base-with-no-resolver is.
  const pieceArtField = pt.coreFields.find((f) => f.key === 'tokenBaseURI')
  // Upload is offered beside the paste field only when this build names an art host.
  const artHost = artHostBase()
  const rawTokenBaseURI = values['tokenBaseURI'] ?? ''
  const pieceArtBlank = rawTokenBaseURI.trim() === ''
  const pieceArtPreviewUri = composePieceArtPreview(rawTokenBaseURI)
  const noPieceArt = typeKey === 'erc404' && pieceArtBlank && !modules.resolver

  const offersAdvanced = hasAdvancedSettings(pt)
  // Advanced settings that differ from a plain simple-mode launch. Shown beside the toggle while it
  // is off (they still deploy) and on the Review summary either way.
  const advancedSet = advancedInEffect(pt, values, modules)

  function pickType(key: ProjectTypeSchema['key']) {
    setTypeKey(key)
    // Reset to the NEW type's defaults (not `{}`) — see the `values` state note above.
    setValues(collectDefaults(getProjectType(key)?.coreFields ?? []))
    setVault(undefined)
    setModules({})
    setMetaConfigTypes({})
    setMetaValues({})
    setAttempted(false)
    setStepKey('contract')
    submit.reset()
  }

  function handleSubmit() {
    if (!projectType || busy) return
    setAttempted(true)
    if (Object.keys(validateFields(projectType.coreFields, values)).length > 0) return
    if (!effectiveCreator || !vault || !metadata.name.trim()) return
    // `registerInstance` reverts on a malformed name (InvalidName) or a claimed one (NameAlreadyTaken).
    if (validateCollectionName(metadata.name) || nameStatus.state === 'taken') return
    // A non-agent wallet cannot deploy a collection owned by someone else — the factory reverts.
    if (ownerNeedsAgent) return
    // Block on a malformed metadata stack (ranges, missing router, empty tier table…).
    if (
      anyMetaModule &&
      Object.keys(validateMetadataConfig(metaSelection, metaValues, coreNftCount)).length > 0
    )
      return
    // A supply above the preset's ceiling reverts DN404's `TotalSupplyOverflow()` inside create.
    if (supplyError) return
    // ERC-404 graduates into the chosen deployer; the zero address would revert the create.
    if (typeKey === 'erc404' && !modules.liquidityDeployer) return

    const salt = toHex(crypto.getRandomValues(new Uint8Array(32)))
    submit.submit(assembleCall(vault, salt))
  }

  const missingVault = attempted && !vault
  const missingName = attempted && !metadata.name.trim()

  // ── Step model ────────────────────────────────────────────────────────────────
  const slotKeys = new Set(visibleSlots(pt.moduleSlots, advanced).map((s) => s.key))
  const applicable: Record<StepKey, boolean> = {
    contract: true,
    modules:
      slotKeys.has('stakingModule') ||
      slotKeys.has('resolver') ||
      slotKeys.has('overlay') ||
      slotKeys.has('tier'),
    gating: slotKeys.has('gatingModule'),
    liquidity: slotKeys.has('liquidityDeployer'),
    alignment: true,
    page: true,
    review: true,
  }
  const fullIdx = STEP_DEFS.findIndex((s) => s.key === stepKey)
  const stepNumber = fullIdx + 1
  function nextApplicable(from: number, dir: number) {
    let i = from + dir
    while (i >= 0 && i < STEP_DEFS.length && !applicable[STEP_DEFS[i]!.key]) i += dir
    return i >= 0 && i < STEP_DEFS.length ? STEP_DEFS[i]! : undefined
  }
  const prevStep = nextApplicable(fullIdx, -1)
  const nextStep = nextApplicable(fullIdx, +1)
  const goStep = (dir: number) => {
    const target = nextApplicable(fullIdx, dir)
    if (target) setStepKey(target.key)
  }

  const selectedVault = vaults.data?.find((v) => v.address === vault)
  const vaultLabel = selectedVault?.name || (vault ? truncateAddress(vault) : '—')
  const metaCount = ['stakingModule', 'resolver', 'overlay', 'tier'].filter(
    (k) => modules[k],
  ).length
  const moduleChips =
    [
      modules.gatingModule && 'gating',
      modules.liquidityDeployer && 'liq',
      modules.stakingModule && 'stake',
      anyMetaModule && 'meta',
    ]
      .filter(Boolean)
      .join(' · ') || '—'

  const stepSub: Record<StepKey, string> = {
    contract: TYPE_LABEL[typeKey] ?? typeKey,
    modules: metaCount > 0 ? `${metaCount} added` : '—',
    gating: modules.gatingModule ? 'configured' : '—',
    liquidity: modules.liquidityDeployer ? 'selected' : '—',
    alignment: vault ? vaultLabel : '—',
    page: metadata.name.trim() ? 'set' : '—',
    review: '—',
  }

  /** One module slot's picker + its per-module config form — the existing slot behaviour (seeds
   * config defaults on select), re-housed into per-step bodies. */
  function renderSlot(slot: ModuleSlot) {
    const isMetaSlot = (META_CONFIG_SLOTS as readonly string[]).includes(slot.key)
    const metaSchema =
      isMetaSlot && metaConfigTypes[slot.key]
        ? getConfigSchema(metaConfigTypes[slot.key]!)
        : undefined
    const showMetaForm = Boolean(
      isMetaSlot && modules[slot.key] && metaSchema && metaSchema.fields.length > 0,
    )
    return (
      <div key={slot.key} className={styles.slot}>
        <ModuleSlotPicker
          slot={slot}
          value={modules[slot.key]}
          // Flag a slot whose module has unresolved validation errors, so a COLLAPSED/off-step slot
          // isn't silently blocking deploy. `metaErrors` is gated on `attempted`, so a pristine form
          // never reds. Only meta slots (overlay/tier/resolver) can carry config errors today.
          errorCount={slotErrorCount(slot.key, metaErrors)}
          onChange={(sel) => {
            setModules((m) => ({ ...m, [slot.key]: sel.address }))
            if ((META_CONFIG_SLOTS as readonly string[]).includes(slot.key)) {
              setMetaConfigTypes((m) => ({ ...m, [slot.key]: sel.configType }))
              const s = sel.configType ? getConfigSchema(sel.configType) : undefined
              if (s) setMetaValues((v) => ({ ...collectDefaults(s.fields), ...v }))
            }
          }}
        />
        {showMetaForm && metaSchema && (
          <div className={styles.moduleConfig}>
            <h3 className={styles.sectionTitle}>{metaSchema.title}</h3>
            <SchemaForm
              fields={metaSchema.fields}
              values={metaValues}
              onChange={(key, value) => setMetaValues((v) => ({ ...v, [key]: value }))}
              errors={metaErrors}
            />
            {slot.key === 'tier' && (
              <TierSupplyHelper nftCount={coreNftCount} values={metaValues} />
            )}
          </div>
        )}
        {slot.key === 'resolver' && metaErrors['resolver'] && (
          <p className={styles.error}>{metaErrors['resolver']}</p>
        )}
      </div>
    )
  }

  const slotByKey = (key: string) => pt.moduleSlots.find((s) => s.key === key)

  // ── Step bodies ─────────────────────────────────────────────────────────────
  function stepBody() {
    switch (stepKey) {
      case 'contract':
        return (
          <div className={styles.body}>
            <div className={styles.decision}>
              <h2 className={styles.question}>What are you launching?</h2>
              <p className={styles.lede}>
                The contract is fixed on deploy — pick the shape that fits the work.
              </p>
              <div className={styles.cards}>
                {PROJECT_TYPES.map((t) => (
                  <button
                    key={t.key}
                    type="button"
                    className={`${styles.bigCard} ${t.key === typeKey ? styles.bigSelected : ''}`}
                    onClick={() => pickType(t.key)}
                    aria-pressed={t.key === typeKey}
                  >
                    <span className={styles.bigCardName}>{TYPE_LABEL[t.key] ?? t.title}</span>
                    <span className={styles.bigCardSummary}>{t.summary}</span>
                    {t.learnMore && <TypeLearnLink slug={t.learnMore} />}
                  </button>
                ))}
              </div>
            </div>
            <div className={styles.formBlock}>
              <h3 className={styles.sectionTitle}>Details</h3>
              {/* styleUri is a page concern (rendered on the Collection-page step), freeMint is a
                  distribution/gating concern (rendered on the Gating step), and tokenBaseURI (ERC404
                  piece art) is rendered bespoke below (composed-URI preview `ImageSourceInput` can't
                  do through the generic text field) — all three share `values` state. */}
              <SchemaForm
                fields={visibleFields(pt.coreFields, advanced).filter(
                  (f) => f.key !== 'styleUri' && f.key !== 'freeMint' && f.key !== 'tokenBaseURI',
                )}
                values={values}
                onChange={(key, value) => setValues((v) => ({ ...v, [key]: value }))}
                errors={coreErrors}
              />
              {/* ERC404 piece art: previews the COMPOSED first piece (`<base>1`), not the raw base —
                  a raw-base preview would just fail to load (it isn't an image itself). Blank is
                  legal (submit.ts passes it through unchanged, no invented default); the review step
                  states the consequence explicitly when no resolver picks up the slack either. */}
              {typeKey === 'erc404' && pieceArtField && (
                <>
                  <ImageSourceInput
                    id="tokenBaseURI"
                    label={pieceArtField.label}
                    value={rawTokenBaseURI}
                    onChange={(v) => setValues((vals) => ({ ...vals, tokenBaseURI: v }))}
                    {...(pieceArtField.help ? { help: pieceArtField.help } : {})}
                    {...(pieceArtPreviewUri ? { previewValue: pieceArtPreviewUri } : {})}
                  />
                  {pieceArtPreviewUri && (
                    <p className={styles.help}>
                      First piece renders as <code>{pieceArtPreviewUri}</code> — a missing trailing
                      slash on the base is not added for you.
                    </p>
                  )}
                  {artHost !== null && (
                    <ArtUploadPanel
                      host={artHost}
                      onUploaded={(v) => setValues((vals) => ({ ...vals, tokenBaseURI: v }))}
                      {...(values['nftCount'] ? { supply: values['nftCount'] } : {})}
                    />
                  )}
                </>
              )}
              {/* The preset's supply ceiling, stated where both inputs are — not saved for Review.
                  `unitPerNFT` coin units per NFT against DN404's uint96 total supply is the whole
                  reason the bound exists, so the number is shown rather than asserted. */}
              {typeKey === 'erc404' && presetLimit.ceiling !== undefined && (
                <p className={supplyError ? styles.error : styles.help}>
                  {supplyError ??
                    `${presetLabel} mints ${formatCount(presetLimit.unitPerNFT ?? 0n)} coin units per NFT, ` +
                      `so this preset allows up to ${formatCount(presetLimit.ceiling)} NFTs.`}
                </p>
              )}
              {settingOtherOwner && (
                <p className={ownerNeedsAgent ? styles.error : styles.help}>
                  {ownerNeedsAgent
                    ? 'Creator differs from your wallet. Only a registered agent can deploy on behalf of another owner — this would revert. Clear it to use your own wallet.'
                    : 'Deploying on behalf of another owner (your wallet is a registered agent).'}
                </p>
              )}
              {/* ERC404: the declared-max carve disclosure gets a live allowance/depth preview so
                  the number being committed to (immutably) is priced in, not abstract. */}
              {typeKey === 'erc404' && advanced && (
                <CarveDisclosure declaredValue={values['declaredMaxAllowanceBps']} />
              )}
              {typeKey === 'erc404' && <BondNotice />}
            </div>
          </div>
        )

      case 'modules': {
        const slots = visibleSlots(
          ['stakingModule', 'resolver', 'overlay', 'tier']
            .map(slotByKey)
            .filter((s): s is ModuleSlot => !!s),
          advanced,
        )
        return (
          <div className={styles.body}>
            {advanced ? (
              <p className={styles.lede}>
                Compose optional modules — each states its effect. Everything here is part of the
                same deploy, and the metadata resolver below is wired once, permanently — it cannot
                be added or swapped after deploy. It's how a piece's art can differ by tier band
                instead of every piece looking identical.
              </p>
            ) : (
              <p className={styles.lede}>
                Optional modules — each states its effect, and skipping them is a complete launch.
                Token Tiers, the artist overlay and the metadata resolver are under{' '}
                <b>Advanced settings</b>; left alone, the collection deploys without them.
              </p>
            )}
            {slots.map(renderSlot)}
          </div>
        )
      }

      case 'gating': {
        const slot = slotByKey('gatingModule')
        const freeMintField = pt.coreFields.find((f) => f.key === 'freeMint')
        return (
          <div className={styles.body}>
            <p className={styles.lede}>
              Attach a gating module to restrict the mint — or leave it open. The module is
              configured after create by the collection owner.
            </p>
            {slot && renderSlot(slot)}
            {freeMintField && (
              <div className={styles.formBlock}>
                <h3 className={styles.sectionTitle}>Free mint (optional)</h3>
                <p className={styles.help}>
                  Reserve a slice of supply to hand out at zero cost — claimable once the mint
                  opens, not before. Its gating <b>scope</b> decides whether the gating module above
                  applies to free claims, paid buys, or both.
                </p>
                <SchemaForm
                  fields={[freeMintField]}
                  values={values}
                  onChange={(key, value) => setValues((v) => ({ ...v, [key]: value }))}
                  errors={coreErrors}
                />
              </div>
            )}
          </div>
        )
      }

      case 'liquidity': {
        const slot = slotByKey('liquidityDeployer')
        return (
          <div className={styles.body}>
            <p className={styles.lede}>
              Where the bonding curve graduates — the DEX the collection lists into on completion.
            </p>
            <p className={styles.help}>
              This choice also decides whether the community keeps earning after graduation. Only a{' '}
              <b>Uniswap V4</b> pool can carry the alignment hook that taxes the ETH side of every
              swap into the vault, for as long as that vault stays curated; <b>ZAMM</b> graduates
              into an untaxed pool, where the 19% taken at graduation is the whole of the
              community&rsquo;s take. The hook is a protocol-level switch, not a setting you make
              here.
            </p>
            {slot && renderSlot(slot)}
          </div>
        )
      }

      case 'alignment': {
        const bind = BIND_SOURCE[typeKey]
        const secondaryEarn = secondaryEarnSentence(typeKey)
        return (
          <div className={styles.body}>
            <div className={styles.decision}>
              <h2 className={styles.question}>How should this align?</h2>
              <p className={styles.lede}>
                {settlementMomentSentence(typeKey)} The ratio is a contract constant, so nobody can
                change what a settlement pays out. Pick the <b>community</b> you&rsquo;re aligning
                to, then its <b>vault</b>. This is what makes it not a grift.
              </p>
              {secondaryEarn && <p className={styles.lede}>{secondaryEarn}</p>}
              {/*
                ERC-404 has no fixed answer here: the pool pays the community for as long as the vault
                stays curated, or not at all, depending on the deployer chosen a step earlier. `useSwapTithe` asks it, and
                renders nothing while the read is in flight or when it does not come back — a step
                that flashes "untaxed" and then corrects itself has already misled the creator.
              */}
              {titheSentence && <p className={styles.lede}>{titheSentence}</p>}
              <p className={styles.help}>{NO_ROYALTY_SENTENCE}</p>
              <AlignmentTargetPicker
                vaults={vaults.data}
                isPending={vaults.isPending}
                isError={vaults.isError}
                selectedVault={vault}
                onSelectVault={setVault}
              />
              {vault && (
                <>
                  <div className={`noesis-bind ${styles.bind}`}>
                    <div className="cell">
                      {bind.label}
                      <b>{bind.value}</b>
                    </div>
                    <div className="arrow">→</div>
                    <div className="cell vault">
                      {vaultLabel} vault<b>19%</b>
                    </div>
                  </div>
                  <p className={styles.bindNote}>
                    The share is contract-enforced. <b>It can&rsquo;t be changed</b> after deploy.
                  </p>
                </>
              )}
              {missingVault && <p className={styles.error}>select an alignment vault</p>}
            </div>
          </div>
        )
      }

      case 'page':
        return (
          <div className={styles.body}>
            <p className={styles.lede}>
              The collection&rsquo;s page — name, description, and imagery. This is what visitors
              meet.
            </p>
            <CollectionMetaForm initial={metadata} onChange={handleMetadata} />
            {missingName && <p className={styles.error}>a collection name is required</p>}
            {pt.coreFields.some((f) => f.key === 'styleUri') && (
              <div className={styles.formBlock}>
                <h3 className={styles.sectionTitle}>Page style (optional)</h3>
                <SchemaForm
                  fields={pt.coreFields.filter((f) => f.key === 'styleUri')}
                  values={values}
                  onChange={(key, value) => setValues((v) => ({ ...v, [key]: value }))}
                  errors={coreErrors}
                />
                <StylePreviewControl
                  styleUri={values['styleUri'] ?? ''}
                  name={metadata.name}
                  description={metadata.description}
                  image={metadata.image}
                />
              </div>
            )}
          </div>
        )

      case 'review':
        return (
          <div className={styles.reviewGrid}>
            <div>
              <div className={styles.previewHead}>
                <span>Your collection page — live preview</span>
                <span>Nothing hidden</span>
              </div>
              <CollectionHeroPreview
                name={metadata.name}
                description={metadata.description}
                image={metadata.image}
                contractType={
                  typeKey === 'erc404' ? 'ERC404' : typeKey === 'erc721' ? 'ERC721' : 'ERC1155'
                }
                vaultName={vault ? vaultLabel : ''}
                className={styles.reviewFrame}
              />
            </div>
            <aside className={styles.summary}>
              <p className={styles.summaryHead}>Deploy summary</p>
              <dl className={styles.summaryList}>
                <div className={styles.summaryRow}>
                  <dt>Contract</dt>
                  <dd>{TYPE_LABEL[typeKey] ?? typeKey}</dd>
                </div>
                <div className={styles.summaryRow}>
                  <dt>Name</dt>
                  <dd>{metadata.name.trim() || '—'}</dd>
                </div>
                <div className={styles.summaryRow}>
                  <dt>Modules</dt>
                  <dd>{moduleChips}</dd>
                </div>
                <div className={styles.summaryRow}>
                  <dt>Aligned to</dt>
                  <dd>{vault ? `${vaultLabel} · 19%` : '—'}</dd>
                </div>
                {offersAdvanced && (
                  <div className={styles.summaryRow}>
                    <dt>Advanced</dt>
                    <dd data-testid="review-advanced">
                      {advancedSet.length > 0 ? advancedSet.join(' · ') : 'defaults'}
                    </dd>
                  </div>
                )}
              </dl>
              <div className={styles.permanence}>
                <span aria-hidden>▪ </span>Deploying is <b>permanent</b>. The contract, the modules,
                and the <b>alignment share</b> are fixed on-chain —{' '}
                <b>they can&rsquo;t be undone.</b>
              </div>
              <p className={styles.bindNote}>{NO_ROYALTY_NOTE}</p>
              {noPieceArt && (
                <p className={styles.bindNote}>
                  Your pieces will have no art — every id renders as a bare placeholder. You can add
                  a base URI later from collection admin; a metadata resolver cannot be added after
                  deploy, only wired now on the Modules step
                  {advanced ? '' : ' (under Advanced settings)'}.
                </p>
              )}
              {!metadata.image.trim() && (
                <p className={styles.bindNote}>
                  Launching without a cover image — you can add one anytime after.
                </p>
              )}
              <DeployGasBreakdown
                breakdown={embedBreakdownData}
                liveGas={gasEstimate.gas}
                liveLoading={gasEstimate.isLoading}
                gasPrice={gasPrice}
              />
            </aside>
          </div>
        )
    }
  }

  // The instance is deployed and its post-create step has not been answered yet: that step is the
  // whole page. The stepper behind it is spent — every input on it has already been sent.
  if (submit.isSuccess && submit.instance && postCreateStep && !postCreateDone) {
    return (
      <div className={styles.page}>
        <nav className={styles.crumb}>
          <Link href="/" className={styles.back}>
            ← noesis
          </Link>
        </nav>
        <div className={styles.shell}>
          <PostCreateEditionStep
            instance={submit.instance}
            chainId={forkChainId}
            title={postCreateStep.title}
            fields={postCreateStep.fields}
            onDone={() => setPostCreateDone(true)}
          />
        </div>
      </div>
    )
  }

  return (
    <div className={styles.page}>
      <nav className={styles.crumb}>
        <Link href="/" className={styles.back}>
          ← noesis
        </Link>
        <a
          href={appHref('/learn')}
          target="_blank"
          rel="noopener noreferrer"
          className={styles.back}
        >
          Learn how it works ↗
        </a>
      </nav>

      <div className={styles.shell}>
        {/* The backbone — stepper (top) + the truthful accreting manifest (pinned bottom). */}
        <aside className={styles.rail}>
          <p className={styles.railKicker}>
            Launch · {TYPE_LABEL[typeKey] ?? typeKey} — {STEP_DEFS.length} steps
          </p>
          <div className="noesis-stepper">
            {STEP_DEFS.map((s, i) => {
              const state = !applicable[s.key]
                ? 'na'
                : i === fullIdx
                  ? 'active'
                  : i < fullIdx
                    ? 'done'
                    : 'pending'
              return (
                <button
                  key={s.key}
                  type="button"
                  className={`step ${state} ${styles.step}`}
                  disabled={!applicable[s.key]}
                  onClick={() => applicable[s.key] && setStepKey(s.key)}
                >
                  <span className="n">{String(i + 1).padStart(2, '0')}</span>
                  <span className="lab">
                    {s.label}
                    <small>{stepSub[s.key]}</small>
                  </span>
                </button>
              )
            })}
          </div>

          {offersAdvanced && (
            <div className={styles.advanced}>
              <label className={styles.advancedLabel}>
                <input
                  type="checkbox"
                  role="switch"
                  className={styles.advancedCheck}
                  checked={advanced}
                  onChange={(e) => setAdvanced(e.target.checked)}
                />
                <span className={styles.advancedText}>Advanced settings</span>
              </label>
              <p className={styles.advancedHelp}>
                {advanced
                  ? 'Showing Token Tiers, the artist overlay, the metadata resolver and the creator-carve disclosure.'
                  : 'Off: tiers, the artist overlay and the creator-carve disclosure use their defaults. A launch needs none of them.'}
              </p>
              {!advanced && advancedSet.length > 0 && (
                <p className={styles.advancedHelp} role="status" data-testid="advanced-in-effect">
                  Still in effect: {advancedSet.join(', ')}. These deploy as set — turn Advanced
                  settings on to review or clear them.
                </p>
              )}
            </div>
          )}

          <div className={`noesis-manifest ${styles.manifest}`}>
            <p className={styles.manifestHead}>Manifest</p>
            <div className="mr">
              <span>Contract</span>
              <b>{TYPE_LABEL[typeKey] ?? typeKey}</b>
            </div>
            <div className="mr">
              <span>Supply</span>
              <b>{values['nftCount'] || '—'}</b>
            </div>
            <div className="mr">
              <span>Modules</span>
              <b>{moduleChips}</b>
            </div>
            <div className="mr">
              <span>Aligned</span>
              <b>{vault ? `${vaultLabel} · 19%` : '—'}</b>
            </div>
          </div>
        </aside>

        {/* The panel — step header, body, and the fixed footer (Back · Continue / Deploy). */}
        <div className={styles.panel}>
          <p className={styles.stepKicker}>
            Step {String(stepNumber).padStart(2, '0')} / {String(STEP_DEFS.length).padStart(2, '0')}{' '}
            — {STEP_DEFS[fullIdx]?.label}
          </p>

          {stepBody()}

          <div className={styles.footer}>
            <button
              type="button"
              className={styles.backStep}
              onClick={() => goStep(-1)}
              disabled={!prevStep}
            >
              {prevStep ? `← Back · ${prevStep.label}` : '←'}
            </button>

            {stepKey !== 'review' ? (
              <button type="button" className={styles.continue} onClick={() => goStep(1)}>
                Continue{nextStep ? ` · ${nextStep.label}` : ''} →
              </button>
            ) : !wallet ? (
              <div className={styles.connect}>
                <StateBlock variant="empty">connect your wallet to deploy</StateBlock>
                <WalletButton />
              </div>
            ) : (
              <button
                type="button"
                className={styles.continue}
                onClick={handleSubmit}
                disabled={busy || deployBlockers.length > 0}
              >
                {submit.isPending
                  ? 'Confirm in wallet…'
                  : submit.isConfirming
                    ? 'Deploying…'
                    : submit.isSuccess
                      ? 'Deployed — redirecting…'
                      : 'Deploy collection'}
              </button>
            )}
          </div>
          {stepKey === 'review' && wallet && deployBlockers.length > 0 && (
            <div className={styles.blockers}>
              <p className={styles.blockersHead}>Before you can deploy:</p>
              <ul className={styles.blockersList}>
                {deployBlockers.map((b) => (
                  <li key={`${b.step}:${b.message}`}>
                    <button
                      type="button"
                      className={styles.blockerJump}
                      onClick={() => {
                        if (b.advanced) setAdvanced(true)
                        setStepKey(b.step)
                      }}
                    >
                      <span>{b.message}</span>
                      <span className={styles.blockerStep}>Fix in {STEP_LABEL[b.step]} →</span>
                    </button>
                  </li>
                ))}
              </ul>
            </div>
          )}
          {submit.isError && <p className={styles.error}>transaction failed — try again</p>}
        </div>
      </div>
    </div>
  )
}
