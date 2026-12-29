# Claude Review — PR #73

- **Reviewer:** Claude Opus 5.6
- **PR:** Add Max tokens and Temperature to the AI nodes, retry reasoning-only picture answers, and stop upscaling video frames (@mdon)
- **Date:** 2026-12-29
- **Reviewed at:** `bde5df1` (open when reviewed)

## Notes

- The whole `lib/` diff was read with the code it calls. It was run only as part of PR #74, which
  contains it: full suite 0 failures there.
- Not tried: a real provider, or a real ffmpeg (not installed here; the `:ffmpeg` tests were excluded).

## Overall assessment

**APPROVE.** Risk: **low**. Blank settings send nothing, so a saved workflow makes the same request
with the same cache key. The one change for an existing workflow is the intended one: a video
narrower than the frame width is no longer upscaled.

## Medium

### IMPROVEMENT - MEDIUM — A picture answer cut off while thinking is paid for up to three times — open

`empty_vision_answer?/1` now counts `{:output_truncated, ""}` as empty, so it is asked again
(`retry_on_attempts` defaults to 2). On OpenRouter the retry goes to another host and can help. On a
direct connection no provider is named, so the same request goes to the same host with the same Max
tokens and is likely cut off again, and billed again. The new Max tokens setting makes this easier
to reach. `ask_again?/2` already refuses the equivalent retry for `:unexpected_reasoning`.

Not changed: PR #74's description leaves this rule to the maintainers. Recommendation, the same as
its author's: skip the retry when the answer was cut off and names no provider.

## Low

### NITPICK — Out-of-range node settings are refused, frames and width are not — resolved in #74

Max tokens and Temperature fail the step before a call; Frames and Frame width were still clamped
without a word. PR #74 checks those too.

## Checked and sound

- **Cost of an answer that is set aside.** `set_aside/3` books it and `finish_vision/3` takes it out
  again when it is the one returned, so a step counts each attempt once. A nil cost is ignored on both sides.
- **A usable answer is never lost** to a later empty answer, failure or gate refusal.
- **Cache hits** leave no `@vision_answer_key`, so they are not asked again.
- **The scale filter** quotes the comma in `min(W,iw)`; no shell is involved.

## Verdict

Merge, before #74.
