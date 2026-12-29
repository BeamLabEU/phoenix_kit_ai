# Claude Review — PR #74

- **Reviewer:** Claude Opus 5.6
- **PR:** Fix what a whole-module sweep found in the AI module (@mdon)
- **Date:** 2026-12-29
- **Reviewed at:** `ec61403` (open when reviewed; contains PR #73)

## Notes

- The whole `lib/` diff over #73 was read. The catalogues were not read string by string; their
  tests pass.
- "Fixed" means in commit `797dcea`, on top of the PR's head. It was not part of the PR when this was
  written and has to land with or after it. Tests: `sweep_review_fixes_test.exs`; seven of its nine
  fail on `ec61403`, the other two pin behaviour that must stay.
- With that commit: 3221 tests, 0 failures (7 `:ffmpeg` / `:destructive` tests excluded), and every
  step of `mix precommit` passes.
- Not tried: a real provider or a real ffmpeg. That OpenAI and Mistral refuse an unknown `reasoning`
  field is general knowledge, not a call made for this review.

## Overall assessment

**APPROVE with the fixes below.** Risk: **medium**, for its breadth. Most of the sweep holds up; two
of its changes break something that worked.

## High

### BUG - HIGH — A manual price is ignored when Anthropic answers with a dated snapshot — fixed

`CallCost.price("manual", …)` compared the answering model with the price's model exactly.
Anthropic answers an alias (`claude-opus-4-5`) with its snapshot (`claude-opus-4-5-20251101`), so the
built-in table priced the call first and the operator's price never applied. Reproduced: 1M input
tokens at a manual $1.00 were booked at $5.00. Caps and task limits count that figure.

`Request.other_model/2` already says a dated snapshot is the same model; the manual price now uses
it. A different model that answered (a fallback) still goes to the table, as the PR intends.

### BUG - HIGH — A `Decimal` or a date in a prompt arrives in quotes — fixed

`Prompt.variable_text/1` sent every map to JSON, and a struct is a map. `Decimal.new("12.50")` became
`"12.50"` with the quotes, and dates, times and any struct with its own `String.Chars` likewise.
Before the PR they were plain text. Only a value with no text form is JSON now.

## Medium

### BUG - MEDIUM — `translate_query/3` may stop translating on OpenAI, Mistral and xAI — fixed

It now sends `reasoning_enabled: false` everywhere. Those three get the raw `reasoning` object, which
a strict API refuses, and here a refusal is silent: the query comes back untranslated. An endpoint
with no stored reasoning setting sent nothing before. It is sent only to OpenRouter, Anthropic,
DeepSeek and Z.ai now.

### BUG - MEDIUM — One slow frame fails a video with time to spare — fixed

The node's total went from 270 s to 110 s, still cut into equal shares: 32 frames leave 3.2 s each
(7.9 s before), and the first frame to run out ends the step. A seek in a large 4K file can take
that long. The frames now share one deadline; the total is unchanged.

### BUG - MEDIUM — An ffmpeg that cannot start was still reported as something else — fixed

`Video.run/3` returns `:ffmpeg_missing`, but no caller passed it on: the probe said `:not_a_video`,
the frames `{:frame_failed, 0}` and the sound `{:audio_failed, _}`. All three pass it on now.

### BUG - MEDIUM — An adapter that exits while loading still skipped the failure broadcast — fixed

The PR catches throws and exits in `source_fields` and `put_translation`, not in `load_resource/5`. An
exit there on the last attempt was discarded with no terminal event, so the form's language stayed
in flight. Earlier attempts still crash and are retried.

## Low

### NITPICK — The worker's retried statuses drifted from the client's — fixed

`Completion` now retries 520–524; `TranslateWorker.retryable?/1` had 522 and 524 only.

### NITPICK — A cut-off translation was logged as "unclassified" — fixed

`{:output_truncated, _}` is a new, common reason; it has its own tag now.

### NITPICK — `@doc false` landed on a private function in `lab_live.ex` — fixed

`recheck_change/2` was inserted between `phoenix_kit_scope_changed/1` and its comment.

### NITPICK — Saved nodes outside the new ranges now fail — open, intended

Frames above 32, a width above 2048 or a "Drop labels below" of 50 used to be clamped or accepted.
They now fail the step, with a clear message. Worth a line in the changelog.

## Agreed with, left open

The items under the PR's "Not fixed, with reasons" are not repeated here. The one to take first is
the request cache storing a bad first answer under `cache: true` with `retry_on:`, because it replays.

## Checked and sound

- **Lab rights.** Star, rename, delete, model switch and continuing all go through `may_change?/2`,
  in the events and not only in the markup. The live call's panel fails closed on a missing flag.
- **Req's own retries and decoding off.** Every caller of `Providers.HTTP` reads a text body.
- **OpenAI `provider_options`** cannot replace the model, prompt, images or mask.
- **`list_endpoints/0`** ends on an empty page, so a changing table cannot loop it.
- **Errors stored in `oban_jobs`** carry shapes and kinds, not content.

## Verdict

Merge after #73, together with `797dcea`.
