# Comments in `contracts/src`

The model is Solady (`lib/solady/src`) and DN404 (`lib/dn404/src`), which our tokens inherit. Read
`lib/solady/src/auth/Ownable.sol` and the header of `lib/dn404/src/DN404.sol` before writing a
comment here: they are short, and everything below is drawn from them.

A comment is read by an auditor, an integrator and the next person to change the code, each with
the code open. It earns its place by telling them what the code does, in terms they can check, and
what must hold that no single line shows. When it disagrees with the code, it does harm.

`AGENTS.md` carries the short form of these rules.

## The shape

**Contract header.** `@title` when the name needs it, then a one-sentence `@notice`. Under it, a
`@dev Note:` list for what a user of the contract must know: invariants, caveats, trust, and
things that MUST or MUST NOT happen, each a bullet of one to three lines. DN404's header is the
pattern:

```solidity
/// @notice DN404 is a hybrid ERC20 and ERC721 implementation that mints
/// and burns NFTs based on an account's ERC20 token balance.
///
/// @dev Note:
/// - The ERC721 data is stored in this base DN404 contract, however a
///   DN404Mirror contract ***MUST*** be deployed and linked during
///   initialization.
/// ...
/// - Invariant: `mirror.balanceOf(owner) <= base.balanceOf(owner) / _unit()`.
/// - For MEV safety, users should NOT have concurrently open orders for the ERC20 and ERC721.
```

The header holds the model of the whole contract: money flow, who can do what, lifecycle. Members
do not repeat it.

**Every declaration gets one line.** Each error, event, constant, storage variable, modifier and
function carries a `/// @dev` line, even when it looks obvious. The line is a specification: what
it is, or what it returns, in terms of its inputs. It names its arguments in backticks, and it says
when it reverts and what it emits:

```solidity
/// @dev The `newOwner` cannot be the zero address.
error NewOwnerIsZeroAddress();

/// @dev Returns `ceil(x * y / d)`.
/// Reverts if `x * y` overflows, or `d` is zero.
function mulDivUp(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 z) {

/// @dev Sets the caller's skipNFT flag to `skipNFT`. Returns true.
///
/// Emits a {SkipNFTSet} event.
function setSkipNFT(bool skipNFT) public virtual returns (bool) {
```

A line that only repeats the name ("Get the preset") is not a specification. Say what comes back
and when it reverts.

**`@dev`, not `@param` and `@return`.** Arguments are named in the sentence. Solady and DN404 carry
two `@param`/`@return` lines between them. `@notice` appears once, on the contract.

**`Note:` for caveats.** A member that carries a caveat, a requirement on overriders or a
non-obvious consequence gets a blank `///` line and then `/// Note:` with one sentence or a short
list. Keep it apart from the specification line:

```solidity
/// @dev Amount of token balance that is equal to one NFT.
///
/// Note: The return value MUST be kept constant after `_initializeDN404` is called.
function _unit() internal view virtual returns (uint256) {
```

**Every magic number is pinned to its derivation.** A selector, event topic or storage slot written
as a literal carries the expression that produces it, exactly, so a reader can recompute it:

```solidity
/// @dev Equivalent to: `uint72(bytes9(keccak256("_REENTRANCY_GUARD_SLOT")))`.
uint256 private constant _REENTRANCY_GUARD_SLOT = 0x929eee149b4bd21268;

mstore(0x00, 0xab143c06) // `Reentrancy()`.
```

If the literal does not equal the expression, the comment is wrong.

**Cross-references in braces.** Name another member as `{name}` or `{Contract.member}`, and an
event as "Emits a {Transfer} event." A name in a comment is a promise that the name exists.

**Section banners: a plain line, a fixed vocabulary.** In a contract with more than one section,
mark it with a single commented line, the name in Title Case:

```solidity
// ============ Custom Errors ============
```

or, the other plain form already in this codebase, the name left-aligned between dash rules:

```solidity
// ── Custom Errors ──────────────────────────────────────────────────────
```

