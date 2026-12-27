# Claude Review — PR #71

- **Reviewer:** Claude Opus 5.6
- **PR:** Fix AI call routing and retries, the automation nodes' budget and media, and admin pages; page the Reviews list (@mdon)
- **Date:** 2026-12-27
- **Reviewed at:** `de4ae4f` (8 commits, 27 files under `lib/`)
- **Merge commit:** `c1c5934`

## Notes

- The whole `lib/` diff was read with its callers, and core's Storage where the PR leans on it.
  The `.po` files were left to the catalogue test.
- Not tried: a browser, a real provider, and ffmpeg (not installed here, so the video tests are
  excluded). The sibling Automation PR was not read.
- "Fixed" means in the commit that adds this file, on top of the merge.

## Overall assessment

**APPROVE with the fixes below.** Risk: **medium**, for the size of the retry change. The budget
ceiling, the provider restrictions, the database-side use count and the reservation hand-over read
correctly and are tested.

## Medium

### BUG - MEDIUM — A usable paid answer was lost to a later retry — fixed

`complete_rotating/7` (`lib/phoenix_kit_ai.ex`) kept only the attempt just before. An answer asked
again for `:unexpected_reasoning` is a good answer, but a following empty answer replaced it, so
the call ended as `{:no_json_in_response, ""}` or, with `require_content: true`, `:empty_response`.
A retry refused by a spending limit dropped it too. The chat node uses exactly these options when
"Reasoning off" is set, so the step failed after paying for a good answer. An answer with something
in it is now kept until a better one comes, with every attempt in `attempts_cost`. A refusal after
an *empty* answer is still returned, as the PR intends.

### BUG - MEDIUM — Frames deleted in Media came back as trashed files — fixed

`AutomationMedia.put_file/6` took the row Storage returns for bytes it already has, also when that
row is in the trash. Deleting frames in Media is the clean-up this PR documents, so the next run
over the same video got uuids of files due to be purged, and a later Describe would fail for good.
It now goes through core's `Storage.revive_duplicate/1`. `Experiments.Files.store_upload/4` had the
same older defect and got the same fix (no test of its own).

### BUG - MEDIUM — An Endpoints page past the end showed "No Endpoints Yet" — fixed

The PR fixed this on the Prompts list only. Deleting the last row of an Endpoints page, or an old
`?page=` link, still gave an empty list or the first-run state. It now shows the last page that has
rows.

## Nitpicks

- **NITPICK — fixed.** The Reviews ceiling notice printed bare integers ("1000 of 1001"); numbers on
  a page go through `PhoenixKitAI.Numbers`.
- **NITPICK — fixed.** "a reservation not handed over still ends with its caller" still failed at
  times (once in the baseline run): the server's `:DOWN` comes from the caller, so no number of
  syncs from the test orders it. The test now waits for the result.
- **NITPICK — not fixed.** Past 500 endpoints, Manual order shows the first 500 and its page buttons
  all lead there. 500 is core's cap on one drag, and an install that large is unlikely.

## Recorded, not changed

- The Reviews page reads up to 1 000 whole payloads on each reload (at most twice a second while
  reviews arrive), then keeps only the summaries. Selecting a cut payload in SQL would fix it; worth
  doing if a queue with inline media gets long.
- "Never route to these providers" sends the text as typed. Whether OpenRouter matches display names
  as well as slugs was not checked; if it does not, a name would exclude nothing, silently.
- The nodes read any Storage file by uuid. Decided and documented by the author
  (`dev_docs/plans/2026-12-24-pr-decisions.md`).

## Checks

- `mix precommit`: passed, on the lock's core 3.14 (the PR was tested on 3.13).
- `mix test`, in four partitions: 3101 tests and 7 doctests, 5 excluded, 1 failure: the old assertion
  of the number format above. Corrected; its file then passed (16 tests).
- The four behaviour tests added here fail with the `lib/` fixes reverted.

## Summary

| Area | Verdict |
|---|---|
| Architecture | Good |
| Security and permissions | Good; the nodes' file access is a stated trust decision |
| Spend accounting | Good after the first fix |
| Migration safety | No migration |
| Test coverage | Good; it missed retries of a usable answer and files in the trash |
