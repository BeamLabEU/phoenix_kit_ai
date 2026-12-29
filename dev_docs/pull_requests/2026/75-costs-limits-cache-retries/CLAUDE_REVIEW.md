# Claude Review — PR #75

- **Reviewer:** Claude Opus 5.6
- **PR:** Fix uncounted costs, raced limits, cached bad answers and repeated cut-offs (@mdon)
- **Date:** 2026-12-29
- **Reviewed at:** `3ee7bd9` (open when reviewed), merged with `main` at `5dac368`

## Notes

- The whole `lib/` diff was read with the code around it.
- "Fixed" means in commit `21cb2fc`, on top of the PR's head. It is not part of the PR and has to land
  with or after it.
- The PR as sent, merged with `main`: 3253 tests, 0 failures. With the fixes: 3254 tests and 7
  doctests, 0 failures, and `mix precommit` passes. Seven tests are excluded by tag in both.
- Not tried: a real provider, so the BYOK fields are taken from OpenRouter's documentation as the PR
  quotes it; and the Automation engine's side of `ctx.error_cost` (phoenix_kit_automation#6).

## Overall assessment

**APPROVE with the fix below.** Risk: **medium**: it changes the gate every paid call passes. The
logic holds up; the one real problem is how long a call can wait for its lock.

## Medium

### BUG - MEDIUM — Calls wait seconds for a lock that is already free — fixed

`Reservations.lock/2` used `:global.trans/3`. When the lock is taken, `:global` sleeps a random time
that grows with each try, up to 8 seconds, and is not woken when the lock is let go. That was mild
while a lock was one person's. This PR puts every call of the node under `:all` when a site-wide cap is
set, and every call of a run under the run's lock, so parallel calls now meet there routinely.

Measured with the lock held 10 ms per call (longest wait):

| Callers | Ideal | `:global.trans/3` | Fixed |
|---|---|---|---|
| 10 | 100 ms | 659 ms | 155 ms |
| 30 | 300 ms | 1052 ms | 376 ms |
| 100 | 1000 ms | 4091 ms | 1218 ms |

The lock is now tried every 5 to 20 ms (`:global.set_lock/3` without retries). New test in
`limits_race_test.exs`: a lock let go after 1.5 s is taken by eight waiters within 700 ms; on the old
lock it took 1720 ms.

### IMPROVEMENT - MEDIUM — The host's call policy runs under the site-wide lock — documented, not changed

`spend_rules/4` asks `CallPolicy` inside `lock_all/2`. With a site-wide cap set, a policy that takes
200 ms limits the node to about five admissions a second, for everyone; before, it held up only the
same person. Moving it out of the shared locks means either asking it before the module's own checks or
reserving first, and both change what a policy is promised (its order, and `in_flight_cost` without the
call itself). Left as it is; `CallPolicy`'s documentation now says to keep it quick and why.

## Nitpicks

- **`with_cache/6` left its note behind when a call raised** — fixed. The note sits in the process
  dictionary under a fresh reference, so a long-lived process that rescues would collect them. It is
  now cleared in an `after`.
- **`@doc false` moved off `retry_delay/3`** — fixed. The new timeout helpers were inserted between
  the attribute and its function, which made a test-only function public in the docs.
- **`AGENTS.md` and the spend-caps guide still described the old behaviour** ("No reservation",
  concurrent calls overshoot, the retry rules) — fixed.
- **An answer still cut off after the last retry is not noted as such** — not changed. On OpenRouter,
  when every host tried cuts the answer off, `take_cut_off/0` stays false and the Automation engine may
  run the step again. Another host may still answer, so this can be read as intended.
- **An image request answered in words counts as a success** in the statistics, as an unparsed vision
  answer already does. Consistent, so not changed.

## Checked and found sound

- **Lock order.** Keys are deduplicated and sorted as one set, the person's included, so a person key
  that is an endpoint cannot deadlock with the endpoint's own lock. They are read again under the locks.
- **Read order.** Calls in flight are read before the journal in the caps, the task limits and the run
  ceiling, so a call moving between the two is never missed.
- **Reservations.** `scoped/1` ends only what its own verb left; one handed to the async writer is
  already off the stack.
- **Cache.** `:cache_accept` and `:cache_store_as` are kept out of the key, and a retry stores under
  the first attempt's key only for the same verb, endpoint version and model.
- **Money.** Retried answers are not booked twice between `attempts_cost` and `take_unparsed_cost/0`,
  and BYOK adds the upstream charge only when `is_byok` is true.
- **Lab.** Every write path asks for current rights. A live call always records into an item its own
  caller owns, so rights taken away mid-call leave nothing to stop.

## Verdict

Merge together with `21cb2fc`.
