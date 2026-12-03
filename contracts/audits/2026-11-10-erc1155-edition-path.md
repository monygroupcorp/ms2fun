# ERC1155 edition path: review of the changes since the 2026-09-17 audit

**Scope:** `ERC1155Instance`, `ERC1155Factory`, `DynamicPricingModule` and `MerkleGatingModule`, with the
interfaces they declare (`IDynamicPricingModule`, `IMerkleGatingModule`, and `IGatingModule` as far as
the edition path calls it).
**Diff:** `git diff 238b0131 5af3b8f6 -- contracts/src/factories/erc1155 contracts/src/gating`. `238b0131`
is the base of the 2026-09-17 audit (`contracts/audits/2026-09-17-pre-testnet.md`), and `5af3b8f6` is
`main` when this review ran. Line numbers below are at `5af3b8f6` unless they name the audit base.
**Proofs:** `contracts/test/audit/ERC1155EditionPathReview.t.sol`. Each test passes when the behaviour
it names is present.
**Fixes:** none. This is a report only: no file under `contracts/src` changed.

## Result

**No finding at Low or above.** The review found four Info observations. Three are new with this diff
and one is carried over from the audit unchanged. Each has a passing test. The two structural changes,
EIP-1167 clones and the CreateX permissioned salt, hold under every attack tried (section 3).

| ID | Severity | Observation | Proof |
|---|---|---|---|
| I-1 | Info | An edition can be created already closed, which contradicts the comment on `_validateSchedule` | `test_I1_anEditionCanBeCreatedAlreadyClosed` |
| I-2 | Info | Anyone's first mint ends the creator's window to correct the schedule | `test_I2_aStrangersFirstMintFreezesTheSchedule` |
| I-3 | Info | The per-wallet ceiling limits addresses, not people | `test_I3_theCeilingBindsAnAddressNotAPerson` |
| I-4 | Info, carried | A collection created while the factory has no treasury keeps a zero treasury for life and strands 1% of each withdraw | `test_I4_aZeroTreasuryCollectionStrandsTheProtocolLeg` |

## 1. What changed

Nine commits touch these files after the audit base. Four of them change behaviour:

| Commit | Change |
|---|---|
| `5f62e7aa` | The factory hands CreateX a permissioned salt, so a deployment address is bound to the factory and the caller (audit L-1) |
| `a1e6d958` | Editions get a close time and a per-wallet ceiling, enforced on both the paid and the free path, and editable until the first mint |
| `eae38eff` | The instance's four immutables become storage that is set once |
| `a9b69d3b` | Collections are EIP-1167 clones of one implementation, and the constructor becomes `initialize` |

The rest (`4648ff5d`, `58af3f51`, `ca1b3c34` and two merges) change comments only, or remove a
reference to `PromotionBadges`.

Per file:

- `ERC1155Instance.sol`: 355 lines changed. New code covers the clone guard (`:220`, `:227-229`,
  `:245-246`), the schedule (`:150-158`, `:378-382`, `:455-460`, `:476-487`), the close-time and
  ceiling checks on `claimFreeMint` (`:336-342`, `:356`) and `mint` (`:602-609`, `:640`), and the
  shared `_requireOwnerOrAgent` (`:368-373`). That last one replaces four identical copies of the same
  branch and does not change behaviour.
- `ERC1155Factory.sol`: 86 lines changed. It adds the immutable `instanceImplementation` (`:42`, with a
  zero check at `:76`), deploys the clone and calls `initialize` in the same transaction (`:139-153`),
  and uses `CreateXSalt` at the deploy (`:139`) and in the preview (`:234-236`).
- `MerkleGatingModule.sol`, `IMerkleGatingModule.sol`, `IGatingModule.sol`: comments only.
- `DynamicPricingModule.sol`, `IDynamicPricingModule.sol`: **no diff**. The module was read at
  `5af3b8f6` (`:35-62`), but there is nothing new in it to review.

## 2. Observations

### I-1: an edition can be created already closed

`_validateSchedule` (`ERC1155Instance.sol:378-382`) compares the close time with `openTime`, and with
`block.timestamp` only when `openTime == 0`. `addEdition` does not check `openTime` against the clock,
so an `openTime` in the past paired with a later `closeTime` that is also in the past passes
validation. The edition is created already closed. The comment at `:375-377` says "an edition is never
created or rescheduled into a window already over", and this case contradicts it.

