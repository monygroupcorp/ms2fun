# Burst 2026-11-17, chain B, step 7: final council and deployment prescription

Written 2026-11-17 04:56Z by the council seat (Fable) on `burst-2026-11-17-arthurt`. Inputs: `6-plan.md` and
`1-survey.md` in full; `5-critique.md` and `4-review.md` where the plan left a doubt. Checked live, read-only:
every existing goal id the plan names is still open and tracked; the ADR branch
`ask-deep-dive-why-site-hammers-public-b47a` is still local at 6af78813 and unpushed; the ADR text names no
tester and no wallet vendor; GitHub is reachable and `gh` is signed in; both lines' `config.yml` default to
`sonnet`, so an Opus seat needs `--model opus` on `seat start`. Nothing was re-measured and no product code
was read. This file repeats no production count.

## Council in five lines

1. The plan is right on shape: one noesis PR from one seat, the goal filed first, the ADR pushed first, the
   CI probe, the canary, the checkout swap and the route-budget suite all cut. Dispatch it.
2. It is wrong on what the budget constrains. Execution seats in this realm have cost $2 to $7 each over the
   last three days, by the recent cost record. The plan's $11 is credible, the burst has about $200, and money is
   not what holds T8 and T9 back — open decisions and dependencies are. T8 and T9 move from "next burst" to the
   morning queue.
3. T1 carries too much for one context. Keep it one PR, but give the seat a refresh checkpoint after the
   code steps and before the ADR and the probe, and have it measure connected before it decides the wallet
   hop's shape.
4. Two completion conditions encode a prediction instead of a test (T1's mainnet rpc-check condition, T4's merge order). Both are reworded
   below.
5. Five seats run tonight, in the order of the dispatch block. Two wait for the morning. Nothing deploys to
   production tonight; three things wait on the owner, each a one-line yes/no with the lean stated.

---

## What is right

- **One PR, one seat on noesis.** `rpc.ts` is touched by the hop guard, the ranker memo and the pool edit.
  Four seats would be four context loads and three rebases of the same file. The critique's count is right.
- **The goal before the seat.** No goal on the board names the RPC limit (survey, (b)). A seat with no goal
  has no branch, no clauses and no close. `rpc-reads-survive-the-creator-path` is the right name: it says
  what the user can do afterwards.
- **Push the ADR first.** 6af78813 sits in one local worktree and nowhere else. Step 1 of T1 costs seconds and
  removes the single point of loss. Merging it as Accepted in the fix PR, with the two wrong paragraphs
  rewritten and 939 → 103 labelled as simulation, is the right register for a public repo.
- **Discovery keeps its full walk.** A `maxWindows` there hides older collections. The review's objection
  stands, and the plan honoured it.
- **The cuts.** A CI job on free providers' Cloudflare moods flakes and ends up `continue-on-error`. A weekly
  canary touches the droplet, which `:149` reserves to the owner. A clean-checkout swap of `/opt/noema` is hard to
  undo on a live box. A route-budget suite has no budgets to set until T1 lands. Each cut cites the right
  reason or the right risk.
- **The model-issue answer as one sentence.** "The edit fix works on the 4090, is not in noema, and cannot
  ship without a licence; #694 fails closed." That is the answer the owner asked for. The licence question
  ("none / requested / granted") is the one thing that moves it.
- **The 09-29 premise card.** R1 measured an unconnected visitor sending reads to the wallet, which is the
  opposite of the premise the earlier decision record rests on. Telling the owner the premise is false, as a read card with
  the lean "bug fix, no amendment", is the honest move and costs nothing.

## What is wrong, and the change

### 1. The budget is not the binding constraint

The plan ranks by value and then draws a money line at T7. The seats table says a full execution seat with
a subagent review here costs $5 to $7, a read seat $1 to $2.50. Tonight's five seats come to about $20
against a ceiling near $200 across both chains. What actually bounds the burst is three things: the owner's
attention (every card is a context switch), production serialisation (one deploy, by the owner, when the owner is
awake) and wall-clock (it is 05:00Z; the stop is 12:00Z).

