# Pre-PR review of the local change set (2026-12-24)

Scope: `git diff upstream/main...main`: twelve fixes from an indexing pipeline (run
budget, provider exclusions, retries, video frames kept as files, judge schema bounds,
messages), and the Reviews page's paging and payload summary. Reviewed together with
the Automation module's change set, since AI's nodes run in its engine. Seat: codex
(GPT-6.3-Astra) from a throwaway copy; the re-review of the fixes went to kimi (K3.1
Pro). Every finding checked in the code.

## Accepted and fixed

| Finding | Commit |
|---|---|
| Version skew: this AI with a published Automation (which passes `budget_left` but not `budget`) put no AI ceiling on the run at all. It now takes the remainder as the ceiling for what is spent from that step on. | `7f501ab` |
| Re-review: the `budget_left` fallback counted from now, which `Runs` truncates to the second, so an earlier step's spend stamped in the same second was counted against the remainder again (a $0.60 + $0.40 run refused its last call). It now counts from the next whole second; the test no longer backdates the earlier spend. | `41623c3` |
| The Reviews page rendered each payload's whole JSON (a payload with frames kept as data is megabytes, fifty rows a page). Cut at 20,000 characters. | `17fb8ba` |
| Describe's text said "one AI call per item" though an empty answer is asked of another provider; the "normalises by default" test passed `normalize: true` itself. | `7f501ab` |

## Rejected, with the reason

- *Spend pruned by retention before a paused run resumes; a failed step's spend counted by AI but not by Automation.* Retention is the site's choice; AI's count is the stricter one.
- *`retry_on_attempts: 1.0e20`.* A caller's own option, not input.
- *Image generation ignores endpoint exclusions.* Documented in AGENTS.md.
- *Editing an old node writes the form's defaults (frames as files, normalize on).* The form shows those values when it is saved.
- *`normalized: true` for an all-zero vector; the Reviews test asserting core's load-more wording.* Cosmetic; holds at the pinned core.

## For Max

- **Frames by id read any Storage file.** Describe resolves a uuid in the item to any file (`storage_file/2`, cross-library on purpose so Media files work). A workflow operator, or an item from a trigger, can name another user's private image and get its description. Restrict to the hidden automation library plus files the run's owner may read, or keep as is?

## Tests and gate

`mix test`: 3008 tests; the new tests pass (`automation_fit_test.exs` three runs in a row, and red without `41623c3`); one unrelated test failed once in the full run and passed on rerun. `mix precommit` on the Hex lock: passed.