**Impact:** only the owner or a delegated agent can do this, and the edition has no mints, so
`setEditionSchedule` can still correct it (`:480`). The test creates an edition that opened two days ago
and closed one day ago, then shows that `mint` reverts `EditionClosed`.

### I-2: anyone's first mint ends the creator's correction window

`setEditionSchedule` refuses once `edition.minted > 0` (`:480`). Its documentation (`:466-469`) gives
the reason: a paying collector chose the stated end and ceiling. Any wallet can make the first mint,
paid or free, as soon as an edition opens. For an edition with `openTime == 0`, which opens at once,
the creator can correct only until someone else buys. The test sets a one-hour close time by mistake,
has a stranger mint one token, and shows that the creator's correction then reverts
`EditionAlreadyMinted`.

**Impact:** no value moves, and the creator can still add a corrected edition. This is the documented
trade-off, recorded so the "editable until the first mint" wording is not read as a window the creator
controls. A creator who wants a window under their control can set a future `openTime`.

### I-3: the per-wallet ceiling limits addresses

`editionMintedBy` is keyed on `msg.sender` (`:158`, checked at `:340` and `:607`). One person with N
addresses can take N times the ceiling. The test mints five tokens from five addresses under a ceiling
of one. The ceiling cannot be dodged by transferring tokens out between mints, because it counts mints
rather than balances (`:155-157`); `ERC1155EditionSchedule.t.sol:273` covers that case. An allowlist
(`MerkleGatingModule`, whose per-user cap is also keyed by address) is the existing tool for a ceiling
per person.

### I-4 (carried, unchanged in substance): a zero treasury is fixed for the collection's life

The audit recorded this at `2026-09-17-pre-testnet.md:735`. The factory's constructor does not set
`protocolTreasury` (`ERC1155Factory.sol:66-83`). Any collection created before `setProtocolTreasury`
(`:200-205`) is initialized with a zero treasury (`:162`, `ERC1155Instance.sol:265`). `withdraw` then
skips the 1% transfer (`:684-686`) but still counts the full amount in `totalWithdrawn` (`:674`), so
that 1% stays in the collection with no way out. The clone change moves `protocolTreasury` from an
immutable to set-once storage, and no setter was added, so a later `setProtocolTreasury` on the
factory does not reach existing collections. The test shows both effects.

The window is the gap between `DeployCore.sol:516` and `:519` (constructor, then
`setProtocolTreasury`), as it was at the audit. The audit's suggestion still applies: reject a zero
treasury in `initialize` for parity with `ERC721AuctionInstance`.

## 3. Hypotheses tested and found defended

- **Seizing the implementation.** The implementation's constructor sets `_initialized`
  (`ERC1155Instance.sol:227-229`), so `initialize` reverts on it (`:245`). Its owner is zero, so every
  `onlyOwner` and owner-or-agent path is closed, and it holds no balances. It contains no
  `selfdestruct` or `delegatecall`, and a clone delegatecalls only into the implementation's code,
  never its storage. Covered by `ERC1155CloneInitialization.t.sol:76`.
- **Front-running `initialize` on a fresh clone.** The factory deploys the clone (`ERC1155Factory.sol:144`)
  and initializes it (`:152`) in one call, and CreateX makes no call out to a third party in between.
  A second `initialize` reverts (`:245`), which `ERC1155CloneInitialization.t.sol:87` covers. Solady's
  `_initializeOwner` has no guard of its own (`lib/solady/src/auth/Ownable.sol:85`), but `initialize`
  is its only caller (`ERC1155Instance.sol:254`).
- **A hand-made clone posing as a collection.** Anyone can clone the implementation and call
  `initialize` with a `_factory` and `masterRegistry` of their choosing. This gives them nothing they
  did not already have at the audit base, where anyone could deploy the same bytecode with any
  constructor arguments. A collection is genuine because `MasterRegistryV1` registered it, not because
  of what it reports about itself. The two places on this path that read a factory get it from the
  registry: `MerkleGatingModule.configureFor` (`MerkleGatingModule.sol:81`) and the factory's own
  `registerInstance` (`ERC1155Factory.sol:153`).
