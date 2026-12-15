# ms2fun-contracts

> **⚠️ Partial fossil reference — read the direction note.** This doc predates the current
> lean, onchain-only direction. Two things it gets wrong as *current* state:
> - **The Uniswap-LP alignment vaults are NOT retired.** As of 2026-07-01 the design is **two vault
>   families, creator's choice** — a **Liquidity family** (`UniswapV4LP` / `ZAMMLP`, both
>   first-class, running the 1/19/80 graduation split) alongside a **Yield family**
>   (`AlignmentEndowmentVault`, the Aave endowment, running principal-deposit + tithe-out). Neither
>   replaces the other. See [ADR-0008](../docs/decisions/0008-two-vault-families.md) +
>   [ADR-0003](../docs/decisions/0003-aave-alignment-vault.md) + [vault families](../docs/design/vault-families.md).
> - **The DAO/governance layer IS retired** (GrandCentral, Safe/Timelock voting, ShareOffering,
>   RevenueConductor) — the DAO-heavy governance/registration architecture documented below is the
>   fossil, kept because **EXEC404 / Cult Executives — the one live deployment — runs on this model
>   and is grandfathered forever.** Treat the governance sections as reference for the live fossil,
>   not the plan of record; the vault/LP mechanics are current.

Solidity contracts for the ms2.fun protocol — a curated launchpad for derivative art and tokens aligned to established crypto communities. Artists create projects bound to alignment vaults that buy and LP the target community's token via Uniswap V4.

## How It Works

1. **DAO approves alignment targets** — communities like Remilia (CULT) or Pudgy Penguins whose tokens the protocol aligns with
2. **Vault instances deploy** against approved targets — anyone can deploy, but MasterRegistry enforces the target is approved
3. **Artists create projects** (ERC404 bonding curves, ERC1155 editions, ERC721 auctions) bound to a vault
4. **Users buy/mint** — fees flow to the vault
5. **Vault converts fees** to the alignment token and deposits full-range V4 LP — creating permanent buying pressure and liquidity

For the **Liquidity (LP) vault family**, a single fee rule applies at every settlement: **1% protocol treasury, 19% alignment vault, 80% artist**. Artists contribute 20% toward the community they're aligned with and earn back vault LP yield proportional to their contributions over time. The **Yield vault family** (Aave endowment) runs a different, coexisting model — principal-deposit + tithe-out ([ADR-0003](../docs/decisions/0003-aave-alignment-vault.md)) — and the creator's family choice is the economic-model choice ([ADR-0008](../docs/decisions/0008-two-vault-families.md)).

## Repository Structure

```
src/
├── dao/                # GrandCentral (Mol*** DAO) + StipendConductor
├── master/             # MasterRegistryV1 (UUPS), FeaturedQueueManager
├── factories/          # ERC404, ERC1155, ERC721 factories and instances
├── vaults/             # UniAlignmentVault (V4), ZAMMAlignmentVault
├── registry/           # VaultRegistry, GlobalMessageRegistry
├── treasury/           # ProtocolTreasuryV1
├── interfaces/         # IAlignmentVault, IFactory, IFactoryInstance
├── libraries/          # Message packing, V4 helpers
└── shared/             # Common interfaces and utilities

test/                   # ~1190 tests
script/                 # Deployment scripts
docs/                   # Architecture and implementation plans
```

See [`../docs/KNOWLEDGE_GRAPH.md`](../docs/KNOWLEDGE_GRAPH.md) for the component graph across
`app/`/`contracts/`/`services/` and which families (vaults, liquidity-deployer modules, instance
lifecycles) have to be checked together when one changes, and
[`docs/spec/CONTRACT_GRAPH.md`](docs/spec/CONTRACT_GRAPH.md) for that same graph one level deeper:
every file in `src/`, what it inherits, and the real call edges between them.

## Getting Started

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation)

### Build & Test

```bash
forge install
forge build
forge test
```

### Deploy

```bash
# Use Forge's encrypted keystore (never store keys in env vars)
cast wallet import deployer --interactive

forge script script/DeployMaster.s.sol:DeployMaster \
  --rpc-url <rpc_url> \
  --account deployer \
  --broadcast
```

After initial setup, deploy the Timelock (`script/DeployTimelock.s.sol`) and migrate ownership (`script/MigrateOwnership.s.sol`).

## Core Systems

### Alignment Targets

DAO-approved community profiles stored in AlignmentRegistryV1 (the MasterRegistry checks a vault against it at registration). Each target has a title, description, metadata URI, asset list (tokens), and ambassador list (project-provided wallets). Vault instances must point at an approved target to be registered.

```solidity
// The registry owner registers a target
alignmentRegistry.registerAlignmentTarget("Remilia", "Cyber yakuza accelerationist cult", metadataURI, assets);

// The protocol deploys a vault for it through a vault factory (owner-only). The factory registers
// the vault in the MasterRegistry itself; registerVault is callable only by an active factory or
// the registry owner.
uniVaultFactory.deployVault(salt, token, targetId, IVaultPriceValidator(address(0)));
```

