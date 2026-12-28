# Claude Review — release 0.35.0

- **Reviewer:** Claude Opus 5.6
- **Date:** 2026-12-28
- **Range:** `v0.34.0` to the commit that adds this file: PR #72, the fixes after it, a lock update
  (`leaf` 0.18.0, `mint` 1.12.2) and the changes below
- **Published:** no. Waiting for a second review.

## Overall assessment

**Ready for the second review.** Risk: **low to medium**. No migration, no new dependency, and new
settings are off by default. The part to look at hardest is the thinking switch for DeepSeek and
Z.ai: it follows their documentation and has not been tried against either API.

The PR's own review is in `dev_docs/pull_requests/2026/72-node-reasoning-off-and-fallbacks/`. This
one took up what it left open.

## Findings, all fixed in this commit

### BUG - MEDIUM — "Reasoning off" did nothing on DeepSeek's own API and Z.ai

The option goes out as OpenRouter's `reasoning: {"enabled": false}`. Neither provider documents that
field; both think by default and document `thinking: {"type": "disabled"}`
(<https://api-docs.deepseek.com/guides/thinking_mode>,
<https://docs.z.ai/guides/capabilities/thinking-mode>). `Completion.provider_rules/2` now sends that.

- Z.ai: only for GLM-4.6, 4.7, 5, 5.1 and 5.2. GLM-5.3 and 5.4 always think and older models do not
  know the field, so those, and any id not listed, are sent nothing.
- Only a call's own `reasoning_enabled: false` counts. The endpoint form stores `false` for a box
  nobody ticked, so using the stored value would have switched thinking off on saved endpoints with
  the upgrade (`stored_thinking_off/1`).
- Turning thinking *on*, and the effort, are sent to these two as before.

### IMPROVEMENT - MEDIUM — Two copies of the fallback loop

`Judging.complete_trying/5` repeated `with_fallback_models/3` and had already drifted: it did not
report the failed models, so a text-only Judge or Classify answered `fallbacks: []`. Both callers now
use the vision verbs' loop through `PhoenixKitAI.complete_trying/3`, which also does the check of the
list that `Judging` repeated.

### NITPICK — A fallback model listed twice was tried, and could be paid for, twice

`Enum.uniq/1` in `with_fallback_models/3`, so on every verb.

### NITPICK — A race in `usage_retention_test.exs`

The test looked for the disabled button in a second render, after the async count could have ended.
It now reads the page the submit returned.

## Open, on purpose

- **OpenAI, Mistral and xAI** take `reasoning_effort: "none"` on some models and refuse it on others
  (xAI documents a 400), by lists that change with each model. The request to them is unchanged, and
  the help text says another provider may ignore or refuse it.
- `:unexpected_reasoning` is not a retry condition on vision calls (from the PR's own list).

## For the second reviewer

- `lib/phoenix_kit_ai/completion.ex`: `thinking_off/2`, `thinking_optional?/2`
- `lib/phoenix_kit_ai.ex`: `complete_trying/3`, `stored_thinking_off/1`, `rotation/4`
- Not tried: a real provider, a browser, and the tests that need `ffmpeg` (not installed here).
