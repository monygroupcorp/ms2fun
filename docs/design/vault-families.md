# Vault families: Yield and Liquidity

A creator picks an alignment vault by **family first, venue second**: a **Yield** vault (the Aave
endowment) or a **Liquidity** vault (Uniswap V4 or ZAMM). Every family is a real, wired, selectable
path, and the choice is presented as a deliberate tradeoff rather than a default and its downgrades.
The architectural record is [ADR-0008](../decisions/0008-two-vault-families.md); this note covers the
mechanics, the per-venue economics and how they are verified.

## Motivation

The two families are different tools. A Liquidity vault seeds **real, tradeable liquidity** in the
aligned token: it builds a market, with price discovery and exit liquidity. The Aave endowment parks
WETH earning yield and never builds a market. A creator who wants depth in the aligned token needs the
first; a creator who wants a steady yield stream to the community needs the second.

All vault families live under `contracts/src/vaults/{aave,uni,zamm}` and implement `IAlignmentVault`.
The LP vaults were never removed from the code; an earlier direction to retire them in favour of a
single Aave vault is superseded by ADR-0008.

## Decisions

- **D1 — Two families, creator's choice.** `Yield` = `AlignmentEndowmentVault` (Aave); `Liquidity` =
  the LP vaults. Every LP venue is first-class; there is no single blessed LP default.
- **D2 — The grouping key is on-chain `vaultType()`.** Every vault self-reports its type:
  `AaveEndowment`, `UniswapV4LP`, `ZAMMLP`. A suffix of `"LP"` places a vault in the Liquidity family
  and the prefix names the venue. No new registry field and no parsing of human-readable names.
  `supportsCapability(YIELD_GENERATION)` is available as a secondary signal.
- **D3 — Economic models stay per-vault and coexist.** LP vaults run the 1% / 19% / 80% graduation
  split; the Aave endowment runs principal-deposit plus tithe-out
  ([ADR-0003](../decisions/0003-aave-alignment-vault.md)). The family choice *is* the economic-model
  choice, so the wizard surfaces the tradeoff instead of hiding it. The two models are not unified.
- **D4 — Uniswap V4 is the workhorse.** It is the deepest liquidity venue; ZAMM is offered but
  situational. Wizard ordering and copy reflect that (Uni first).

### Per-target LP wiring is an owner operation

An LP vault is registered as soon as its factory deploys it for an alignment target, but it cannot
provide liquidity until its pool key and price validator are wired. This is per alignment target and
recurs for every new target. Wiring is an owner/admin action, not a creator choice:

- **Uni V4:** `UniAlignmentVaultFactory.setVaultPoolKey` (`onlyOwner`; the factory owns the vault).
  `DeployCore` sets the native-ETH/token key from the network's V4 fee and tick spacing.
- **ZAMM:** the ETH/token pool key is baked in at deploy (`zammFeeOrHook` from config).
  `ZAMMAlignmentVault.setPoolKey` and the factory proxy `ZAMMAlignmentVaultFactory.setVaultPoolKey`
  (`onlyOwner`) allow re-wiring while the vault holds no liquidity.
- **Price validator:** a vault deployed with `IVaultPriceValidator(address(0))` falls back to the
  factory's `defaultPriceValidator`, the shared `UniswapVaultPriceValidator`, so the anti-sandwich
  guard on the liquidity add is non-zero.

### Venues are gated on wiring completeness

Every vault exposes `isLiquidityReady()`. An LP vault reports true only once its pool key and price
validator are set; the Aave endowment always reports true. The wizard offers an LP venue only when its
vault is both deployed and liquidity-ready, and renders an un-ready venue disabled with a note. A
creator therefore cannot pick a vault whose graduation would fail.

A target may opt into a subset of venues: each family is a per-`AlignmentTargetConfig` flag
(`deployUniVault`, `deployZAMMVault`), and a target without a given pool simply does not offer that
venue.

### Pool keys come from measurement, not a hardcoded fee tier

`contracts/script/ScanAlignmentPools.s.sol` is a read-only, per-target admin scan. Given an alignment
token, it enumerates the ETH/token pools per venue (Uni V4 native-ETH across all four fee tiers, Uni V3
for reference, ZAMM best-effort) with their active liquidity, and recommends the deepest V4 pool key to
wire. A single hardcoded fee tier is unsafe: on the mainnet archive fork, CULT's 0.3% native-ETH V4
pool is empty while its 1% tier is deep, so a hardcoded 3000 would have wired the vault to an empty
pool.

```sh
forge script script/ScanAlignmentPools.s.sol --sig "run(address)" <token> --fork-url $MAINNET_RPC_URL
```

Because targets are admin-curated, creators need a way to propose one; that intake is described in
[alignment-target-requests.md](alignment-target-requests.md).

### The Uni vault accepts ETH refunds mid-operation

`UniAlignmentVault.receive()` silently accepts ETH while its reentrancy guard is held; only ETH arriving
outside an operation counts as a contribution. During `convertAndAddLiquidity`, zRouter refunds leftover
swap dust and the PoolManager settles native ETH back to the vault. When `receive()` was
unconditionally `nonReentrant`, the mainnet-fork graduation walk showed that refund reverting and the
whole conversion failing, which would have broken every real Uni-vault conversion. `ZAMMAlignmentVault`
behaves the same way.

