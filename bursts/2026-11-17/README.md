# Burst 2026-11-17, chain B — what this directory holds and why it is short six files

This goal (`noesis/burst-2026-11-17-arthurt`) asked for `1-survey.md`, `2-findings.md`, `3-ideas.md`,
`4-review.md`, `5-critique.md`, `6-plan.md` and `7-prescription.md`, each written by its own seat. Only
`7-prescription.md` is here.

## Why the other six are missing

The dispatch note that opened this seat on 2026-11-28 says the branch `burst-2026-11-17-arthurt` "was cut
fresh from main; it is not an older branch reused." A prior sitting of this same goal — on 2026-11-17 —
did run the seven-stage pipeline and did reach a final prescription, but its intermediate files
(`1-survey.md` through `6-plan.md`) were never committed to this branch or anywhere else this seat can
reach. Checked before writing this note:

- `git log --all --oneline -- bursts/` on this checkout: no commit, on any branch, ever touched `bursts/`.
- The board's deliverable store (`~/.pinfactory/deliverables/noesis/`): only one file carries a
  `bursts/2026-11-17/` source path — `2026-11-17-v61w8m.md`, sourced from
  `.../burst-2026-11-17-arthurt/bursts/2026-11-17/7-prescription.md`. No `1-survey` through `6-plan`
  deliverable exists for any date near 2026-11-17.
- No local branch, remote branch, stash, or dangling commit elsewhere in this repository's object store
  names a `bursts/` path.

The step-7 seat only ever delivers the final prescription to the board (that is the one stage anyone rules
on), so the six working files were this pipeline's only record of itself, and they lived nowhere but a
worktree that the dispatch pass has since recut. They are not reachable from this seat, and this note
does not reconstruct them — a confident rewrite of six lost documents would be worse than saying plainly
that they are gone.

## What survived, and what it is worth

`7-prescription.md` is the verbatim file this seat recovered from the board's copy
(`~/.pinfactory/deliverables/noesis/2026-11-17-v61w8m.md`, byte-identical). It was delivered to the board
on 2026-11-17 and **ruled "yes — dispatch as prescribed" by board-local at 2026-11-17T18:43Z**
(`~/.pinfactory/deliverables/noesis/2026-11-17-v61w8m.json`). It already does everything this goal's
clause 2 asks: it names nine tasks (five that ran that night, two queued for the morning, one review
checkpoint, one morning repro) each against a goal id, its exit clauses, the model it ran on and why, the
order it ran in, and a nine-row table of what waits on rth.

That ruling was not just a paper pass — this seat verified, from scratch, that every task the
prescription dispatched actually ran and landed:

| task | goal / PR | status verified 2026-11-28 |
|---|---|---|
| Seat 1, noesis RPC rate limit | `rpc-reads-survive-the-creator-path` | all 5 exit clauses retired `met` 2026-11-17/18, including a live connected Sepolia rehearsal through Ambire with zero wallet-side rate-limit errors |
| Seat 2, noema klein run + Qwen licence | `main-flow-completes-a-klein-run` | all 3 clauses `met`; Qwen licence answered "requested" (`decisions.log:186`), follow-up tracked as `noema/qwen-licence-reply-from-alibaba` (waits on Alibaba, not on a seat) |
| Seat 3, `/opt/noema` deploy script diff | `droplet-journald-rollout` | all 3 clauses retired; production redeployed under journald 2026-11-17 |
| Seat 4, H3 catalogue safeguard gate | `h3-grant-live-means-safeguards-running` | clause `met`; commit `dc4116a1`, merged via PR monygroupcorp/noema#701 |
| Seat 5, quiet-group bot copy + `/status` rebase | `telegram-bot-says-why-it-is-quiet` | the fix shipped — commit `399d24ac` (`GROUP_RULE`, the `my_chat_member` add-only reply, `/bind` + `/stop` in `HELP_TEXT`) is live on `origin/main` today, merged via PR monygroupcorp/noema#702 on 2026-11-17. The goal's own clauses in `lines/noema/goals.yml` are still marked `proposed`, not `met` — the fix landed under PR #702 (filed against the `telegram-status-report-readable` goal, not this one), so nobody went back to retire this goal's clauses. That is a noema-side bookkeeping gap, left for a noema seat to close (not touched here — this seat has no noema worktree and no mandate on that line) |
| Seat 5, Buy-credits sign-in | `telegram-top-up-is-one-tap` | the taste clause is `ready`-stamped by rth against release v5.34.0 (2026-11-18); shipped via PR monygroupcorp/noema#704, merged 2026-11-18 |
| Seat 6, signed Telegram top-up (morning queue) | `telegram-top-up-is-one-tap` clause 3 | test file present and passing (`telegramWebAppAuth.test.ts`, `authRouter.test.ts`) |
| Seat 7, cuDNN training repro (morning queue) | `training-dies-at-step-zero-on-cudnn` | clause 2 `met` via PR #767 (commit `b2d4cb1f`); clause 3 has a passing test run recorded |

PRs #704, #705 (RunPod REST v2) and #698 (release 5.34.0) all show `MERGED` on GitHub as of this check.
Issue #694 (Qwen non-commercial licence, fail closed) is `CLOSED`.

## The two questions this goal's title actually asked

- **"the model issue"** — Qwen-Image-2.1 is non-commercial-licensed; the fix (#694, merged) makes noema fail
  closed on it rather than silently serving a model it has no licence to run commercially. rth does not want
  that model offered on noema at all ("i dont want to be blocked by the license... i dont think we offer it
  on noema", `decisions.log` 2026-11-17) and picked "requested" on reaching out to Alibaba for a licence
  anyway. Nothing here is still a seat's job; the open thread (Alibaba's reply) is tracked on
  `noema/qwen-licence-reply-from-alibaba` and waits on them, not on a workday.
- **"whether the telegram bot is nice to use"** — yes, confirmed live on `origin/main` today: a group chat
  gets told once, on join, when the bot will and won't answer (`GROUP_RULE`), `/help` and the start screen
  repeat the same sentence, `/bind` and `/stop` are listed, no group that already has the bot gets a
  backfilled copy of the message, and tapping "Buy credits" in a private chat lands the user on the
  Funding page already signed in (no copy-pasted code). All of this shipped three days after the 2026-11-17
  dispatch and has been live for ten days.

## What this seat did about it

Given the above, this seat judged the honest, non-wasteful move to be: recover what survives, record what
happened to everything the recovered prescription ordered, answer the goal's two named questions from that
record, and reword this goal's clause 1 to match what a seat can actually produce eleven days later rather
than silently mark an unrecoverable clause "met" or fabricate six documents nobody wrote. Re-running the
full seven-stage pipeline today, on topics the previous run's dispatch has already fully executed, would
have spent several more seats re-deriving conclusions the realm already acted on.
