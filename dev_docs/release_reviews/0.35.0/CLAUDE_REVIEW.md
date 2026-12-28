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

## Second review — 2026-12-28 (Mistral Vibe)

Scope: the prepared 0.35.0 as committed (`v0.34.0..b33aedc`) — PR #72, the fixes after it,
the lock update, the version bump — read end to end with the code it calls, alongside the
first review above. The core floor is already 3.14.1 everywhere it is stated (`mix.exs`
`>= 3.14.1 and < 4.0.0`, README, AGENTS.md); nothing to change there.

### The first review's open risk, checked against the primary sources

- **DeepSeek** (<https://api-docs.deepseek.com/guides/thinking_mode>): `thinking: {"type":
  "enabled/disabled"}` is the documented OpenAI-format toggle, thinking on by default —
  `thinking_off/2` matches. The same page says temperature and the penalties are accepted
  but ignored in thinking mode, so stored sampling values cannot turn the translated
  request into a 400.
- **Z.ai** (<https://docs.z.ai/guides/capabilities/thinking-mode>): thinking is on by default
  in GLM-5.4/5.3/5.3-Flash/5.2/5.1/5/4.7 and hybrid in 4.6; only GLM-5.4, GLM-5.3 and
  GLM-5.3-Flash are forced and cannot be disabled. The regex `^glm-(4\.[67]|5|5\.[12])(-|$)`
  matches exactly the ids that can be told (4.6, 4.7, 5, 5.1, 5.2) and excludes 5.3,
  5.3-flash, 5.4 and 4.5 — pinned in `request_rules_test.exs`. (A synthesized search answer
  claimed GLM-5/5.1/5.2 cannot be disabled; the primary source says otherwise — the code is
  right.)

### Verified in the code — no finding

- `stored_thinking_off/1` limits the caller-only treatment to DeepSeek/Z.ai, where a stored
  `false` was inert before; Anthropic keeps translating a stored `false` through the
  catalogue. Legacy `provider` strings (a UUID, `name:connection`) pass
  `Endpoint.base_provider/1` without crashing and simply match nothing.
- The nil-clears-stored mechanism holds: `reasoning(s)` sends `reasoning_effort: nil` /
  `reasoning_max_tokens: nil`; `merge_endpoint_opts/2`'s `Keyword.merge/2` lets the call's
  nil overwrite the stored value and `maybe_add/3` skips nil when the body is built. Pinned
  by the automation test.
- The vision path ignores `:unexpected_reasoning` (`describe_rotating` checks `:empty in
  conditions` only), so `judging_retry/1`'s wider list is harmless on a picture, as its
  comment says.
- Read text's `language:`/`instructions:` shape the prompt and stay in the cache key
  (`cacheable/1` drops neither); Transcribe's chat path takes the reasoning options through
  `@transcription_chat_opts`, and the transcriptions path whitelists its form fields, so
  nothing leaks into a Whisper request.
- `complete_trying/3` is the vision verbs' own loop (`with_fallback_models/3`): entries
  validated, duplicates removed, the option deleted before the call, `:fallbacks` reported.
  No stale callers of the removed private loop; the per-call model reaches `body["model"]`,
  so `thinking_optional?/2` sees a fallback model too.

### Findings

1. **NITPICK — fixed in the commit with this section.** The Transcribe node's "Reasoning
   off" help named only "OpenRouter and DeepSeek" connections. The chat path shares
   `build_chat_body/3`/`provider_rules/2` with every chat call, so Anthropic (catalogue
   translation) and Z.ai (`thinking_off/2`) are translated there too; the text now names all
   four, as the shared setting's help does. (`automation_nodes.ex`)
2. **BUG - MEDIUM (test flake, pre-existing) — fixed in the commit with this section.** The
   full suite failed once (seed 10043): "an empty answer is asked again with its provider
   ignored" asserted `List.last(rows)`. `rows/1` orders by `inserted_at` alone and `Request`
   timestamps are `utc_datetime` (second precision), so rows written within one second tie
   and their order is not guaranteed. Every behavioral assertion in that test passed — the
   call sequence was correct; only the unordered read flipped. The assertion now reads the
   answer's own row by `response["request_uuid"]`, and the same latent pattern in
   "unexpected reasoning is retried only when reasoning was switched off"
   (`[first, second] = rows(ep)`) was fixed the same way. Not introduced by this release —
   the `rotation/4` change is behavior-identical for `:empty` — but it failed the release
   gate. The other files with a bare `order_by: r.inserted_at` were checked: their reads are
   counts and `Enum.any?`/filters, order-independent. (`judging_and_rotation_test.exs`)
3. **Open, low — documented, not fixed.** `rotation/4` retries `:unexpected_reasoning`
   whenever the answer names a provider, but `provider_preferences/2` sends the `provider`
   object only on OpenRouter endpoints. A non-OpenRouter gateway that echoed OpenRouter's
   top-level `"provider"` response field would get the identical request again, paid again.
   No known gateway does this; a fix means plumbing the endpoint into `rotation/4`.
   Trigger: the first such gateway.
4. **Open improvement — pre-existing, out of this release's scope.** On DeepSeek's own API
   the effort still goes in OpenRouter's shape (`reasoning: {"effort": …}`); DeepSeek
   documents effort as top-level `reasoning_effort: low/high/max`. Only "off" is translated
   (the first review's deliberate choice); mapping effort values needs a decision and a
   check against the real API. Related: the endpoint form's "Enable Thinking" checkbox
   carries an Anthropic note but no DeepSeek/Z.ai note, though on those two a stored `false`
   is now deliberately not sent and a stored `true` goes in a shape they do not document. A
   form note means new gettext strings in every shipped language.

### Gate

- `mix test`: 7 doctests, 3141 tests, 0 failures — including a re-run with seed 10043, the
  seed that failed before finding 2 was fixed.
- `mix compile --force --warnings-as-errors`, `mix format --check-formatted`,
  `mix credo --strict`, `mix deps.unlock --check-unused`, `mix docs --warnings-as-errors`:
  all clean. `mix dialyzer`: passed (the 8 known warnings stay skipped through
  `.dialyzer_ignore.exs`). `mix hex.audit`: no retired or advisory packages.
- Not tried: a real provider, a browser, `ffmpeg` (not installed here).

Not published, not tagged — publishing is a separate action, on your word.
