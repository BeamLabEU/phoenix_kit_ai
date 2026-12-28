# Release review: 0.34.0 — Mistral review (second)

Reviewed 2026-12-28 by Mistral Vibe, after Claude's review (`CLAUDE_REVIEW.md`
beside this file). Scope: the prepared working tree — everything since
`v0.33.0`, the release prep (version, CHANGELOG, README, AGENTS.md, gettext)
and Claude's fixes. The fixes below are in the release commit, not in commits
of their own. Nothing was published.

The core floor is 3.14.1 as prepared (`mix.exs` already carries
`>= 3.14.1 and < 4.0.0`; the CHANGELOG's "was 3.12.0" matches 0.33.0's own
entry).

## Verified in the code — Claude's fixes hold

- **The chat title** is saved only when typed on this page:
  `maybe_save_title/2` compares against `setup["label"]` *before* the
  `change` handler merges the form into `setup`, and `send` delegates to
  `change`, so a box holding an older title cannot put it back and a typed
  title is not lost to the debounce.
- **`LiveTalk` without its own owner check** is safe: `LabLive` gates with
  `Lab.visible/2` (`may_see?/2` — an Owner and `ai.view_usage` see everyone,
  else one's own) before rendering the child, the child's session is a signed
  `PhoenixKitWeb.CSP.nested_session/1`, and `LiveTalk` has no route of its
  own.
- **`{:heard, ""}` drops only the oldest queued microphone segment** — right
  for xAI's event order: transcription events follow `speech_stopped`, so the
  utterance's segment is already queued, and a `mic_start` still open belongs
  to a later utterance and must not be cleared.
- **The Bedrock Converse retry guard** reads `endpoint.model`, which
  `describe/3` has already rewritten from `model:`; every vision verb funnels
  through `describe/3`, and `OpenAICompatible.vision/3` does not pass
  `:model` on, so the guard and the transport decision always see the same
  model.
- **`one_text/1` builds on `text_of/1`**: maps and lists are still
  JSON-encoded, so an Automation prompt carrying a whole result keeps working.
- **The Usage refresh cap (25 pages)** is deliberate and documented; the page
  counter is reassigned to the capped value, so "Load more" continues
  coherently (lossy past 25 pages, by design).
- **`Reservations.learn/1`** keys on `{row.model, row.request_type}` — the same
  semantics as `read_typical/2`'s journal read — and is called from
  `do_create_request/2`, the insert path the sync writer and `RequestLog`
  share. `request_type` values match `@cached_row_type` on both sides.
- **`Judging.derived_key/2`** behaves as intended (checked against Cyrillic,
  CJK, accented Latin, ß, digits): positional keys exactly where the slug
  would lose letters, and no collision between neighbours.
- **The fallback rules** (`next_model?/2`, `final_error/2`, shared by the
  vision verbs and the Automation chat node): a gate refusal or a spending
  limit is never retried or masked; a fallback's own refusal is passed over
  and, with none left, the first model's error is returned.
- **The JS changes**: `PhoenixKitAILiveTalk.disconnected()` calls a purely
  local `stop()` (no `pushEvent`, safe while the socket is down);
  `PhoenixKitAISpeak` keeps the speaking state outside the DOM, so a patch
  cannot reset it, and a replaced utterance's `onend` says nothing about its
  successor.
- **Gettext**: the five new msgids are translated in all seven non-English
  catalogues, no fuzzy entries; `en` keeps empty `msgstr` by the repo's
  convention (the catalogue test exempts it).

## Fixed in this review

### BUG - MEDIUM

1. **A speech stream that failed with a non-map error still returned the
   clipped recording as a success.** Claude's fix for "a speech stream that
   breaks halfway" checks `is_map(error)` in `Completion.stream_events/3`, so
   a stream event carrying `"error"` as a string (or any non-map JSON value)
   after some PCM pieces still fell through to the success branch — exactly
   the clipped-recording bug the fix meant to close. Now any error event ends
   the stream as an error (`error_code/1`'s catch-all classifies a non-map as
   a 502, with the provider's words behind the content gate as usual). The
   whole-body clause of `stream_audio/3` likewise no longer requires a map,
   so a whole-body string error is classified (`{:api_error, 502}`) instead of
   surfacing as `:invalid_audio_response`.
   Fixed in `lib/phoenix_kit_ai/completion.ex`; tests in
   `test/phoenix_kit_ai/tts_test.exs` ("a stream error that is not a map
   still ends the call, audio before it included", "a whole-body error that
   is not a map is classified, not :invalid_audio_response").

### IMPROVEMENT - LOW

2. **`Reservations.learn/1` scanned the whole estimates table on every
   successful usage row** (`:ets.match_delete` over every model's entry, on
   each paid call). The table is a `:set` keyed by `{model, request_type}`, so
   a lookup and a conditional delete is O(1) with identical semantics.
   Fixed in `lib/phoenix_kit_ai/reservations.ex`; the existing test "a model
   without a priced call is not looked up on every call" covers the path.

### NITPICK

3. `Judging`'s moduledoc said a name "in a script other than Latin" gets a
   positional key; any letter without an ASCII form (ß, ø, …) does too. The
   wording now matches the code comment (`lib/phoenix_kit_ai/judging.ex`).

## Left as they are

- Vision and image rows record the *answered* model in `model` while an
  estimate keys on the asked model, so `learn/1` can clear a different key
  than the cached "no estimate" note; it self-heals within the note's minute
  and matches `read_typical/2`'s own semantics.
- Past 25 loaded pages a Usage refresh truncates the list back to 25 — the
  cap's documented trade-off.
- `Lab.source_select/1`'s "No longer available" option: `source_value/1`
  never emits an `"e:"`-prefixed value (only `"c:"` or a bare uuid), so
  `listed?/1`'s two clauses cover every value the picker can hold.
- Claude's "for the maintainer to decide" items stand: Lab access without
  `ai.manage_endpoints`; the Lab history kept outside the content gate and
  any retention period; the removed optional `jason` declaration (the
  CHANGELOG now documents the built-in `JSON`); finding 9's behaviour change
  (a task with needs cannot pick a speech-only endpoint).

## Gate

- `mix format --check-formatted`: clean.
- `mix compile --force --warnings-as-errors`: clean.
- `mix deps.unlock --check-unused`, `mix hex.audit`,
  `mix docs --warnings-as-errors`: clean.
- `mix credo --strict`: no issues (312 files).
- `mix dialyzer`: passed (8 known skips, `.dialyzer_ignore.exs`).
- `mix test` on the prepared tree, before this review's fixes: 7 doctests,
  3125 tests, 0 failures (5 excluded).
- `mix test` after the fixes: 7 doctests, 3127 tests, 0 failures
  (5 excluded) — the two new TTS tests included.

Not done, as with Claude's review: no browser, no real provider, no real
microphone; the JavaScript changes were read, not run.
