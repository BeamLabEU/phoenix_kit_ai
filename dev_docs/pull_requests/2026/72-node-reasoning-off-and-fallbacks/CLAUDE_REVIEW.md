# Claude Review — PR #72

- **Reviewer:** Claude Opus 5.6
- **PR:** Add Reasoning off and fallback models to the AI automation nodes (@mdon)
- **Date:** 2026-12-28
- **Reviewed at:** `a6cb268` (2 commits; `automation_nodes.ex`, `judging.ex`, `AGENTS.md`, one test file)
- **Merge commit:** `b4687ec` (open when reviewed)

## Notes

- The whole `lib/` diff was read with the code it calls: the option lists on the way to the request,
  `complete/3`'s rotation, the vision verbs' fallback rules and the guard's parameter stripping.
- Not tried: a real provider. What a provider does with a field it does not know is from this
  repo's own notes and general knowledge, not from a call made for this review.
- "Fixed" means in the commit on `main` that adds this file, unless it says otherwise. It touches code the PR does not, and
  the full suite was run on `main` and on `main` with the PR merged in.

## Overall assessment

**APPROVE.** Risk: **low**. The settings are off or empty by default, so a saved workflow sends what
it sent before. The help text was corrected right after the merge.

## Medium

### BUG - MEDIUM — A usable answer paid for three times on a direct connection — fixed

Not introduced by the PR, but the PR brings it to two more nodes. With "Reasoning off", the chat
node, and now a text-only Judge or Classify, call `complete/3` with
`retry_on: [:empty, :unexpected_reasoning]`. The retry helps because the provider that reasoned is
put into `provider.ignore`. A direct connection (DeepSeek's own API, any OpenAI-compatible host)
names no upstream provider, so nothing was excluded: the same request went to the same host up to
two more times, and each answer was billed. A host that ignores the OpenRouter-shaped `reasoning`
field reasons every time, so the setting meant to save money tripled the cost there.

`rotation/4` in `lib/phoenix_kit_ai.ex` now keeps such an answer when it names no provider. An
*empty* answer is still asked again on the same host, where a second try can help. Test:
"unexpected reasoning is not paid for again when no other host can be asked"
(`judging_and_rotation_test.exs`); it fails without the fix.

### IMPROVEMENT - MEDIUM — The help text promises more than the setting does — fixed after the merge

`@reasoning_off`'s help says "A model without reasoning ignores it." The setting goes out as
OpenRouter's `reasoning: {"enabled": false}` object, unchanged on every connection but Anthropic
(translated to `thinking`) and Bedrock Converse (nothing sent). Elsewhere:

- a provider that refuses unknown fields fails the step (Mistral does so on its transcription path,
  as `AGENTS.md` notes; OpenAI's chat API is expected to). A 400 or 422 is not a fallback reason, so
  the fallback models do not help;
- a provider that ignores unknown fields goes on reasoning, and the setting does nothing.

The request itself is older than this PR (the chat node and the endpoint's stored reasoning send the
same object), but six more nodes now offer it. The help now ends "Works on OpenRouter and
Anthropic connections; another provider may ignore it or refuse the request." (Transcribe names
OpenRouter only: Anthropic models are not sent audio). Still open: translating the option per provider (`thinking: disabled`, an effort of none)
belongs in `Completion`, checked against each provider.

## Low

### NITPICK — `fallbacks: []` after a text-only Judge or Classify fell back — open

The author names this in the PR. `Judging`'s moduledoc now says `fallback_models:` "works on both
paths", which a caller reading `fallbacks` would take literally. The usage rows do show every
attempt. One sentence in the moduledoc is enough until someone reads the field.

### NITPICK — A model listed twice in "Fallback models" is tried twice — open

Older than the PR, on both paths. `Enum.uniq/1` in the node's `fallbacks/1` would settle it.

## Checked and correct

- `reasoning_enabled: false` passes every option list on the way: vision, text reading, the chat path
  of transcription, and `complete/3`. Speech-to-text requests are not sent it.
- Clearing the stored effort and budget with `nil` works: the merge lets a call's `nil` win, the body
  leaves it out, and the guard does not count it as a stripped parameter.
- `describe_image/3` passes over `:unexpected_reasoning` in `retry_on`, as the comment says.
- A provider excluded for one model is not carried to the next fallback model.
- What failed attempts cost still reaches the step's cost through the fallback loop.
- `Judging.complete_trying/5` is the chat node's loop moved without a change, and a blank fallback
  model is refused before any call.

## Test note

`usage_retention_test.exs:656` failed once in a run under heavy load and passed in three runs of its
file. It asserts a disabled button before the async count ends, so a fast count wins the race. Not
related to this PR; not changed.
