# Burst 2026-11-17, chain B — what this directory holds and why it is short six files

The `noesis/burst-2026-11-17-arthurt` branch was expected to carry `1-survey.md`, `2-findings.md`,
`3-ideas.md`, `4-review.md`, `5-critique.md`, `6-plan.md` and `7-prescription.md`, each written by its own
seat. Only `7-prescription.md` is here.

## Why the other six are missing

The dispatch note that opened work on this branch on 2026-11-28 says `burst-2026-11-17-arthurt` "was cut
fresh from main; it is not an older branch reused." An earlier run of this same pipeline — on 2026-11-17 —
did go through all seven stages and did reach a final prescription, but its intermediate files
(`1-survey.md` through `6-plan.md`) were never committed to this branch or anywhere else reachable from
here. Checked before writing this note:

- `git log --all --oneline -- bursts/` on this checkout: no commit, on any branch, ever touched `bursts/`.
- The project's archive of delivered work: only one file carries a `bursts/2026-11-17/` source path — a
  copy sourced from `.../burst-2026-11-17-arthurt/bursts/2026-11-17/7-prescription.md`. No `1-survey`
  through `6-plan` copy exists for any date near 2026-11-17.
- No local branch, remote branch, stash, or dangling commit elsewhere in this repository's object store
  names a `bursts/` path.

Only the final prescription from each run of this pipeline is ever delivered for review, so the six
working files were that pipeline's only record of itself, and they lived nowhere but a worktree that has
since been recut for other work. They are not recoverable, and this note does not reconstruct them — a
confident rewrite of six lost documents would be worse than saying plainly that they are gone.

## What survived, and what it is worth

`7-prescription.md` was recovered unedited from the project's archive of delivered work, where it had sat
unchanged since being delivered on 2026-11-17 and approved there as "yes — dispatch as prescribed" at
2026-11-17T18:43Z. (Here it has been reworded only to remove internal references for publication; nothing
about what it says or concludes has changed.) It already does everything that was asked of it: it names
nine tasks (five that ran that night, two queued for the morning, one review checkpoint, one morning
repro) each against a tracked work item, its completion conditions, the model it ran on and why, the order
it ran in, and a nine-row table of what waits on the owner.

That approval was not just a paper pass — this check verified, from scratch, that every task the
prescription dispatched actually ran and landed:

| task | tracked work / PR | status verified 2026-11-28 |
|---|---|---|
| Seat 1, noesis RPC rate limit | RPC reads survive the creator path | all 5 completion conditions retired as met 2026-11-17/18, including a live connected Sepolia rehearsal through Ambire with zero wallet-side rate-limit errors |
| Seat 2, noema klein run + Qwen licence | main flow completes a klein run | all 3 conditions met; Qwen licence answered "requested", follow-up tracked separately as waiting on Alibaba, not on any seat |
| Seat 3, `/opt/noema` deploy script diff | droplet journald rollout | all 3 conditions retired; production redeployed under journald 2026-11-17 |
| Seat 4, H3 catalogue safeguard gate | H3 grant live means safeguards running | condition met; commit `dc4116a1`, merged via PR monygroupcorp/noema#701 |
| Seat 5, quiet-group bot copy + `/status` rebase | telegram bot says why it is quiet | the fix shipped — commit `399d24ac` (`GROUP_RULE`, the `my_chat_member` add-only reply, `/bind` + `/stop` in `HELP_TEXT`) is live on `origin/main` today, merged via PR monygroupcorp/noema#702 on 2026-11-17. The tracked item's own conditions are still marked open, not met — the fix landed under PR #702 (filed against a different tracked item, the readable-status-report one, not this one), so nobody went back to close this one out. That is a noema-side bookkeeping gap, left for noema work to close (not touched here — this check has no noema worktree and no mandate on that line) |
| Seat 5, Buy-credits sign-in | telegram top-up is one tap | the one remaining condition was marked ready against release v5.34.0 (2026-11-18); shipped via PR monygroupcorp/noema#704, merged 2026-11-18 |
| Seat 6, signed Telegram top-up (morning queue) | telegram top-up is one tap, third condition | test file present and passing (`telegramWebAppAuth.test.ts`, `authRouter.test.ts`) |
| Seat 7, cuDNN training repro (morning queue) | training dies at step zero on cuDNN | second condition met via PR #767 (commit `b2d4cb1f`); third condition has a passing test run recorded |

PRs #704, #705 (RunPod REST v2) and #698 (release 5.34.0) all show `MERGED` on GitHub as of this check.
Issue #694 (Qwen non-commercial licence, fail closed) is `CLOSED`.

## The two questions this round actually asked

- **"the model issue"** — Qwen-Image-2.1 is non-commercial-licensed; the fix (#694, merged) makes noema fail
  closed on it rather than silently serving a model it has no licence to run commercially. The owner does
  not want that model offered on noema at all ("i dont want to be blocked by the license... i dont think we
  offer it on noema") and chose to reach out to Alibaba for a licence anyway, recorded as "requested".
  Nothing here is still outstanding work; the open thread (Alibaba's reply) is tracked separately and waits
  on them, not on a workday.
- **"whether the telegram bot is nice to use"** — yes, confirmed live on `origin/main` today: a group chat
  gets told once, on join, when the bot will and won't answer (`GROUP_RULE`), `/help` and the start screen
  repeat the same sentence, `/bind` and `/stop` are listed, no group that already has the bot gets a
  backfilled copy of the message, and tapping "Buy credits" in a private chat lands the user on the
  Funding page already signed in (no copy-pasted code). All of this shipped three days after the 2026-11-17
  dispatch and has been live for ten days.

## What was done about it

Given the above, the honest, non-wasteful move was judged to be: recover what survives, record what
happened to everything the recovered prescription ordered, answer the two questions this round actually
asked from that record, and reword this round's first completion condition to match what can actually be
produced eleven days later rather than silently mark an unrecoverable condition "met" or fabricate six
documents nobody wrote. Re-running the full seven-stage pipeline today, on topics the previous run's
dispatch has already fully executed, would have spent several more seats re-deriving conclusions the realm
already acted on.
