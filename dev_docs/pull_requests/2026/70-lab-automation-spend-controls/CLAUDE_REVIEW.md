# Claude Review — PR #70

- **Reviewer:** Claude Opus 5.6
- **PR:** Add the Lab, Automation nodes and per-person spend controls (@mdon)
- **Date:** 2026-12-21
- **Reviewed at:** `9f57d725`; merged at `c27f6cff`, which adds only `main`'s library upgrades (42 commits reviewed, 83 files)
- **Merge commit:** `d5b2b33`

## Notes

- Read in full: the context, budget, guard, reservations, call policy, completion, judging, video,
  Automation nodes, experiments, the V8 migration, the live call and the JavaScript hooks. The
  One-shot and Conversation templates and the `.po` files were skimmed. The generated
  `expected_schema.ex` was left to its own test.
- Nothing was tried in a browser or against a real provider. The microphone fix is checked for
  syntax only.
- "Fixed" below means in the commit that adds this file, on top of the PR.

## Overall assessment

**APPROVE with the fixes below, and two decisions for the maintainer.** Risk: **medium**. The
structure is sound; the defects were concentrated in the new reservation accounting, where the
effect is a cap refusing calls nobody made.

## High

### BUG - HIGH — Reservations leak where a call writes no row — fixed

`Reservations.release_current/0` ran only from `log_usage/1`, but some admitted calls write no row:
a cache hit with `log_cache_hit: false`, an input error of the image and vision verbs, and an input
error of `embed/3`. Each held its expected cost, tokens and one request until its process ended or
15 minutes passed. In a long-lived process (a LiveView, a GenServer serving search) unlogged hits
pile up and the caps and task limits refuse real calls. Reproduced: three unlogged hits held three
requests. All three paths now release; a dry run, which reserves nothing, does not.

## Medium

### BUG - MEDIUM — The reservation ended before its row was written — fixed

`log_usage/1` released first and inserted after. A parallel call checked in between counted
neither, the race the module exists to close. It now releases after the write. With
`request_log_mode: :async` the row is still a few ms behind, as documented.

### BUG - MEDIUM — `unpriced_calls: :refuse` judged the wrong model, and never speech — fixed

`priced/4` looked at the endpoint's own model only, so a call whose `model:` has a price was refused
on an unpriced endpoint. Speech was always let through as "priced by `TtsPricing` on every
provider", but that table has no rate for most providers and returns `nil`, so those calls were
logged free under a setting that promises otherwise. The check now follows `CallCost` (the call's
model, else the endpoint's) and `TtsPricing.priced?/1`.

### BUG - MEDIUM — The last stretch of a live call was free when the page closed — fixed

`Web.LiveTalk` bills every 15 s and at the end, but a closed tab kills the process before the last
row. Closing the tab every 14 s made calls free and invisible to the caps. `Realtime.Talk`, which
monitors the page, now bills the remainder (`on_orphan/2`, `billed/2`). An endpoint change sent
during a call is also ignored: an unknown uuid cleared the endpoint and stopped the billing.

### BUG - MEDIUM — A NUL character lost a paid answer — fixed

PostgreSQL refuses NUL in text and jsonb. `Request` strips it; the experiments did not, so an answer
holding one raised after it was paid for, and one in a message crashed the send. Stripped where the
experiments write.

### BUG - MEDIUM — A second click on Start left the microphone on — fixed

`PhoenixKitAILiveTalk.start()` awaited `getUserMedia` with no guard: a second click during the
permission prompt overwrote `this.stream`, and permission given after leaving the page opened a
stream nothing stopped. One start at a time now, and a late stream is stopped.

### BUG - MEDIUM — Retried answers reported only the last attempt's cost — fixed

With `retry_on:` each attempt is billed, but `"cost"` is the last row's, and Automation booked that
to the run. Such an answer now carries `"attempts_cost"`, which the node uses. When every attempt is
empty the node returns an error with no cost; the journal still has each row.

### IMPROVEMENT - MEDIUM — The admission lock waits by random sleeps — not fixed

`Reservations.lock/2` is `:global.trans/3`, which retries after a growing random sleep instead of
queueing. Measured with 5 ms of work inside: 12 callers took 448 ms (60 ms of work), 40 took 1.2 s.
Calls with no user and no subject share one lock per endpoint, so a busy translation queue pays this
even on a site with no caps, and a slow `:call_policy` is multiplied. A FIFO queue would fix it;
that is a change of design for its own PR.

## Low

- **BUG - MEDIUM, narrow — `judge/4` raised `BadMapError`** when a model outside strict mode answered
  `scores` as a list, after the call was billed. Now `{:invalid_judgement, _}`. Fixed.
- **NITPICK — A per-endpoint cap logged a database failure** for a model asked straight through a
  connection (`endpoint_uuid == ^nil` raises in Ecto) and used up the once-per-outage warning. The
  scope is skipped for such calls. Fixed.
- **NITPICK — A rerun showed its parent run without checking who may see it**, which matters once
  `ai.view_usage` is taken away. Now through `Lab.visible/2`. Fixed.
- **NITPICK — Deleting a run or chat keeps its files** in the "AI Playground" library. Documented in
  `AGENTS.md`, but the page does not say so. Not changed.

## Decisions for the maintainer

1. **Any model through any connection, for every `ai` holder.** The Lab's "Any model, no endpoint"
   needs only the base key, while creating an endpoint needs `ai.manage_endpoints`. It also passes by
   a disabled endpoint, and per-endpoint caps cannot apply. Suggested: require
   `ai.manage_endpoints` for it.
2. **History with `capture_request_content` off** (raised by the PR). The Lab still keeps prompts,
   files and answers, and no retention period covers them. Suggested: keep the feature, but say so on
   the page, and add a retention period for experiments.

## Positive observations

- V8 is additive and guarded, its foreign key to the journal is `SET NULL` with a partial index as
  the retention check requires, and it has a working down.
- `claim_turn/2` is one conditional `UPDATE`, so two sends cannot both start.
- Each model runs in an unlinked task and a run always finishes.
- `Video` limits containers and protocols, so a playlist cannot make ffmpeg fetch anything.
- `CallPolicy` fails closed and its log line carries no message text.

## Verification

| Check | Result |
|---|---|
| Suite | 2,966 tests, 7 doctests, 0 failures (12 partitions, a database each) |
| New tests on the PR's own code | 8 of 9 fail; the ninth guards the dry-run half of the fix |
| compile `--warnings-as-errors`, format, credo `--strict`, docs, dialyzer | clean |

Two existing tests failed once each under parallel load and passed 4 of 4 alone:
`usage_retention_test.exs:656` and `endpoint_form_coverage_test.exs:554`. The PR touches neither.

## Summary

| Area | Verdict |
|---|---|
| Architecture | Good; the lock needs a queue |
| Security and permissions | Good; decision 1 open |
| Spend accounting | Good after the fixes |
| Migration safety | Good |
| Test coverage | Good; it missed calls that write no row |