Pick one of the two per file and keep it for every banner in that file. Use the names Solady uses
where they fit (Custom Errors, Events, Constants, Storage, Constructor, Initializer, Public Update
Functions, Public Read Functions, Internal Functions, Private Helpers, Modifiers), and a plain
domain name otherwise (Harvest, Graduation). A box-drawing banner (`┌─…─┐` / `│ x │` / `└─…─┘`)
is replaced by one of these two; neither takes the other's shape.

**Inside assembly, narrate.** Assembly does not read like Solidity, so a short comment per step is
expected there (`// Clean the upper 96 bits.`, `// Store the new value.`). Outside assembly, an
inline comment that reads the next line aloud is noise.

**Words.** Present tense, short sentences, no hedging. MUST and NOT in capitals when a rule binds
a caller or an overrider. Credit borrowed code with its source and licence, as Solady credits
`fullMulDiv`.

## What a longer comment is for

A comment longer than the specification line is justified by one of these, stated as a fact
about the code as it is:

- **A hidden invariant:** something every path must preserve that no single line shows.
- **A constraint from outside:** EIP-170, a `via_ir` size cliff, an external protocol's rounding,
  a selector another contract calls verbatim.
- **An attack surface and its guard:** who could abuse this path, how, and which check stops them.
- **A trust statement:** who can call this and what gates it, said as a rule.
- **A why no reader would guess:** "intentionally kept the same as OpenZeppelin's Ownable to be
  compatible with indexers" (Solady, on `OwnershipTransferred`).

Even then, a member's comment is one or two short paragraphs. When a design needs more, the rule
belongs in the contract header's `Note:` list and the member names it; the argument for it belongs
in `docs/`, and the contract does not cite it.

## The smells

A review flags these. Each finding names the smell.

| id | smell | what it looks like | cost |
|---|---|---|---|
| **D** | Drift | A comment names a member, error, test, file, selector, slot or number that does not exist or does not match the code beside it. | Wrong. A reader who trusts it is misled. Fix first. |
| **P** | Process or history | Audit finding numbers or reports cited as authority, ADR numbers, ticket ids, dates, "was", "now", "no longer", "deliberately kept", what a refactor changed. | Points at private history. Git holds the past and `audits/` holds audit status. |
| **X** | Duplicate explanation | The same reason at a function and its callers, an error and its thrower, an interface and its implementation, a header and a storage slot, or two sibling contracts. | Copies drift apart. Only one gets updated. |
| **E** | Essay | A member's comment of many paragraphs; a design argument on a storage slot; a multi-paragraph `@notice`. | Buries the line that matters. |
| **R** | Restates the code | A line that only repeats the name; `@param`/`@return` that echo name and type; an inline comment outside assembly that reads the next line aloud. | Noise, and a new place for drift. |
| **S** | Off-pattern shape | `@notice` on members, `@param`/`@return` blocks, a missing `@dev` line on a declaration, banners in any form but the one above. | Not wrong, but unlike the model. Fix when the file is touched. |
| **H** | Hedge | "Should", "probably", "roughly", "for now", TODO, and work deferred in prose. | The reader cannot tell what is true. |

**Where an explanation lives.** Write each reason once, at the narrowest place that enforces it:
the check, the error it throws, or the storage it protects. Everywhere else names it in braces.
An interface says what the call promises, and the implementation says how it keeps that promise.
When two contracts share a mechanism, one explains it and the other names it, and the name it
gives must exist.

**Adapted upstream code.** A file forked from an upstream project (`src/peripherals/zRouter.sol`
from `lib/zRouter`) keeps the upstream's comments on code it has not changed, so that a diff
against upstream stays readable. Lines we change follow this standard, and a comment that is
wrong (D) is fixed wherever it sits.

## Worked examples

Every "before" below is in `contracts/src` at the time of writing.

### 1. A derivation that does not derive the literal (D)

`src/peripherals/AlignmentHookSwapRouter.sol`:

```solidity
///      ... the latch is a second check costing two gas. The slot is
///      `uint256(keccak256("AlignmentHookSwapRouter.swapping")) - 1`, written as a literal ...
uint256 private constant SWAPPING_SLOT = 0x9b3a1f0e2c5d47a8b6e0d31f8c7a25b4e91d6038fa4c72e5d80b1a3c6f9e4d20;
```