**Change:** T8 and T9 are the morning queue, not the next burst. T8 waits only on T5 landing, so the same
bot files are not rebased twice. T9 waits on T3 coming back green and on the owner's pod-spend yes. Neither waits
on money.

### 2. T1 is one PR but not one sitting

Seven scope steps, three clauses, three cards, an ADR rewrite and a probe extension. The seat will cross 60%
of context around step 5. Riding compaction through the ADR rewrite is how a paragraph gets rewritten
wrongly.

**Change:** the T1 brief names a checkpoint. After step 5 (hop guard, ranker memo, floors, `retry: false`,
mainnet window, thirdweb out) is committed and the leak test is green, the seat writes a handoff and runs
a context refresh partway through. The fresh session does steps 6 and 7, the subagent review, and the cards. Same
branch, same PR.

### 3. Measure connected before shaping the hop

The tester failed twice while **connected** in Rabby. R1's numbers are disconnected. The plan's hop fix
(guard on a real connection, `methods` include of `eth_call` plus writes) stops the leak for visitors and
still sends every connected `eth_call` through the wallet's provider. If the connected `eth_call` count
alone is enough to trip thirdweb's free tier right before the deploy, the fix lands and the tester fails a
third time.

**Change:** step 2 of T1 opens with one connected measurement on the live Sepolia site, if card (c)'s
profile exists, or against the local dev build with a browser wallet otherwise. The seat records the
`eth_call` count through the wallet across wizard → deploy → collection mount. If it is of the order the
tester's budget cannot carry, the seat does not wait for a decision: it ships the guarded include as planned
**and** files the follow-on goal `connected-reads-leave-the-wallet-node` with the measured number in its
name, so the owner's pick on dropping connected reads has a number to pick on. The deferral in the plan's
"dropped" table stays a deferral, but a measured one.

### 4. T1's mainnet rpc-check condition asserts a provider's behaviour

"`pnpm rpc:check` against mainnet prints a refusal for publicnode and 0xrpc at a 50,000-block window" is a
prediction. If publicnode accepts 50,000 that night, the clause fails for a reason nobody cares about, and
the seat either lies or cannot close.

**Change:** the condition reads: "`pnpm rpc:check` against mainnet prints `ok` for every pool entry at the
branch's mainnet `getLogs` window, and prints each entry's result at a 50,000-block window as measured."
The refusals are expected and go in the ADR as findings, not in the clause as requirements. The same
wording is the clause T2 adds to `mainnet-launch-checks-read-true`.

### 5. T4's merge order gives the owner two deploys

The plan merges #698 (release 5.34.0 with #699's gate) and then changes the gate to read strike-store
readiness. Release-please then opens 5.35.0 for the readiness change. That is two releases and two deploys
for one fix, on a line where only the owner deploys.

**Change:** land the readiness change on `main` first, under the line's merge policy. Release-please
refreshes #698 to carry it. Then merge #698 once. The owner deploys once. The pick card ("keeping H3 listed, or
policing what is listed?") goes out at the seat's start so it has its three days; the merge of `main` does
not wait on it, the deploy does, and the deploy is the owner's anyway.

### 6. T4 should not wait on T3

The dependency is a public GET of the `/v1` catalogue that takes ten seconds. Serialising a $4 seat behind a
$2 seat for that is wasted wall-clock before 12:00Z.

**Change:** T4 does its own before-GET and starts in parallel with T3.

### 7. Two things the plan leaves implicit that a brief must say

