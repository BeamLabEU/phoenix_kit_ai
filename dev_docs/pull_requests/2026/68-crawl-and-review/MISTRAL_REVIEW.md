# PR #68: subject_key, run ceiling, content hashes, translation pins, pinned Fetch, review envelope (V7) — Mistral review

Merge `081d25e`. Large PR; first pass by a read-only subagent over current
main, every candidate verified here against producing and consuming code.
Prior docs (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `FOLLOW_UP.md`) read first;
the merge-round fixes (`0620cf6`, `3dd4ed7`) re-verified present.

## Findings and resolutions

**FIXED — `ContentHashes.hash/2` raised `FunctionClauseError` on a struct
content.** No clause matched a struct (the map clause guards
`not is_struct`), while the `content()` type's map arm covers one and
`encode_value/2` already encodes structs when nested. Structs now hash by
what they say they are (module, then string form or fields), `bytes/1` is
guarded so `record/4` cannot raise on the `Enum`, and the moduledoc says so.
Test: `content_hashes_test.exs` "a struct is hashed by what it says it is".

**FIXED — `record/4` inserted `opts[:metadata]` uncleaned.** Invalid UTF-8
raised in the JSON encoder (NUL was refused by the database) instead of being
cleaned, while this PR cleaned exactly this input class everywhere else.
Metadata now goes through `Review.json_map/1` — string keys, NUL out,
invalid UTF-8 replaced — as a review's payload does. Test: "metadata is
cleaned as its JSON column stores it".

**FIXED — public `Runs.ceiling/3` misread a bad `since:` as a journal
outage.** A non-`DateTime` hit a `CaseClauseError` that the blanket `rescue`
re-labelled `{:error, :journal_unavailable}` with an ops log line; `costs/2`
silently ignored a bad `since:`/`until:`. Both now refuse with the existing
`{:invalid_run_since, :not_a_datetime}` (the verb path already did).
Test: `run_budget_test.exs` "the public ceiling/3 and costs/2 refuse a
since:/until: that is not a DateTime". Recorded: the refusal reuses the
`run_since:` message wording for `until:` — rewording needs a translation
pass.

**FIXED — the admission lock and the cap disagreed on who a call is**
(`lock_key/2` vs `who/2` on a ghost `user_uuid:` + `subject_key:`; two call
shapes of one visitor took different locks). `lock_key/2` now derives from
`who/1`. Also found independently in the #60 and #70 reviews. Test in
`budget_cache_test.exs`.

**RECORDED, not fixed — `Errors.message/1` has no clauses for the Reviews
vocabulary** (`:not_found`, `:unknown_actor`, `:invalid_decision`,
`{:already_decided, status}`, `{:on_decide_failed, reason}`; `:forbidden`
exists). Host renderers get the catch-all with a raw `inspect`; the admin
page flashes its own texts. Adding the clauses means new msgids hand-
translated in all eight shipped languages — left for the maintainer.

**RECORDED, not fixed** — `read_storage_file`'s
`{:fatal, {:storage, to_string(reason)}}` still stringifies the storage
reason (class-only would match the convention); the flagged raw
`Exception.message` rescues were fixed (see #70's review).

## Checked and clean

Fetch SSRF pinning (every address public, connect to the checked address,
SNI/hostname verification, socket closed on all paths), deadline coverage,
bounded body streaming, robots parse/match, cross-origin header drop before
the destination's robots check, host case-folding, Retry-After hold; Reviews
decide-once conditional update with the handler in-transaction, answer-as-
value, NUL cleaning, string-keyed payload, oldest-first listing, reload
debounce, `FOR KEY SHARE` actor lock, per-event permission re-check and
`phoenix_kit_scope_changed/1`; ContentHashes' own encoding (never
`term_to_binary`), `usec` padding, `languages:` exact keys, `:invalid_lang`;
run-ceiling fail-open with class-only logs, `run_since` validation and
second-truncation, cache-key exclusion; V7 guarded DDL, prompt-FK dedupe,
reviews FK `ON DELETE SET NULL` + partial index; `subject_key` threaded
through every row writer, refusal rows, cache-hit rows, caps, filters and
telemetry; money handling; PubSub `{event, uuid}` shapes; gettext and
tab/route/permission wiring for AI → Reviews.
