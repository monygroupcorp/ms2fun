# The contract graph: every file in `src/`, what it implements, what it calls

94 Solidity files in `src/`. This is the graph at the contract level — one level down from
`../../../docs/KNOWLEDGE_GRAPH.md`'s family view — built by reading every `is`/`import` in the
tree and the real call sites, not by category name. Read it with that file's §2 ("families that
must be changed together") already in mind; this is where those families actually live in code.

## 1. The hub: the two registries everything else points at

`master/MasterRegistryV1.sol` (`IMasterRegistry`) is the one contract every factory, instance,
module, vault and most registries import or hold a reference to (30 of the 94 files in `src/`
reference `masterRegistry`/`IMasterRegistry`). It exposes three distinct registration paths, not one:

| function | who calls it | what it admits |
|---|---|---|
| `registerFactory` (`:149`) | an `IFactory`-typed factory, once, at deploy | a factory producing tradable instances |
| `registerInstance` (`:235`) | a registered factory, per instance it creates | one ERC404/1155/721 instance or Aave vault |
| `registerVault` (`:353`) | each vault factory's `deployVault`, inline (in `src/` since 2026-12-08 for all three; on mainnet the live Uni/ZAMM factories predate that and were registered by `DeployCore`'s separate step, see §2) | a vault against an alignment target |