- **Disclosure.** `ms2fun` is public and its `config.yml` forbids user names, handles and named assets in
  pushed prose. The tester is a named person. The T1 seat greps its PR body, commit messages and the ADR
  for the tester's name and the words "tester" plus a wallet vendor before pushing. The ADR as it stands is
  clean; the rewrite must stay so. The same rule binds every noema PR (#698's refresh, T5's copy).
- **Nothing deploys tonight.** T1 merges to `main` of a static IPFS site; the production pin is rebuilt by
  the redeploy process, which the 11-14 seat ran with the owner and which stays the owner's call. T4's and T5's merges
  wait on the owner's deploy. The seats say so in their close, and do not read a green merge as a shipped fix.

### 8. Model per seat

Both lines default to Sonnet. Opus goes where a wrong call is expensive to find later: viem transport
semantics and a public ADR (T1), a licence gate on a public catalogue (T4), and in the morning an HMAC
check on Telegram identity (T8) and a cuDNN skew hunt on rented hardware (T9). Sonnet does the reads (T3,
T6) and the copy bundle (T5 with T7): the `/status` branch is one commit to replay, the help text and the
classifier copy are strings with tests, and the goal exits are verbs.

---

## Deployment prescription

### Before any seat starts: file the three new work items

The dispatcher sets these up, in this order, so each seat starts on a work item that already exists. The
condition text below is final.

**`rpc-reads-survive-the-creator-path`** (noesis) — a creator on Sepolia, connected in Rabby, gets from the
wizard through deploy and bonding start without a rate-limit error, and a visitor's tab stops pinging the
pool once its scans finish. Done when:
- a vitest leak test in `app/` (20 requests -> one ranker, bounded block-number pings, no wallet transport
  in the read path while disconnected) prints passed on the branch and fails on `origin/main`; the seat
  names the file when this lands
- `pnpm rpc:check` against mainnet prints `ok` for every pool entry at the branch's mainnet `getLogs`
  window, and prints each entry's result at a 50,000-block window as measured
- a card is decided: the creator rehearsal (wizard -> deploy -> set bonding start), connected in Rabby on
  Sepolia, completes with no wallet-side rate-limit error; the seat attaches the in-page request counter
  from before and after
- the ADR for the collection-page 429s is merged as Accepted with its two wrong paragraphs rewritten and
  939 -> 103 labelled as simulation
- a connected measurement of `eth_call` through the wallet across wizard -> deploy -> collection mount is
  recorded, and if it is of an order the tester's provider budget cannot carry, a follow-on work item
  naming the number is filed

**`main-flow-completes-a-klein-run`** (noema) — one real klein `/make` on the main flow completes in
production after the owner's 11-14 deploy, and the owner has a one-sentence answer on the Qwen thread.
Done when:
- a completed klein run dated after 2026-11-17 exists and the seat quotes its id and status line from the
  log; if the run fails, this is met instead by a filed work item naming the failure
- the owner answers the Qwen licence card (none / requested / granted), or it defaults to the lean after 3
  days, and the answer is recorded
- one public GET of the `/v1` catalogue is recorded saying whether H3 is listed today

**`telegram-bot-says-why-it-is-quiet`** (noema) — in a group, the bot's help and its join message explain
when it answers, and `/help` lists every command. Done when:
- the line's test command prints passed for a `my_chat_member` test: an add event yields exactly one
  message, every other event yields none; red on the base
- `HELP_TEXT` lists `/bind` and `/stop`, and the group rule sentence appears in `/help` and the start
  screen; a test asserts both and is red on the base
- no backfill message is sent to any group the bot is already in; the seat's close says so from the code
  path, not from a promise

Then one condition added to an existing item, which the T1 seat does itself after step 7:
`mainnet-launch-checks-read-true` (noesis) gains the condition that `pnpm rpc:check` against mainnet
prints `ok` for every pool entry at the app's mainnet `getLogs` window.

And one condition each added to two existing noema items, done by the T5 seat:
`training-dies-at-step-zero-on-cudnn` gains the condition that a classifier test asserts a terminal
training failure is reported as terminal, never as try again, red on the base; `droplet-journald-rollout`
gains the condition that a delivered read card holds the diff of the two local deploy scripts against
`origin/main` and the list of untracked files a clean checkout would lose, each marked carry over or drop,
with the owner's answer on which script ran the 11-14 deploy recorded before any swap is proposed.

### Tonight, in launch order

Launch all five within the first half hour; they share no files. Each seat's brief is its goal page plus the
task line below. Opus seats take `--model opus`.

**Seat 1, noesis, `rpc-reads-survive-the-creator-path`, Opus.** Push the ADR branch first. Measure
connected `eth_call` through the wallet (change 3). Guard the hop and give it the `methods` include; memoise
the ranked pool once per chain; floor the four hooks at the creation block, `maxWindows` on the comment feed
only, `retry: false` on the four; per-chain mainnet window ≤ 10,000 reaching both call sites; thirdweb out of
the Sepolia pool; `methods` include for entries that refuse wide `getLogs`. Commit, leak test green,
**refresh** (change 2). Then rewrite the ADR's two paragraphs and mark it Accepted, extend `rpc:check` with
one address-filtered `getLogs` at the app's window, run it against mainnet, add the T2 clause, spawn the
subagent review, merge under the line's policy. File three cards on day one: (a) pick, does this bundle gate
the mainnet launch, lean yes; (b) read, citing the recorded decision behind the 09-29 premise, that premise
is false, lean bug fix with no amendment; (c) use, is there a Rabby Sepolia profile a seat may drive, lean
yes. The connected-rehearsal condition stays open for the tester's rehearsal; the seat closes with it open
and says so. Grep every pushed string
for the tester's name. Expected cost: $7 to $9 across the two sittings and one review.

**Seat 2, noema, `main-flow-completes-a-klein-run`, Sonnet.** File the read card on
`qwen-image-2-1-commercial-license` with R2's sentence as line one and "qwen or weights? licence: none /
requested / granted?" as line two, lean qwen, none. Fire one `klein` run under the agreed path (`:68`,
`:180`) from the admin account, read the log, quote the acta's status line. On failure, file the goal that
names the break. One public GET of `/v1`, recorded. Expected cost: $1.50 to $2.50 plus one run's credits.