## Per-venue economics

This is the venue tradeoff a creator is choosing. The `/learn` page and the wizard's family-to-venue
step surface it; the on-chain guarantees are stated in NatSpec on each deployer module and pinned by
`contracts/test/factories/LpLockInvariant.t.sol`.

**The perpetual post-graduation tithe exists only on the Uniswap V4 venue, by design.**

| Venue | Post-graduation swap tithe to the vault | Mechanism |
| --- | --- | --- |
| **Uni V4** (default) | **Yes — perpetual.** Every swap taxes `hookFeeBips` of the ETH leg → alignment vault, forever (with a `queuedFees` retry lane). | `UniAlignmentV4Hook` on the graduated pool. |
| **ZAMM** (alternative) | **No.** `feeOrHook` is wired as a plain LP fee; there is no alignment hook. | Untaxed pool. |

On the alternative venue the vault receives the one-time 19% at graduation and nothing after. The
reason: Uniswap has the deepest liquidity and flow, so the perpetual alignment tax sits where fees are
highest and the marginal benefit of added depth is lowest. Seeding depth on another venue is itself the
greater alignment service, because it decouples the target from Uniswap, and taxing it would discourage
the more valuable action. Adding a tithe to the alternative venues was considered and rejected. The
venue choice is presented to creators as a tradeoff, not a downgrade.

### Graduation-LP permanence invariant

Graduation liquidity is permanently locked on every venue. No contract in the system exposes a callable
path that removes or withdraws it.

- **Uni V4:** the V4 position accrues to the singleton `LiquidityDeployerModule`, which calls
  `modifyLiquidity` inside its own `unlockCallback` and settles against itself. The module has no
  removal path, so the position is locked on the module.
- **ZAMM:** LP shares are minted to the ERC404 instance (`p.instance`). The instance is immutable and
  exposes no function that moves a foreign LP token; `withdrawDust` touches only its own DN404 units and
  bonding reserve.

The invariant is stated in NatSpec on `LiquidityDeployerModule` and `ZAMMLiquidityDeployerModule` and
pinned by `LpLockInvariant.t.sol`, which fails if a removal-shaped entry point is ever added to a
deployer module.

### Removed venue

A third LP venue, Cypher (Algebra Integral), was removed from the protocol before the Sepolia testnet,
both as an LP venue and as an alignment target. It was removed rather than disabled, so the
`vaultType()` taxonomy has three values.

## Verification

- `contracts/test/vaults/VaultFlavors.t.sol` — registration per family, `vaultType()`,
  `isLiquidityReady()`, the ZAMM pool-key wiring gate and `onlyOwner` access.
- `contracts/test/fork/VaultUniGraduationFork.t.sol` — a wired Uni vault converts alignment ETH into a
  live V4 LP position on the real mainnet PoolManager (native ETH/USDC 0.3% pool) via the real zRouter,
  asserting the position's liquidity equals the vault's booked LP units. Fork-gated: skips without
  `--fork-url`.
- `contracts/test/vaults/UniAlignmentVault.t.sol` —
  `test_ConvertAndAddLiquidity_acceptsZRouterDustRefund` covers the `receive()` behaviour above.
- `contracts/test/fork/LaunchDeployerGraduationFork.t.sol` — the ZAMM deployer module's
  `addLiquidity` against the live ZAMM V1 singleton.
- `contracts/test/factories/LpLockInvariant.t.sol` — the permanence invariant on both venues.
- `contracts/test/fork/script/ScanAlignmentPoolsFork.t.sol` — the pool scout on the archive fork.
- `ValidateSepolia._checkVaults()` reads the deployment's `vaults` array and asserts each vault is
  registered, its on-chain `vaultType()` matches, and LP vaults are liquidity-ready.
- Frontend: `app/src/lib/wizard/vaultFlavor.ts` derives `{ family, venue, ready }` from the multicalled
  `vaultType()` / `isLiquidityReady()` / `description()` (`useRegisteredVaults.ts`);
  `vaultFlavor.test.ts` covers grouping, ordering and the readiness gate. The fork walk
  `app/e2e/vault-flavors.spec.ts` drives the wizard's family-to-venue picker and checks that a
  Liquidity-to-Uni pick creates a collection bound to a `UniswapV4LP` vault.

Locally: `cd app && pnpm chain:fork`, then `pnpm chain:deploy`; `forge test`; `pnpm test:e2e`.

## Open

- **Mainnet-shaped wiring values.** The price-validator configuration and pool keys (including
  `zammFeeOrHook`) used on mainnet are to be confirmed on the archive fork before mainnet LP.
- **ZAMM end-to-end graduation before the venue is offered.** Before ZAMM is offered on a network, one
  end-to-end fork graduation on ZAMM confirms the split pays out (1/19/80 plus carve) and the LP shares
  land on `p.instance`. Fork tests skip without an RPC, so this is an operational check rather than a
  CI gate.
- **Vault security review.** The pre-mainnet vault review covers the LP vaults and the pool-key and
  validator wiring, including V4 LP mechanics, not only Aave.