`master/AlignmentRegistryV1.sol` (`IAlignmentRegistry`) is the second hub: it curates alignment
targets, seats ambassadors (`isAmbassador`, read by `AlignmentEndowmentVault.execute`), and holds
`ReferencePool` pins per `(targetId, token)` (kind 0 = Uniswap V3 pool via its own `IUniswapV3Factory`
check, kind 1 = ZAMM via `IZAMMReferenceCheckpointFactory`/`IZAMMReferenceCheckpoint`, V4_REFERENCE =
the hookless V4 checkpoint — see §4). `rotateCommunityPayout` authorizes on `msg.sender ==
communityPayout[targetId]`, so **any contract this registry trusts by address is trusted as if it
were a vault** — the reason `AlignmentEndowmentVault.execute`'s denylist (`:896`) includes the
registry itself (see §2's note on that function).

## 2. Vault family — `IAlignmentVault` × 3, all three self-registering

| contract | inherits | factory | factory inherits | self-registers? |
|---|---|---|---|---|
| `vaults/aave/AlignmentEndowmentVault.sol` | `ReentrancyGuard, Ownable, IAlignmentVault` | `AlignmentEndowmentVaultFactory.sol` | `SafeOwnable, IFactory` | **yes** — `deployVault` calls `registerVault` itself |
| `vaults/uni/UniAlignmentVault.sol` | `ReentrancyGuard, Ownable, IUnlockCallback, IAlignmentVault` | `UniAlignmentVaultFactory.sol` | `SafeOwnable, IFactory` | **yes** — `deployVault` calls `registerVault` itself |
| `vaults/zamm/ZAMMAlignmentVault.sol` | `IAlignmentVault, Ownable, ReentrancyGuard` | `ZAMMAlignmentVaultFactory.sol` | `SafeOwnable, IFactory` | **yes** — `deployVault` calls `registerVault` itself |

**2026-12-08 correction.** Until this date the Uni and ZAMM vault factories were not `IFactory` and
did not self-register: `deployVault` only deployed, and `script/DeployCore.sol` /
`script/SeedSepolia.s.sol` called `registerVault` as a later, separate transaction — a vault deployed
any other way, or by a future script that dropped that second call, would compile, deploy, and sit
unregistered with nothing in `src/` to flag it. Writing this graph surfaced the asymmetry; the fix
(both factories now implement `IFactory` and self-register with an on-chain-derived name and
factory-hardcoded metadataURI, exactly mirroring `AlignmentEndowmentVaultFactory`) landed in the same
change that added this document. Each factory must still be registered once as an active `IFactory`
via `MasterRegistryV1.registerFactory` (an owner-only call, done in `script/DeployCore.sol` before
any vaults are deployed through it) before its self-registration can succeed — this is the same
precondition the Aave factory has always had.

**2026-12-14 note: the chain runs the pre-correction factories.** Mainnet launched on 2026-12-13
(`deployments/mainnet.json`, deploy block 26616827) from `main` as it stood before this branch
merged, so the live `factories.UNI` (`0x738d…4ACf`) and `factories.ZAMM` (`0xE34E…A017`) are the
old form: not `IFactory`, not registered as factories, and their ten launch vaults were put on the
roster by `DeployCore`'s separate `registerVault` step. Three consequences, each a place this file
and the chain now disagree on purpose:

- A vault deployed on mainnet through either live factory is **not** self-registered. It needs
  `registerVault` from the registry owner, which since the ownership handover is the Timelock, so
  the call is a Safe-proposed, Timelock-executed batch. Nothing on chain flags the gap.
- The self-registering form in `src/` describes the *next* deployment of these factories, not the
  current one. Putting it on mainnet means deploying a new factory, registering it as an active
  `IFactory` through the Timelock, and re-pointing the deploy record's `factories.UNI`/`ZAMM`;
  the vaults already deployed stay owned by the old factory and keep working.
- The scoped audit of this change (`../../audits/2026-12-08-vault-factory-self-registration.md`,
  whose §5 records the post-launch state) added two guards that also live only in `src/` until such
  a redeploy: one vault per `(target,
  token)` per factory (`canonicalVault`), and a vault-name cap of 320 bytes in `MasterRegistryV1`
  so a 256-byte target title can still have a vault. The second is a UUPS upgrade of the registry,
  the first a factory redeploy.

`contracts/deployments/mainnet.json` is the record of what the chain runs; `src/` is the record of
what the next deploy would run. When they differ, say which one a sentence is about.

All three implement the same `IAlignmentVault` fee-split law (see `KNOWLEDGE_GRAPH.md` §2) and the
same `IVaultPriceValidator`-gated anti-sandwich floor on their fee-token sale (§4). `UniAlignmentVault`
and `ZAMMAlignmentVault` additionally share `shared/RouteAcquirer.sol` for best-route token
acquisition and both sell fee tokens for ETH through the single vendored `peripherals/zRouter.sol`
(the INV-1 allowance invariant in `RISK_REGISTER.md` covers exactly these two call sites). The Aave
vault instead holds Aave-supplied `stataToken` shares and has no swap-router dependency at all —
it is economically a different machine wearing the same interface, which is why its `execute`
(`:846`) needs a bespoke denylist (`:896`) that the LP vaults have no equivalent of.

## 3. Graduation liquidity — `ILiquidityDeployerModule` × 2, and the V4 hook

| contract | inherits | routes fees into |
|---|---|---|
| `factories/erc404/LiquidityDeployerModule.sol` | `IUnlockCallback, ILiquidityDeployerModule, Ownable` | `UniAlignmentVault.receiveContribution`, via the vendored `zRouter` |
| `factories/erc404zamm/ZAMMLiquidityDeployerModule.sol` | `ILiquidityDeployerModule, Ownable` | `ZAMMAlignmentVault.receiveContribution` |

Both implement `ILiquidityDeployerModule` (itself `IComponentModule`, §6) and are the graduation-time
counterpart to §2's vaults — an `ERC404BondingInstance` holds one of these by address and calls it
once at graduation. `factories/erc404/hooks/UniAlignmentV4Hook.sol` (`IAlignmentHook, ReentrancyGuard,
Ownable` — `IAlignmentHook` extends Uniswap's `IHooks`) is a *third*, parallel fee-collection path:
instead of a one-time graduation deploy, it taxes every post-graduation swap on its V4 pool and
routes the tithe into the same vault contract. It's minted by `UniTitheHookFactory.sol`
(`IAlignmentHookFactory, Ownable`) using `HookAddressMiner.sol`, a library that mines a `CREATE2`
salt producing an address whose low bits encode which hook callbacks are active (V4's permission
scheme). There is no ZAMM equivalent of the hook — ZAMM has no concept of a per-pool hook, so its
only tithe path is the one-time `ZAMMLiquidityDeployerModule` deploy. **This asymmetry is structural,
not a gap**: a change to "how swap fees reach the vault" on the Uni side has two call paths
(hook + deployer module) to check; on ZAMM there is only one.

`shared/RouteAcquirer.sol` (`IRouteAcquirer`) is the shared best-route execution surface both LP
vaults use to sell fee tokens: a stateless, ownerless contract whose venue enum must stay in the
same order as the upstream `zQuoter.AMM` enum it mirrors (comment at `:23` — an upstream enum
reorder silently breaks source mapping here, nothing in this repo would catch it). It falls back
through a generic multi-venue sweep unless a target has a known-venue hint set in
`AlignmentTargetConfig` (the mechanism `rotatable-acquisition` built — see `KNOWLEDGE_GRAPH.md` §4
for the live ZAMM-hint history).

## 4. Price & reference-pool layer

| contract | role |
|---|---|
| `interfaces/IVaultPriceValidator.sol` | the anti-sandwich floor interface both LP vaults call before accepting a swap result |
| `peripherals/UniswapVaultPriceValidator.sol` | the one implementation; reads a Uniswap V3 pool directly, or delegates to `IZAMMTwapCheckpoint` for a ZAMM-kind reference |
| `peripherals/V4PriceCheckpoint.sol` (`IV4PriceCheckpoint`) | the hookless-V4 TWAP checkpoint (`V4_REFERENCE` kind); written by `convertAndAddLiquidity`'s own sweep call, not a keeper (see `KNOWLEDGE_GRAPH.md` §4) |
| `peripherals/ZAMMReferenceCheckpoint.sol` + its `...Factory` | the ZAMM-kind TWAP checkpoint; one per ZAMM pool, minted by its factory |
| `shared/libraries/ReferenceQuote.sol` | the single switch: reads `AlignmentRegistryV1.getReferencePool`, dispatches to `V4PriceCheckpoint` directly for `V4_REFERENCE`, or to `IVaultPriceValidator.quoteEthForTokensVia(pool, kind, twapWindow, ...)` for every other kind. Fails closed — `NoReferencePool()` on an unset pin, never a silent zero. |

This is the layer `launch-reference-pools` and `ms2-v4-reference-self-poke` (both referenced in
`KNOWLEDGE_GRAPH.md` §4) actually sit in: a target with no `ReferencePool` pinned reverts every
convert on that target, by design, until someone calls `AlignmentRegistryV1.setReferencePool`.

## 5. Instance families — `IInstanceLifecycle` × 3

| contract | inherits | notable internal split |
|---|---|---|
| `factories/erc404/ERC404BondingInstance.sol` | `ERC404BondingStorage, IInstanceLifecycle, IGraduationSkipNFTTarget` | logic/storage split across three files (below) |
| `factories/erc1155/ERC1155Instance.sol` | `Ownable, ReentrancyGuard, IInstanceLifecycle` | single file; own `IERC1155Receiver` nested at `:989` |
| `factories/erc721/ERC721AuctionInstance.sol` | `ERC721, Ownable, ReentrancyGuard, IInstanceLifecycle` | single file |

The ERC404 family is the only one split across layers for bytecode-size reasons (a comment pattern
repeated at `CurveParamsComputer.sol:24`): `ERC404BondingStorage.sol` (`abstract contract ... is
DN404, Ownable, ReentrancyGuard` — `DN404` is the vendored `lib/dn404` ERC404 standard) holds state;
`ERC404BondingOps.sol` (`is ERC404BondingStorage`) and `ERC404BondingInstance.sol` split the
behavior over that shared state — the kind of split where a storage-layout mistake between the two
would not be caught by either file's own tests in isolation. Satellite helpers: `LaunchManager.sol`
(graduation presets, owned by `ERC404Factory`), `CurveParamsComputer.sol` (separate contract purely
to keep `ERC404Factory` under the EIP-170 size limit — see `test/factories/erc404/eip170-diet-gate.sh`
in the gate set), `DeployBondEscrow.sol` (reads one state getter off the instance, `graduated()`, and
has no graduation trigger of its own — it is told, never asks), `ERC404StakingModule.sol`
(`IComponentModule, Ownable` — a Synthetix-style streaming-rewards module, authorized only for a
MasterRegistry-registered instance).

## 6. Pluggable components — `IComponentModule`

`interfaces/IComponentModule.sol` is a thin, metadata-only marker (`metadataURI()` /
`setMetadataURI()` — no execution hooks of its own). Contracts implementing it so a frontend can
render self-described info without hardcoding per-type UI: `DynamicPricingModule`,
`ERC404StakingModule`, `LiquidityDeployerModule`, `ZAMMLiquidityDeployerModule`, and (transitively,
through `IGatingModule`/`IMetadataResolver` extending it) every gating module and metadata resolver
in §7.

`registry/ComponentRegistry.sol` is the DAO/Timelock-owned allowlist, and it is actively,
tag-scoped-ly wired into both instance factories — more thoroughly than its top-of-file comment
described until this doc's own pass corrected it (the previous text named gating as "the first
component type," which read as the only one; the real call sites cover eight tags, in
`master/libraries/FeatureUtils.sol`: `GATING`, `LIQUIDITY_DEPLOYER`, `DYNAMIC_PRICING`, `STAKING`,
`ALIGNMENT_HOOK`, `RESOLVER`, `OVERLAY`, `TIER`). `ERC1155Factory.sol` and `ERC404Factory.sol` both
call `componentRegistry.isApprovedForTag(address, tag)` — not the untagged `isApprovedComponent` —
at every point they accept a user-supplied component address: gating module, dynamic pricing module,
staking module, liquidity deployer, curve computer, and each metadata resolver/overlay/tier slot
(`ERC404Factory.sol:309,314,361,427,435,442,476,543-545,560`). The tag-scoping matters on its own: it
stops a right-approved, wrong-slot module (a liquidity deployer address passed where a gating module
is expected) from being accepted just because *some* tag approved it. `isApprovedComponent`
(untagged) exists on the interface and is not called from any factory in this tree — harmless today,
but don't read its presence as evidence a component is slot-checked.

## 7. Metadata pipeline

`metadata/MetadataResolverRouter.sol` composes an ordered list of child `IMetadataResolver`s behind
one resolver — `MetadataOverlayModule`, `TierRevealModule` and `TokenTierBandResolver` are the three
children in this tree today, each independently `Ownable` and each independently calling back into
`masterRegistry` to authorize. `metadata/OnchainImageStore.sol` and `metadata/SafeResolverLib.sol`
(a `library`, not a module) round out the pipeline — the library's name states its own job: calling
into an untrusted child resolver without one bad resolver reverting the whole chain.

## 8. Everything else

- **Other registries** (no cross-calls into §1-7's hot paths; each independently `Ownable`/UUPS and
  `masterRegistry`-gated): `registry/CurationRegistry.sol`, `registry/ProfileRegistry.sol`,
  `registry/FrontendRegistry.sol`, `registry/GlobalMessageRegistry.sol`,
  `master/AlignmentTargetRequestRegistry.sol`, `master/FeaturedQueueManager.sol`.
- **Treasury**: `treasury/ProtocolTreasuryV1.sol`, `treasury/ProtocolOwnedLiquidityV1.sol`
  (`IUnlockCallback` — settles V4 liquidity directly, independent of §2's vaults).
- **Gating**: `gating/MerkleGatingModule.sol` (`IGatingModule, IMerkleGatingModule, Ownable`) — an
  `IComponentModule` (§6) consumed by instance creation flows for allowlist mints.
- **Read path**: `query/QueryAggregator.sol` (`SafeOwnableUUPS`) — the one contract that defines its
  own narrow read-only interfaces to nine other contract shapes (`IFeaturedQueueManager`,
  `IERC404Balance`, `IERC1155Balance`, `IERC1155EditionReader`, `IERC404StakingHost`,
  `IERC404Staking`, `IERC404Card`, `IERC721Card`, plus `IAlignmentVault` directly) purely to batch
  reads for the frontend. It is the one place in `src/` that intentionally knows about every family
  at once; a new field any family's card needs to expose goes here too, or the frontend can't batch
  it.
- **Vendored foundations** (`contracts/lib/`, not audited by this repo's own process):
  `aave-address-book`, `createx-forge`, `dn404`, `openzeppelin-contracts`, `solady`, `solmate`,
  `v2-core`/`v3-core`/`v3-periphery`/`v4-core` (Uniswap), `zRouter`, `zamm`. `peripherals/zRouter.sol`
  and the ZAMM/V3/V4 pool interfaces throughout `src/` are hand-vendored copies read against these,
  not live imports — see `RISK_REGISTER.md`'s INV-1 entry for the one place that distinction already
  matters ("never diffed against the deployed router's bytecode").

## Keeping this current

Same rule as `KNOWLEDGE_GRAPH.md`: append a dated correction, don't rewrite a stale line. A contract
added, removed, or re-pointed at a different hub changes this file in the same PR.