**Seat 3, noema, `droplet-journald-rollout`, Sonnet.** No writes on the droplet. Diff the two local scripts in
`/opt/noema` against `origin/main:deploy.sh`. List untracked files a clean checkout would lose. Deliver as a
read card, each line marked carry over or drop, with one question for the owner: which script, from which
directory, ran the 11-14 deploy. Add the lean "the staging bot token is a BotFather step only the owner can take;
yes, please, so a seat can walk the bot on staging". Expected cost: $1 to $1.50.

**Seat 4, noema, `h3-grant-live-means-safeguards-running`, Opus.** Own before-GET of `/v1` (change 6). Make
the catalogue gate read strike-store readiness instead of the presence of a terms record. Unit test: H3 absent
while readiness is false, present when true, red on base. Land on `main` under the merge policy with a
subagent review, let release-please refresh #698, then merge #698 once (change 5). File the pick card at
start: "live catalogue is our duty (11-13): keep H3 listed, or police what is listed?", lean policing. The
deploy is the owner's; the close says the gate is merged and not yet live. Frame it as the grant existing (`:177`)
and the risk being service before the flow-down terms are in force. Expected cost: $4 to $5.

**Seat 5, noema, `telegram-bot-says-why-it-is-quiet` carrying `telegram-status-report-readable` and the
T7 exits, Sonnet.** Rebase the `/status` branch (one commit, 34 behind), re-run its test, merge under policy.
Add the group-rule sentence to `/help` and the start screen; add `/bind` and `/stop` to `HELP_TEXT`; reply to
the `my_chat_member` add event only, never a backfill. Fix the classifier copy for terminal training failures
and add the clause above. Ride the five-line `null` predicate fix to `scripts/report-addressless-intellae.ts`
in the same PR. Then the verbs: exit `wan22-weights-address-a-repo-that-never-had-them` citing #598 and its
own decision, exit `production-legacy-loras-get-download-addresses` citing noema `:179`, exit
`insufficient-funds-retry-storm` citing #614. Run the goals grep as the T7 check. Expected cost: $3 to $4.