That expression is `0x27f8f383…0391505a`, not this literal, and a `TLOAD`/`TSTORE` pair costs 200
gas, not two. Solady pins a slot so that `cast keccak` checks it. Either the literal changes to
match the expression, which is a code change, or the comment states what is true:

```solidity
/// @dev Transient slot of the swap latch. An arbitrary constant, chosen to collide with no
/// slot another contract in the same transaction reserves.
uint256 private constant SWAPPING_SLOT = 0x9b3a1f0e2c5d47a8b6e0d31f8c7a25b4e91d6038fa4c72e5d80b1a3c6f9e4d20;
```

### 2. A cross-reference that resolves to nothing (D)

`src/vaults/uni/UniAlignmentVault.sol`, in `_distributeSharesAndCleanup`:

```solidity
// Carry-forward bookkeeping for the unabsorbed ETH, as in `ZAMMAlignmentVault._addLiquidity`:
// `carriedTotal` is the sum of the per-benefactor carries and `dustTaker` the last benefactor
// eligible for one, so the round-down remainder settles after the loop and `sum(pendingETH)`
// stays exactly equal to `totalPendingETH`.
```

`ZAMMAlignmentVault` has no `_addLiquidity`. State the invariant without leaning on the other
contract, and name the test that pins it:

```solidity
// `carriedTotal` sums the per-benefactor carries and `dustTaker` is the last benefactor eligible
// for one, so the round-down remainder settles after the loop and
// `sum(pendingETH) == totalPendingETH` (`invariant_pendingSumConsistency`).
```

### 3. NatSpec that restates the signature (R, S)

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

Five lines, all in the signature already. In Solady's shape this is one line:

```solidity
/// @dev Returns whether `features` contains `featureId`.
function hasFeature(bytes32[] memory features, bytes32 featureId) internal pure returns (bool) {
```

### 4. One fact in three places, and an audit pointer (X, P)

`src/vaults/aave/AlignmentEndowmentVault.sol`. The header already says "80 creator / 19 target / 1
protocol ... The bps are constants with no setter", and then:

```solidity
/// @dev Protocol cut: exactly 1% of all yield. No setter.
uint256 internal constant PROTOCOL_BPS = 100; // 1%
/// @dev Target (community) cut: 19%. The creator takes the remainder, 80%. Same weights the LP
///      families split on.
uint256 internal constant TARGET_BPS = 1_900; // 19%
```

The header owns the split. Each constant gets its specification line, and the one thing a reader
of the constants cannot see goes in a `Note:`:

```solidity
/// @dev The protocol's share of each harvest, in basis points.
uint256 internal constant PROTOCOL_BPS = 100;

/// @dev The target's share of each harvest, in basis points.
///
/// Note: The creator leg has no constant: it is what the other two legs leave, rounding dust
/// included.
uint256 internal constant TARGET_BPS = 1_900;
```

The same header's trust paragraph ends "See `contracts/audits/2026-09-17-pre-testnet.md` §1.2 (T3)
and F5-F7 (§1.4)." The rule before it stands on its own. The pointer goes.

### 5. An essay on a storage slot (E, X)

The same contract's `roundResidue` carries a 13-line `@notice`: what the residue is, five places
it is not counted, its two exits, and a two-part argument for why it is not merged with
`accumulatedTargetFees`. The exits are documented on `flushRoundResidue` and
`releaseCorpusToCommunity`, and the round close on `_closeRoundIfPriceCollapsed`. The slot keeps
what it holds and the one reason it is separate:

```solidity
/// @dev Corpus a round close redeemed out of the Aave position, held as ETH until
/// {flushRoundResidue} or {releaseCorpusToCommunity} delivers it.
///
/// Note: Outside `totalPrincipal`, every {principalOf} and {currentPositionValue}. Kept apart
/// from `accumulatedTargetFees` because only corpus is gated on curation and booked in
/// {totalDeployedByTarget}; merged, a fee flush would move corpus past that gate, unbooked.
uint256 public roundResidue;
```

## Checking a change against this

- Every declaration you added or touched has its `@dev` line in Solady's shape.
- Every name in a comment you touched exists and means what the comment says, and every pinned
  literal equals its expression.
- Every reason is written once.
- Nothing in the comment describes how the code got this way.
- A comment change leaves the build output identical but for metadata.
