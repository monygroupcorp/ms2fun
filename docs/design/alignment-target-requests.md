# Alignment target requests: propose, review, approve

Any user can propose a new alignment target (a community and its token) and track the proposal's
status; approval stays strictly with the registry owner. The intake is a standalone contract,
`contracts/src/master/AlignmentTargetRequestRegistry.sol`, that sits in front of the existing
registration path and never registers a target itself. The architectural record is
[ADR-0009](../decisions/0009-alignment-target-request-registry.md).

## Motivation

`AlignmentRegistryV1.registerAlignmentTarget(...)` is `onlyOwner` (the Safe, via a 24h Timelock), and
every curation mutator on the registry is owner-only. Without an intake, a creator who wants to align
to a community that is not listed has no way to propose it.

The pipeline the request layer supports:

1. A user submits a request naming the token and the proposed target data.
2. The admin runs the pool scout, `contracts/script/ScanAlignmentPools.s.sol`, on the token.
3. The admin registers the target on `AlignmentRegistryV1` and approves the request.
4. Vaults and pool keys are wired for the target (see [vault-families.md](vault-families.md)).
5. Creators can now align to it.

## Constraints from the existing registry

- `AlignmentRegistryV1` is `SafeOwnableUUPS`. Adding fields or roles to it is a Timelock-delayed UUPS
  upgrade.
- `registerAlignmentTarget(title, description, metadataURI, AlignmentAsset[] assets)` is callable by
  the owner at any time on a live deployment. It requires a non-empty title and at least one asset
  (`NoAssets`).
- `MasterRegistryV1.registerVault` rejects a vault unless its target is active
  (`isAlignmentTargetActive`) and contains the vault's token (`isTokenInTarget`). That check is the
  trust anchor: a target has economic effect only once the owner registers it active with the token.
  The request layer does not bypass it.

## Decisions

- **D1 — Permissionless request, admin-only approval.** Anyone can submit, gated by a deposit; only the
  owner approves and registers. This matches the owner-curated model and keeps the pool scout an
  admin tool.
- **D2 — Requests live on-chain.** Requests are contract state, read through indexed events like the
  rest of the app, rather than an off-chain database.
- **D3 — Approval finalizes through the existing choke point.** A target gains effect only through
  `AlignmentRegistryV1.registerAlignmentTarget`; the request layer never registers anything.
- **D4 — A request carries everything registration needs:** the token address, the proposed title,
  description and metadata URI, and at least one asset. The admin can scan the token and register with
  exactly the proposed data.
- **D5 — A standalone contract, not a core-registry change.** `AlignmentTargetRequestRegistry` is
  `Ownable` and `ReentrancyGuard`, mirroring the `FeaturedQueueManager` pay-to-enter idiom. It only
  reads the registry and holds escrow, so the Safe/Timelock-owned registry needs no upgrade. A request
  may additionally be posted to `GlobalMessageRegistry` for the social feed, but that post is not the
  record.
- **D6 — Refundable ETH deposit.** Submission escrows exactly `requestDeposit`. The deposit is refunded
  on approval, on a good-faith rejection and on expiry, and forfeited to the protocol treasury on a
  spam rejection. Deposit size, the pending cap and the TTL are owner-tunable. The deposit is the spam
  lever; raising it deters more and earns more, so no per-request asset cap is needed.
- **D7 — Two admin transactions, ordered on-chain.** Registration (`registerAlignmentTarget`,
  prefilled from the request in the admin UI) and approval (`approveRequest`) are separate
  transactions, which keeps the core registry untouched. A one-transaction path would need a narrow
  registrar role on `AlignmentRegistryV1`, which is an upgrade of the Safe/Timelock contract and is out
  of scope.
- **D8 — Minimal browse surface.** A public request form, a requester "my requests" view, and the
  pending list in `/admin`. There is no public directory of all targets or requests.

## Contract behaviour

- **`submitRequest`** (payable) validates the data the registry will later require, so an approval
  cannot fail on the proposed data: non-zero token, a title of 1 to 256 bytes, at least one asset, every
  asset token non-zero, and the primary token among the proposed assets (`TokenNotInAssets`), so
  registering the target makes that token active. It also requires `msg.value == requestDeposit`
  (`IncorrectDeposit`) and room in the pending list (`QueueFull`), and rejects a token that already
  belongs to an active target (`TokenAlreadyActive`), so no deposit is taken for an obvious duplicate.
  The duplicate check uses the registry's `hasActiveTarget`, which scans every target the token is
  registered under.
- **`approveRequest(id, targetId)`** (`onlyOwner`) takes the id of the target the registration
  produced. It reverts `TargetNotRegistered` unless that target is active and `TokenNotInTarget` unless
  the request's token is in its asset set, then records the target id on the request and in
  `RequestApproved`. "Register, then approve" is therefore enforced by the contract, not by UI ordering,
  and the approval receipt names the target the request produced. Binding approval to a specific target
  is deliberate: a gate of "the token is in *some* active target" is a property of the token, so once
  one target existed every pending request naming that token would pass.
- **`rejectRequest(id, forfeit)`** (`onlyOwner`) either credits a refund or forfeits the deposit to the
  treasury via `forceSafeTransferETH`. Rejection has no registration requirement.
- **`pruneExpired(id)`** is permissionless once a request is older than `requestTTL`; expiry is not
  spam, so the deposit is refunded.
- **Refunds are pull-payment.** Approval, good-faith rejection and expiry credit
  `refunds[requester]`, claimed with `withdrawRefund()`. A requester that cannot receive ETH can only
  make its own claim revert, never an admin action. Only the forfeit leg pushes, to the trusted
  treasury.
- The pending list is bounded by `maxPending` and delisted with swap-and-pop.

`DeployCore` deploys the registry with the deployer as owner, the treasury as forfeit recipient and
defaults of 0.05 ETH deposit, 50 pending and a 30-day TTL. `deploy.ts` hands ownership to the admin
account through the two-step handover.

## App surfaces

- `/request-target` (`app/src/routes/RequestTargetPage.tsx`): the request form (token, metadata,
  assets, deposit), a "my requests" status view built from indexed `RequestSubmitted` events, and a
  "claim refund" action. It is linked from the launch flow rather than the top navigation.
- `/admin`: `TargetRequestsPanel` inside `AlignmentPanel` lists pending requests and offers, per
  request, a prefilled register-target action, approve, and reject with forfeit.

## Verification

- `contracts/test/master/AlignmentTargetRequestRegistry.t.sol` — submit, approve, reject and forfeit,
  expiry, the duplicate guard, the queue cap, `onlyOwner`, delisting, target-bound approval, and a
  reverting receiver proving an approval cannot be blocked by the requester.
- `app/src/lib/targetRequests.test.ts` — frontend request helpers.
- `app/e2e/target-requests.spec.ts` (`@fork`) — submits through the real form, registers and approves
  as the admin, and asserts the choke point end to end: the target is active, `isTokenInTarget` is
  true, and the refund is claimable.

Locally: `pnpm chain:fork`, then `pnpm chain:deploy`; `forge test`; `pnpm test:e2e`.