Tonight's five seats: about $17 to $22. Well inside the chain's half of the ceiling even if every seat
runs to the top of its range and needs a second review.

### Morning queue, in order

**Seat 6, noema, `telegram-top-up-is-one-tap`, Opus.** Starts after Seat 5's PR merges. Signed Telegram
identity (Login Widget or Mini App `initData`, HMAC-checked with the bot token) binding the Telegram id, no
bearer code in a URL. If a code is used anyway: inline-keyboard URL button only, redeemed on POST, stripped
from the URL. Add the ledger source field. Conditions as the plan wrote them. Needs no separate decision; `:33` already
backs it. About $4 to $5.

**Seat 7, noema, `training-dies-at-step-zero-on-cudnn`, Opus.** Starts after Seat 2's run completes and
the owner has said yes to pod spend for the repro. Rent one trainer pod, bootstrap, `pip freeze`, check the cuDNN
skew, pin the matched wheel, train to step 10. File the never-finalised `done` pod as its own goal. About
$3 to $4 plus one or two pod rentals.

### What waits on the owner, and only the owner

| what | asked by | kind | lean | blocks |
|---|---|---|---|---|
| does the T1 bundle gate the mainnet launch | Seat 1 | pick | yes, this one PR | nothing tonight; the launch date |
| 09-29 premise is false: bug fix, no ADR-0010 amendment | Seat 1 | read | yes | nothing; defaults in 3 days |
| a Rabby Sepolia profile a seat may drive | Seat 1 | use | yes | T1's connected-rehearsal condition only |
| Qwen: which model issue, and licence none / requested / granted | Seat 2 | read | qwen, none | #694 |
| which script ran the 11-14 deploy | Seat 3 | read | answer in one line | any `/opt/noema` swap |
| staging bot token from BotFather | Seat 3 | use | yes | walking the bot on staging |
| H3: keep listed, or police the listing | Seat 4 | pick | policing | the 5.34.0 deploy |
| deploy 5.34.0 and the bot copy to production | Seats 4, 5 | ship | yes | the fixes being live |
| pod spend for the training repro | dispatcher, in the morning | use | yes, after Seat 2 is green | Seat 7 |

Nine asks is a lot for one morning. The three that matter are the mainnet-gate pick, the H3 pick and
the 11-14 deploy answer. The rest default to their leans in three days and should be read in that light.

### Stop conditions

- A seat that reaches 60% context mid-task refreshes; it does not ride compaction. Seat 1 is told where.
- A seat whose subagent review returns `hold` fixes and spawns a fresh review at the new head. It does not
  merge on its own verdict.
- If the weekly meter reads 90% before Seats 6 and 7 start, they wait for the next window. Tonight's five
  are not interrupted mid-PR; an unfinished PR is a branch with commits, which is still the state.
- Nothing on the droplet is written tonight. Nothing is deployed tonight. Nothing is paid for beyond one
  `klein` run under the standing agreement.