- **Values set once being rewritten.** `genesisVault`, `masterRegistry`, `globalMessageRegistry`,
  `protocolTreasury` and `weth` are assigned only in `initialize` (`ERC1155Instance.sol:262-266`).
  `vault` can also be changed by `migrateVault` (`:765`), which already existed and is owner-only,
  and settlement still reads the pinned `genesisVault` (`:679`).
- **Squatting a creator's address.** The salt is `deployer ‖ 0x00 ‖ bytes11(keccak256(creator, salt))`
  (`CreateXConstants.sol:37-40`), which puts CreateX on its permissioned path. Only the factory can
  deploy there, and the 11 bytes it keeps (88 bits) bind the caller. To land on a victim's address, an
  attacker would need a second preimage of those 88 bits, which takes about 2^88 hashes. A birthday
  collision (about 2^44 hashes) only ever collides two of the attacker's own entries. The deploy
  (`ERC1155Factory.sol:139`) and the preview (`:234-236`) agree. Covered by `CreateXSaltSquat.t.sol`
  (`:62`, `:82`, `:108`, `:123`).
- **The ceiling across the two mint paths.** A free claim spends one unit of the ceiling (`:340`,
  `:356`) and a paid mint spends `amount` (`:607`, `:640`). Both enforce it before any state changes.
  `editionMintedBy + amount` is checked arithmetic, so an extreme `amount` reverts and cannot wrap
  around.
- **A gating module recording a mint that never happens.** The close-time and ceiling checks run
  before `gatingModule.onMint` (`:602-609` before `:615-618`), so a module's claim counter cannot
  advance for a mint that is about to revert. If the supply check later reverts, the whole call,
  including `onMint`, unwinds.
- **The free reserve against the close time.** After an edition closes, the free-mint reserve it still
  holds is no longer claimable (`:336-337`). That is intended ("the free allocation is part of the
  drop", `:335`), and since no ETH sits behind a free claim, nothing is stranded.

## 4. Not covered

- **Anything outside these four contracts and their interfaces.** That includes the readers of the
  edition struct (`QueryAggregator.getERC1155EditionsBatch`, whose unbounded-batch note from the audit
  at `2026-09-17-pre-testnet.md:739` was not re-checked), `GlobalMessageRegistry`, the alignment
  vaults that `withdraw` pays, and `SmartTransferLib`.
- **Code these contracts carry unchanged from the audit base.** That covers `withdraw`,
  `retryVaultContribution`, `claimVaultFees`, `claimAllFees`, `migrateVault`, the ERC-1155 transfer and
  approval functions, the reserve-from-supply arithmetic, and all of `DynamicPricingModule` (including
  whether batch and single-unit pricing agree in their rounding). The audit read them; this review read
  them only where new code calls into them.
- **The off-chain merkle builder.** `app/src/lib/merkle.ts` was not compared byte for byte with the
  module's leaf format. The diff changed only comments on the contract side.
- **Deployment.** The implementation was not checked against the EIP-170 size limit, and no deploy or
  fork run was made. The proofs use `MockMasterRegistry` and a minimal vault, not the live registry.
- **Clone gas.** The extra cost of `delegatecall` on every collection call was not measured.
- **Automated tools.** Slither, fuzzing and invariant runs were not part of this review beyond the
  existing suite that the gate runs.

## 5. How it was checked

- `forge test --match-path test/audit/ERC1155EditionPathReview.t.sol`: 4 passed, 0 failed.
- Contracts gate (`forge fmt --check`, `forge build`, the EIP-170 diet gate,
  `FOUNDRY_PROFILE=ci forge test`, and the v4 real-settlement suite): see section 6.
- `git diff 238b0131 HEAD -- contracts/src` is the same as at `5af3b8f6`. This branch adds only the test
  file and this report.

## 6. Gate result

Run on this branch (`c1f6dbee`, the proofs on top of `5af3b8f6`). The contracts gate exited 0:
`forge fmt --check` and `forge build` were clean and the EIP-170 diet gate passed.
`FOUNDRY_PROFILE=ci forge test` ran 245 suites: 2,626 passed, 0 failed, 31 skipped. That count includes
the four proofs above. The v4 real-settlement suite ran 4 suites: 26 passed, 0 failed.
`git diff 5af3b8f6 HEAD -- contracts/src contracts/script` is empty.
