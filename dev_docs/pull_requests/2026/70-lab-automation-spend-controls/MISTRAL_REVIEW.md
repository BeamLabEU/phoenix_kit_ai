# PR #70: Add the Lab, Automation nodes and per-person spend controls — Mistral review

Merge `d5b2b33`. The largest PR; first pass by a read-only subagent over
current main, every candidate verified here. `CLAUDE_REVIEW.md` read first;
the merge-round fixes (`ac8917b`) re-verified present and not re-reported.

## Findings and resolutions

**FIXED — LabLive did not re-check the open conversation when `ai.view_usage`
was lost** (`phoenix_kit_scope_changed/1` only reloaded the history, so
another user's live conversation — words and audio — stayed rendered and
`LiveTalk` kept writing to it). It now mirrors LabChat: re-check
`Lab.may_see?/2`, drop the item and panel, push_patch to the tab.
Testing gap recorded: no automated test — the lab routes use the test scope
hook, and driving core's real refresh path needs a `/core-scope` route for
the lab (the pattern exists in `endpoint_and_usage_rights_test.exs`).

**FIXED — an unparsable `:realtime_price_per_minute` raised inside the 15 s
billing loop of a paid call** (`Decimal.new/1` on `""`/`"0,08"`/`"abc"`, in
the page's process, every stretch; `"NaN"` would additionally parse to a NaN
cost). Now read through `Money.to_decimal/1` (refuses NaN/Infinity), negative
refused, default plus a once-per-node warning. Test: `lab_live_test.exs`
"an unparsable realtime price reads as the default with a warning".

**FIXED — a set-but-unparsable spend cap was silently no cap for `:global`,
`:endpoint` and `:user`** (the warning existed only for `:global_month`).
Same fix as #60's finding; test in `budget_cache_test.exs`.

**FIXED — the admission lock keyed on a `user_uuid:` that names no user while
the cap and the reservation keyed on the `subject_key:`** (two concurrent
calls of one visitor could both pass the subject cap). `lock_key/2` now
derives from `who/1`. Also found in #60 and #68; test in
`budget_cache_test.exs`.

**FIXED — `Video.split/2`'s temp file could delete another call's file.**
The name was a node-local counter in the shared tmp dir: two nodes on one
host (or one node restarted inside the 1 h sweep window) collide, `:exclusive`
fails, and the `after` block removed the *other* owner's live file mid-ffmpeg.
Now a random suffix, and only a file this call created is removed.

**FIXED — `add_reply/3` overwrote `result.cost` with the replies-sum,
erasing live-call billing** (`add_live_cost/2` increments the column by SQL;
the next reply recomputed it from the replies alone). Now the reply's cost
DELTA is added to the existing column, so a late answer for an answered turn
changes nothing and the live spend survives. Test: `experiments_test.exs`
"a reply added after live-call billing keeps the live spend in the cost".

**FIXED — in `request_log_mode: :async` the reservation was released at
enqueue, before the row was written** (the call counted neither in flight nor
in the journal for the whole queue delay, contradicting the comment and
`RequestLog`'s moduledoc). The ref is now taken off the caller's stack and
handed to `RequestLog`, which ends it with the write (success or failure);
the sync path is unchanged. Test: `cache_and_log_test.exs` "the reservation
is ended by the writer, not at enqueue" (writer suspended to make the window
deterministic).

**FIXED — `Judging.response_cost/1` ignored `"attempts_cost"`** (a retried
judgement booked only the last attempt's cost; the Automation node reads
`attempts_cost` correctly). Now mirrors the node. NOT tested end-to-end: no
in-repo caller passes `retry_on:` to Judging today, and the retry path with a
schema needs a tool-call or reasoning-shaped first answer to reach
`bad_answer/3` — recorded as a testing gap, not a known defect.

**FIXED — a label with no confidence passed any `min_confidence`**
(`confidence || 1` in the filter while the sort used `|| 0`). Now `|| 0` in
both. Test: `judging_and_rotation_test.exs` "a label with no confidence does
not pass a min_confidence".

**FIXED — raw exception messages in error tuples.** `automation_nodes.ex`
`storage_file/2` and `experiments/files.ex` `library/0` rescued with
`Exception.message(e)`; both now carry the exception module only (the
module's class-only convention). `read_storage_file`'s
`{:fatal, {:storage, to_string(reason)}}` still stringifies the storage
reason — recorded, not fixed.

**FIXED — the Automation endpoint picker silently truncated at 200**
(`list_endpoints(enabled: true, page_size: 200)` first page only).
`endpoint_options/0` now walks every page.

**FIXED (docs) — AGENTS.md and `realtime/talk.ex`'s moduledoc contradicted
the code on live-call task tagging** ("no task", "task limits do not apply",
"no usage row is written") while the page tags rows `ai.playground` and
`check_spend/2` enforces the task's limits. Both corrected to match the code
(and AGENTS.md's own Feature notes).

**RECORDED, not fixed — `LiveTalk.load_item/2` admits ownerless items that
`Lab.may_see?/2` hides from everyone** (`owner == user or is_nil(owner)`).
Unreachable through the UI today (LabLive gates with `Lab.visible/2` first);
the two visibility rules disagree, and aligning them needs the child's
rights, not just the user uuid — left for the maintainer.

## Checked and clean

V8 migration (guarded DDL, journal FK `ON DELETE SET NULL` + partial index,
working down); `claim_turn/2` single conditional UPDATE; the JS hooks
(listener mount/destroy symmetry, start guard, no inline handlers/scripts,
`textContent`-only DOM); PII-safe logging in experiments (`describe/2` names
exception modules only); NUL stripping (`SafeJSON.safe`, `storable/1`);
reservation key shapes matching all consumers; `complete_rotating`
attempts-cost arithmetic; the merge-round fixes (unlogged-cache-hit release,
input-error releases, release-after-write in sync mode, `priced/4` following
`CallCost` + `TtsPricing`, `Talk.on_orphan/2` remainder billing, the node's
`attempts_cost` consumption, `judge/4` list-scores refusal, the connection-only
`:endpoint` cap skip, rerun parent through `Lab.visible/2`); gettext backend
lines on all five Lab files.