### Vault System

**Alignment Vaults** (`UniAlignmentVault`, `ZAMMAlignmentVault`) — share-based fee distribution with O(1) claims:
- Collects ETH from project instances (hook taxes, tithes, direct contributions)
- Converts to alignment token and deposits full-range LP (V4 or ZAMM depending on vault type)
- Issues shares proportional to contributions
- LP fees distributed to benefactors via delta-based claims

Fee equation:
```
LP Yield → 1% protocol cut + 99% benefactors (proportional to contributions)
```

### Factory System

Three factory types, one structural doctrine: single `createInstance(...)` entry point, `CreateParams` struct defined per-factory, component inputs validated against `ComponentRegistry`, any `msg.value` forwarded immediately to treasury (factories hold no ETH), factory registers the instance as its final act.

| Factory | Token Standard | Fee Model |
|---------|---------------|-----------|
| **ERC404 Bonding** (`ERC404Factory`) | Hybrid ERC20/ERC721 | 1% bonding fee (in reserve), 1/19/80 at graduation, V4 hook swap tax → vault |
| **ERC1155 Edition** (`ERC1155Factory`) | ERC1155 multi-token | 1% protocol + 19% vault + 80% artist on withdrawal |
| **ERC721 Auction** (`ERC721AuctionFactory`) | ERC721 | 1% protocol + 19% vault + 80% artist on settlement |

**Component Registry.** Pluggable module addresses (gating module, liquidity deployer, staking module, dynamic pricing module) must be approved in `ComponentRegistry` before use. Factories call `componentRegistry.isApprovedComponent(addr)` at creation time. The DAO governs the approval list via Timelock. Component slots per factory:

- **ERC404**: `LIQUIDITY_DEPLOYER` (required), `GATING` (optional), `STAKING` (optional). `features()` returns all three; `requiredFeatures()` returns `[LIQUIDITY_DEPLOYER]`.
- **ERC1155**: `GATING` (optional). `features()` returns `[GATING]` (plus `DYNAMIC_PRICING` when a module is configured on the factory); `requiredFeatures()` returns `[]`.
- **ERC721**: no component slots. `features()` and `requiredFeatures()` return `[]`.

**Agent delegation.** Agents are registered in MasterRegistry. A factory caller who is not the declared instance owner must be a registered agent (`masterRegistry.isAgent(msg.sender)`). If the check passes, the factory enables agent delegation on the instance. Agents interact with deployed instances directly — there are no factory relay functions.

**Staking (ERC404 only).** `ERC404StakingModule` is a singleton accounting backend (holds no ETH or tokens, all state keyed by instance address). Wired at instance creation if `stakingModule != address(0)`; activated post-deploy by the owner via `activateStaking()` (irreversible). Uses a Synthetix `rewardPerToken` model for ETH reward distribution to stakers.

All instances have an **immutable** vault reference set at construction. MasterRegistry enforces this at registration.

### Governance (GrandCentral + Timelock)

Mol***-pattern DAO governing the protocol through a Gnosis Safe with a 48-hour timelock:
- **Shares** = voting power, **Loot** = non-voting economic rights
- Proposal lifecycle: Submit → Sponsor → Vote → Grace → Process
- **Timelock**: all owner-gated operations (upgrades, registrations, parameter changes) must pass through a 48-hour delay before execution — giving users a credible exit window
- Conductor system: delegated admin/manager/governor permissions
- Ragequit: members burn shares for proportional treasury payout
- Controls: alignment targets, factory/vault registration, ambassadors, protocol params

### Security

- **Timelock** — Solady `Timelock` with 48h minimum delay sits between the DAO and all protocol contracts. Safe proposes, anyone executes after delay, Safe can cancel during the window. Prevents instant upgrades or fund redirection from a compromised Safe.
- **Immutable bindings** — instance-to-vault references are set at construction and cannot be changed
- **Open executor** — anyone can trigger timelocked execution after delay, preventing griefing

### Registry & Discovery

- **MasterRegistry** (UUPS) — enforcement layer for all registrations
- **GlobalMessageRegistry** — protocol-wide activity feed (buys, mints, sells) with 176-bit packed messages
- **FeaturedQueueManager** — competitive rental queue for homepage visibility
- **VaultRegistry** — vault/hook metadata and registration fees

## Documentation

- **[ARCHITECTURE.md](./docs/ARCHITECTURE.md)** — Full system architecture (start here)
- **[ADRs](../docs/decisions/)** — One locked architectural decision each

## Development

```bash
# Run all tests (~1190)
forge test

# Run specific test suite
forge test --match-contract AlignmentTargetsTest -v

# Run with gas reporting
forge test --gas-report

# Format
forge fmt
```

Solidity ^0.8.20. Uses Solady (Ownable, UUPS), Uniswap V4, DN404.

## License

MIT