```dispatch
seat | line | work items (new ones marked new) | model (opus or sonnet, with the reason) | the tasks it does, in one line | completion conditions for each new item | runs tonight or waits on the owner
1 | noesis | rpc-reads-survive-the-creator-path (new); condition added to mainnet-launch-checks-read-true | opus: viem transport semantics and a public ADR, wrong calls are expensive to find later | push ADR branch; measure connected eth_call via wallet; guard hop with methods include; memoise ranker; creation-block floors, comment-feed maxWindows, retry:false; mainnet window <=10k at both call sites; thirdweb out of Sepolia pool; refresh; rewrite ADR as Accepted; extend rpc:check and run against mainnet; add the matching condition; subagent review; merge; file cards a/b/c | (1) leak test passes on branch, fails on origin/main, file named; (2) rpc:check prints ok for every mainnet entry at the branch window and each entry's result at 50k as measured; (3) card: connected Rabby creator rehearsal completes with no rate-limit error, counters attached; (4) ADR merged Accepted, two paragraphs rewritten, 939->103 labelled simulation; (5) connected eth_call measurement recorded, follow-on item filed if the number is beyond the tester's budget | runs tonight; the connected-rehearsal condition and the launch pick wait on the owner
2 | noema | main-flow-completes-a-klein-run (new); card on qwen-image-2-1-commercial-license | sonnet: a read of production plus one run under a standing agreement, no design | file Qwen read card (lean qwen, none); fire one klein /make from the admin account under :68 and :180; read the log; quote the run's status line or file the failure item; one public GET of /v1 recorded | (1) completed klein run dated after 2026-11-17 with id and status quoted, or a filed item naming the failure; (2) Qwen card answered or defaulted and recorded; (3) /v1 GET recorded saying whether H3 is listed | runs tonight; the Qwen answer waits on the owner (defaults in 3 days)
3 | noema | droplet-journald-rollout (condition added) | sonnet: a read-only diff and a card, no writes | diff the two local /opt/noema scripts against origin/main:deploy.sh; list untracked files a clean checkout would lose; deliver as read card marked carry over / drop; ask which script ran the 11-14 deploy; lean yes on the staging BotFather token | none new; the added condition: read card delivered and the 11-14 answer recorded before any swap is proposed | runs tonight; any swap waits on the owner's answer
4 | noema | h3-grant-live-means-safeguards-running | opus: a licence gate on a public catalogue, merge order on a release PR | own before-GET of /v1; gate reads strike-store readiness; unit test red on base; land on main with subagent review; let release-please refresh #698; merge #698 once; file the H3 pick card (lean policing); close saying merged, not live | none new | runs tonight; the deploy and the H3 pick wait on the owner
5 | noema | telegram-bot-says-why-it-is-quiet (new); telegram-status-report-readable; condition on training-dies-at-step-zero-on-cudnn; closes out wan22-weights-address-a-repo-that-never-had-them, production-legacy-loras-get-download-addresses, insufficient-funds-retry-storm | sonnet: copy with tests, a one-commit rebase, and closing out other items | rebase and merge the /status branch; group rule in /help and start screen; /bind and /stop in HELP_TEXT; reply to my_chat_member add only, no backfill; classifier copy for terminal training failures; null-predicate drive-by in report-addressless-intellae.ts; three items closed out with citations; a tracking-board grep as the check | (1) my_chat_member test: add yields one message, others none, red on base; (2) HELP_TEXT lists /bind and /stop and the group rule appears in /help and start, test red on base; (3) no backfill to existing groups, stated from the code path | runs tonight; the deploy waits on the owner
6 | noema | telegram-top-up-is-one-tap | opus: HMAC verification of Telegram identity, a mistake is a login bypass | signed Telegram identity (Login Widget or Mini App initData, HMAC-checked) binds the Telegram id and lands the user on Funding logged in; no bearer code in a URL; ledger source field | none new (plan's conditions stand: forged initData refused and valid one binds, test passes; card: tester taps Buy credits and lands on Funding logged in) | morning queue; starts after seat 5 merges; needs no separate decision (:33)
7 | noema | training-dies-at-step-zero-on-cudnn | opus: a version-skew hunt on rented hardware, each wrong turn costs a pod | rent one trainer pod, bootstrap, pip freeze, confirm cuDNN skew, pin the matched wheel, train to step 10; file the never-finalised done pod as its own item | none new (plan's condition stands: a training log line showing step 10 on the pinned stack) | waits on the owner: pod-spend yes, and on seat 2 coming back green
```
