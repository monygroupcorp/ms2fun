# Comments in `contracts/src`

A comment in a contract is read by an auditor, an integrator reading the ABI, and the next person
to change the code. Each of them has the code open. A comment earns its place only by telling them
something the code cannot: what must stay true, what constrains the code from outside, who can do
what, or why it is shaped the way it is. Everything else is something they read and then have to
check against the code, and the first time it disagrees with the code it does harm.

This file is the standard. `AGENTS.md` carries the short form.

## What a comment is for

A comment earns its place when it states one of these, and states it as a fact about the code as it
is today:

- **A hidden invariant.** Something every path must preserve that no single line shows: "`sum(pendingETH)
  == totalPendingETH` after every conversion", "a withdrawal moves the share price, never the shares".
- **A constraint from outside.** A limit the code answers to but does not contain: EIP-170, a
  `via_ir` size cliff, an external protocol's rounding, a selector another contract calls verbatim.
- **An attack surface and its guard.** Who could abuse this path, how, and which check stops them.
  "A call routed through `data` could move the position out without debiting `totalPrincipal`, so
  `execute` refuses the position as a target."
- **A trust statement.** Who can call this, what gates it, and what the caller is trusting. Said as
  a rule, not as an audit status.
- **A why no reader would guess.** The reason for an order of operations, an unchecked block, a
  constant's value, a choice that looks wrong and is not.

A short `@notice` on every external function is the one exception to "only what the code cannot
say": it is the ABI reader's only text. It is one sentence.

## What a comment is not for

- **Restating the code.** `/// @notice Get the preset` over `getPreset`. `@param features Array of
  feature IDs` over `bytes32[] memory features`. `// Only callable by owner` over `onlyOwner`.
  `// 1%` next to `= 100` when the line above already says "1% of all yield".
- **Narrating history.** What the code used to do, what a change fixed, what was moved, renamed,
  collapsed or "deliberately kept". The commit log holds that. A comment says how things are.
- **Process and provenance.** Audit finding numbers, ticket ids, dates, who decided. A public
  document may be cited when the reader can open it: an ADR under `docs/decisions/`, a test by
  its function name, a script by its path. A finding number is not a reason. State the reason.
- **Hedging.** "Should", "probably", "roughly", "we believe", "for now", "in theory", "TODO". A
  comment that is not sure is either wrong or a task. Make it true or delete it.
- **Section banners that only name the next block.** A boxed `Custom Errors` above a run of `error`
  declarations tells the reader what the next line already does.

## The smells

A reviewer flags these. Each finding names the smell.

| id | smell | what it looks like | cost |
|---|---|---|---|
| **D** | Drift | A comment names a function, error, test, file or number that does not exist or no longer matches the code beside it. | Wrong. A reader who trusts it is misled. Fix first. |
| **P** | Process or history | Finding numbers, audit paths cited as authority, "was", "now", "no longer", "deliberately kept", what a refactor changed. | Points at private history. |
| **X** | Duplicate explanation | The same reason written at a function and its callers, an error and the function that throws it, an interface and its implementation, a contract header and a storage slot, or two sibling contracts. | Copies drift apart. Only one gets updated. |
| **E** | Essay | A doc comment longer than the simple thing it documents; a multi-paragraph `@notice`; a design rationale on a storage slot that belongs in the header or an ADR. | Real content buried. Readers skim past the important line. |
| **R** | Restates the code | NatSpec that echoes names and types; an inline comment that reads the next line aloud; a banner that names the block under it. | Noise, and a new place for drift. |
| **H** | Hedge | Qualifiers that leave the claim unsure; work deferred in prose. | The reader cannot tell what is true. |

**Where an explanation lives.** Write each reason once, at the narrowest place that enforces it:
the check, the error it throws, or the storage it protects. Everywhere else refers to it by name
(`see _closeRoundIfPriceCollapsed`). The contract header holds the model of the whole contract:
money flow, trust, lifecycle. Functions do not repeat it. An interface says what the call
promises, and the implementation says how it keeps that promise. When two contracts share a
mechanism, one of them explains it and the other names it, and the one it names must exist.

**Length.** `@notice` is one sentence. A `@dev` on a function of a few lines is a line or two. A
paragraph is for an invariant, a trust boundary or an attack surface. When a comment needs more
than a paragraph, the design belongs in the contract header or an ADR, and the comment points
there.

**Cross-references are code.** A name in backticks is a promise that the name exists. Renaming a
function, error, test or file means grepping for it in comments too. A reference to a test pins a
claim. A reference to a test that has been renamed pins nothing and reads as if it did.

## Worked examples

Every "before" below is in `contracts/src` at the time of writing.

### 1. Drift: a cross-reference that resolves to nothing (D)

`src/vaults/uni/UniAlignmentVault.sol`, in `_distributeSharesAndCleanup`:

```solidity
// Carry-forward bookkeeping for the unabsorbed ETH, as in `ZAMMAlignmentVault._addLiquidity`:
// `carriedTotal` is the sum of the per-benefactor carries and `dustTaker` the last benefactor
// eligible for one, so the round-down remainder settles after the loop and `sum(pendingETH)`
// stays exactly equal to `totalPendingETH`.
```

`ZAMMAlignmentVault` has no `_addLiquidity`. The bookkeeping it points at is in
`convertAndAddLiquidity`, so a reader sent to compare the two finds nothing. Name what exists, and
state the invariant without leaning on the other contract:

```solidity
// `carriedTotal` sums the per-benefactor carries and `dustTaker` is the last benefactor eligible
// for one, so the round-down remainder settles after the loop and `sum(pendingETH) ==
// totalPendingETH` (`invariant_pendingSumConsistency`).
```

The same smell in `src/factories/erc404/ERC404BondingOps.sol`: "`ERC404BondingOpsSelectorParity.t.sol`
asserts the two selectors stay equal". The test is `ERC404OpsSelectorParity.t.sol`.

### 2. Restating the code (R)

`src/master/libraries/FeatureUtils.sol`:

```solidity
/**
 * @notice Check if a feature array contains a specific feature
 * @param features Array of feature IDs
 * @param featureId Feature ID to check
 * @return True if feature is present
 */
function hasFeature(bytes32[] memory features, bytes32 featureId) internal pure returns (bool) {
```

All five lines are already in the signature. An internal library function has no ABI reader, so
nothing is lost by cutting it to nothing. If a line is wanted, it is the one thing the signature
does not say:

```solidity
/// @dev Linear scan; feature arrays are a handful of tags.
function hasFeature(bytes32[] memory features, bytes32 featureId) internal pure returns (bool) {
```

### 3. One fact, three places (X, R)

`src/vaults/aave/AlignmentEndowmentVault.sol`. The contract header already says "80 creator / 19
target / 1 protocol ... The bps are constants with no setter", and then:

```solidity
/// @dev Protocol cut: exactly 1% of all yield. No setter.
uint256 internal constant PROTOCOL_BPS = 100; // 1%
/// @dev Target (community) cut: 19%. The creator takes the remainder, 80%. Same weights the LP
///      families split on.
uint256 internal constant TARGET_BPS = 1_900; // 19%
```

The header owns the split. "No setter" is visible from the absence of one. The trailing `// 1%`
repeats the line above it. What a reader of the constants cannot see is that the creator leg has
no constant:

```solidity
uint256 internal constant PROTOCOL_BPS = 100;
/// @dev The creator leg has no constant: it is what the other two legs leave, rounding dust included.
uint256 internal constant TARGET_BPS = 1_900;
```

### 4. An audit pointer standing in for the rule (P)

The trust paragraph of the same contract's header ends:

```solidity
 *      Trust: this vault holds funds. The whole withdraw gate is two live registry reads inside
 *      `execute`: `msg.sender` is a seated ambassador for `targetId`, and `targetId` is still
 *      curated. A benefactor's protection is therefore the quality of the appointment and of the
 *      curation decision, both made before the money is exposed. See
 *      `contracts/audits/2026-09-17-pre-testnet.md` §1.2 (T3) and F5-F7 (§1.4).
```

The first three sentences are the rule, and a good one. The last sends the reader to a dated
report's section and finding numbers, which say nothing the rule does not, and which age with the
report. Audit status lives in `audits/`:

```solidity
 *      Trust: this vault holds funds. The whole withdraw gate is two live registry reads inside
 *      `execute`: `msg.sender` is a seated ambassador for `targetId`, and `targetId` is still
 *      curated. A benefactor's protection is therefore the quality of the appointment and of the
 *      curation decision, both made before the money is exposed.
```

### 5. An essay on a storage slot (E, X)

The same contract, `roundResidue`, carries a 13-line `@notice`: what the residue is, five places
it is not counted, its two exits, and then a two-part argument for why it is not merged with
`accumulatedTargetFees`. The exits are already documented on `flushRoundResidue` and
`releaseCorpusToCommunity`, and the round close is documented on `_closeRoundIfPriceCollapsed`.
What belongs on the slot is what it holds, what it is outside of, and the one reason it is
separate:

```solidity
/// @notice Corpus a round close redeemed out of the Aave position, held as ETH until delivered.
/// @dev Outside `totalPrincipal`, every `principalOf` and `currentPositionValue()`, and not
///      deployable. Kept apart from `accumulatedTargetFees`, though both go to `_targetSink()`,
///      because only corpus is gated on curation (`flushRoundResidue` reverts `TargetDecurated`)
///      and booked in `totalDeployedByTarget`. Merged, a fee flush would move corpus past that
///      gate, unbooked.
uint256 public roundResidue;
```

## Checking a change against this

- Every name in backticks in a comment you touched exists, and means what the comment says.
- Every reason is written once. If you wrote it at a call site, delete it at the callee or the
  other way round.
- Nothing in the comment describes how the code got this way.
- A comment change leaves the build output identical but for metadata.
