## 0.36.0 - 2027-01-02

No migration. Saved Automation workflows send what they sent before.

### Upgrade notes

- **Requires `phoenix_kit >= 3.15.0 and < 4.0.0`** (was `>= 3.14.1`). Update core together with this release (`mix deps.update phoenix_kit`); a host on an older core stays on the previous version.
- **OpenRouter restrictions now cover pictures and speech** (#78). An endpoint with "never route to" providers, zero data retention or no training on the data sent them with chat and embeddings only. If no allowed provider can take a picture or speech call, that call now fails instead of going elsewhere.
- **Spend figures can go up** (#75, #77). Calls that were billed and logged at no cost are now counted, and count toward the caps.
- **A failed Automation step can report its cost.** It needs `phoenix_kit_automation` 0.2.0; an older one gets the plain error, as before.

### Added

- **Ukrainian translation.**
- **Max tokens and Temperature on the Automation nodes** that ask a model, and Audio quality on Video frames (#73). Blank sends nothing.
- **Delete a Lab item with its files, and Clean up** (#76). Files only that item used go to Storage's trash. Clean up deletes your own unstarred runs and chats older than 30, 90 or 365 days; nothing is deleted by itself.
- **Transcript is back in the Lab** (#76): each model writes down every attached audio file.
- **Two data options on an OpenRouter endpoint's form** (#78): zero data retention, and no training on the data. `transcribe/3` takes `provider:`.
- **Prices of Claude Opus 5.6, Sonnet 5.6, Fable 5.2 and Mythos 5.2** (#77). Calls to them were logged without a cost, so no money limit counted them.

### Changed

- **Costs, limits and spend are written the way the page's language writes money** (#81), notifications in the recipient's. A cost too small for its last decimal is no longer shown as zero. This needs `beamlab_countries` 2.2.1 or later, which `mix deps.update phoenix_kit_ai` brings in.
- The Lab's calls are the task named Lab on Tasks and Usage, and its library is named AI Lab; one made as AI Playground is renamed once (#76).
- Video frames no longer enlarges a small video, and its frames share one deadline (#73, #74).
- Lists, pagers, dialogs, numbers and dates use core's components and helpers (#79, #80). The pagers always offer the first and last page.

### Fixed

- **The live call panel in the Lab no longer turns English once it connects** (#81).
- **Parallel calls could pass a cap, a task limit or a run's ceiling together** (#75). Each call now holds every limit it falls under while it is checked, and a run's calls in flight count toward its ceiling.
- **Billed calls counted at no cost** (#75): attempts that timed out, an image request answered in words, a judgement or transcript that could not be read, and the provider's own charge on a bring-your-own-key OpenRouter call.
- **A revoked manager could still change other people's Lab items** from a page left open (#75).
- **An answer `retry_on:` or `require_content:` rejects is no longer cached**, and an empty answer cut off at the output limit is asked again only where another host can take it (#75).
- **The picture calls ask again after an empty answer, or one that reasoned although told not to**, as chat does (#73).
- **Translations count as the asking person's calls**, so their caps and blocks apply; a cut-off answer is refused, and a form takes only the languages it asked for (#74).
- **Provider answers that were misread** (#74): content in parts, reasoning before JSON, an error inside a 200, malformed speech and embedding answers, and an HTML error page sent as JSON. Statuses 520 to 524 and 529 are retried.
- **Automation settings that failed only at run time are checked before any call or download** (#74).
- The endpoint form keeps an empty value empty and an unticked box unticked, and refuses a number with trailing text (#74).
- **`mix phoenix_kit.update` no longer takes an unreadable database for a missing installation.** The migration version is read through core's `ModuleChain`, which raises when it cannot read it. A failed read used to count as "not installed", which could produce a migration whose rollback drops the module's tables. (#80)

## 0.35.0 - 2026-12-28

No migration. Saved Automation workflows send what they sent before: every new setting is off or empty by default.

### Added

- **"Reasoning off" on every Automation node that asks a model**: Describe, Judge, Classify, Tag, Read text and Transcribe, as Ask a model had. A vision call never applies the endpoint's stored reasoning settings, so a reasoning model used to think, and be paid for it, with no way to stop it. It works on OpenRouter, Anthropic, DeepSeek and Z.ai connections, where the model can answer without thinking; another provider may ignore it or refuse the request.
- **Fallback models on Tag, Judge and Classify**, for pictures and for text alone. `judge/4` and `classify/4` take `fallback_models:` for a subject of text too, and list the models that failed in `:fallbacks`.
- Read text takes a language hint and instructions; Transcribe takes instructions.

### Changed

- `reasoning_enabled: false` on a call to DeepSeek's own API or Z.ai is sent as `thinking: {"type": "disabled"}`, the switch they document (Z.ai: GLM-4.6 to 5.2, the models that can be told so). An endpoint whose "Enable Thinking" is not ticked keeps its model's default there, as before.

### Fixed

- "Reasoning off" clears the endpoint's stored effort and thinking budget for the call; the request used to say "off" and "effort: high" together.
- `retry_on: [:unexpected_reasoning]` no longer asks again when the answer names no upstream provider. A direct connection has no other host to go to, so a usable answer was paid for up to three times.
- A model listed twice in `fallback_models:` is tried once.

## 0.34.0 - 2026-12-28

**Migration V8: run `mix phoenix_kit.update` before starting the new code.** It is additive: a `video_input` flag on the capability snapshot and the tables of the new Lab (`phoenix_kit_ai_experiments`, `phoenix_kit_ai_experiment_results`). Until it has run the Lab does not work and the capability snapshot starts empty.

Requires PhoenixKit core 3.14.1 or later (was 3.12.0): update the two together (`mix deps.update phoenix_kit phoenix_kit_ai`).

### Added

- **AI → Lab, in place of the Playground.** The old addresses still open it.
  - *One-shot*: one message with any mix of images, video, audio and documents, sent to up to twelve models at once. Answers as text, JSON, scores by criteria or a format of your own, pictures and speech; attached images can be marked up; any run can be repeated or changed.
  - *Conversation*: a chat with one model, which can be switched on the way. In Auto the model draws a picture when asked for one.
  - *Live*: a voice call with xAI's voice agent, billed by the minute into the journal and held to the spend caps, with both sides' words and audio kept.
  - Everything is kept in a history. **The history is kept whatever `capture_request_content` and the journal's retention say**, until a person deletes it.
- **Nodes for `phoenix_kit_automation`** (`PhoenixKitAI.automation_nodes/0`): Describe, Judge, Classify, Tag, Read text, Ask a model, Embed, Video frames (needs `ffmpeg`) and Transcribe. A step's cost goes back to its run and the run's remaining budget caps the call. The nodes read any Storage file by uuid, so `automation.edit` and `automation.operate` are permissions for trusted staff.
- **`judge/4` and `classify/4`**: scores by named criteria, with the totals computed here, and labels from a fixed list.
- **For a site that sells AI use**: `config :phoenix_kit_ai, call_policy: MyApp.Policy` is asked before every call that spends; `usage_sinks:` hands a module of yours each row with its cost; `unpriced_calls: :refuse` refuses calls nothing can price; `check_spend/2` asks without a call. See "Selling AI use" in the README.
- **Calls in flight count toward the spend caps and task limits** at their expected cost, so calls running at the same time no longer all pass on the same spend (per node).
- **`retry_on: [:empty]`** on `complete/3` and the vision verbs asks again from another provider when an answer comes back empty; `require_content: true` turns an empty answer into `{:error, :empty_response}`.
- **`speak/3` on OpenRouter**, through its speaking chat models (`openai/gpt-audio`, `gpt-audio-mini`). `answer: true` lets the model answer in its own voice. Every result carries `:cost`; these also carry `:transcript`.
- **ElevenLabs in `speak/3`**: audio, format and, with `with_timestamps: true`, the time of every character. New options `:voice_settings` and `:seed`; `:language` and `:speed` work here too. The endpoint form lists the models that speak and the account's voices, by language, with accent, gender and a sample; a key that may not read them leaves text fields. Cost is estimated per model, and the credits charged are kept in the request row. See "ElevenLabs speech" in the README.
- `credits/1`: what an OpenRouter key may still spend and the account's balance.
- The endpoint form edits OpenRouter's routing: providers never to use, and "require every parameter".
- `get_usage_stats/1` filters by `task:` and counts the calls nothing priced (`uncounted_count`).
- A `video_input` capability; a `video_url` part needs it.
- AI → Reviews is paged, and shows large payloads as a summary.
- `Endpoint.speech_only?/1` and `Endpoint.chat_providers/0`.
- New errors: `:voice_required`, `:voice_not_found`, `:speech_only_provider` (any verb but `speak/3` on such an endpoint) and `{:missing_permission, name}`.
- `TtsPricing.cost/4` and `priced?/2` take the model.

### Changed

- **`Endpoint.valid_providers/0` and `provider_options/0` include providers that only speak.** A host that lists chat providers from them should call `chat_providers/0`.
- **JSON is written by Elixir's built-in `JSON`, not Jason.** A struct of yours in a review's `payload` / `metadata`, a content hash's metadata or a `schema:` needs a `JSON.Encoder`; one with only a `Jason.Encoder` now raises.
- **A call can no longer lift its endpoint's provider restrictions.** Ignored providers are joined, and the endpoint's `data_collection: "deny"`, `allow_fallbacks: false`, `require_parameters: true` and lower prices hold.
- A task with requirements no longer offers or accepts an endpoint of a provider that only speaks (`Tasks.fitness/2`, `check_selection/2`): it is `:unfit`, not "unknown".
- An endpoint's embedding `input_type` override counts for the role it names, and no longer replaces the other role's convention.
- `Runs.ceiling/3` and `costs/2` refuse a `since:` / `until:` that is not a `DateTime`.
- `record_prompt_usage/1` answers `{:error, {:prompt_error, :not_found}}` for a prompt that is gone.
- Renaming a prompt keeps its slug, and the form warns about placeholders that are not variable names.
- Dates and times on the AI pages follow the site's settings.

### Fixed

- A speech endpoint whose cost is known is no longer marked "Cost not counted".
- A model with no priced call no longer has 30 days of the journal read on every call.
- A speech stream that breaks halfway is an error, not a clipped recording.
- A fallback model that is retired or unfit is passed over for the next, and the first model's error is the one returned.
- A retry that fails at the provider hands back the answer before it.
- Vision calls on Bedrock's Converse API no longer send the same refused request twice.
- The endpoints list in Manual order shows every endpoint on one page, so a drag no longer ties positions between pages.
- The Usage tab's live refresh keeps the rows brought in by "Load more", up to 25 pages.
- A prompt's use count no longer loses parallel calls.
- An unreadable spend cap is logged in every scope, not only the monthly one.

## 0.33.0 - 2026-12-12

Requires PhoenixKit core 3.12.0 or later: update the two together (`mix deps.update phoenix_kit phoenix_kit_ai`, then `mix phoenix_kit.update` for core's own migration). No migration in this module.

### Changed

- **The `phoenix_kit` requirement is `>= 3.12.0 and < 4.0.0`** (was `>= 3.5.0`).
- **The edit pages are named by their record.** Editing an endpoint or a prompt shows its name in the admin header (the trail stops at the list: "AI / Endpoints", then the name) and "Edit <name>" in the browser tab; a record without a name reads "Untitled". The titles come from core's `PhoenixKitWeb.PageHeading`, so they are translated in every language core ships, Polish and Ukrainian included.
- The Playground and the `Dictate` component always render core's audio recorder. The note "Recording here needs PhoenixKit 3.4 or later" and the fallback behind it are gone with the cores that needed them.

### Removed

- `PhoenixKitAI.Web.Components.Dictate.recorder_available?/0` (undocumented; every supported core has the recorder).

### Fixed

- The new endpoint and prompt forms ignore an `id` query parameter that could make a save update an existing record.
- Switching endpoints clears the previous model picker and ignores late catalogue results from the previous endpoint, even when both share a connection.
- The prompt variable preview includes the system prompt and stays in sync after validation, failed saves and navigation.
- Prompt save exceptions log the exception type and location without exposing submitted text.
- Realtime voice sessions omit message contents and provider error details from logs when a send fails or an unexpected message arrives.
- Prompt rendering and default lookup no longer create atoms from placeholder names. A `false` default keeps its value.

## 0.32.0 - 2026-11-29

**Migration V7 required — run it before starting the new code.** `PhoenixKitAI.Request` has a new `subject_key` column: on a V6 database every usage-row insert and every journal read fails. V7 builds a partial index on `phoenix_kit_ai_requests` with a plain `CREATE INDEX` (a SHARE lock while the table is scanned; usage rows wait) and drops or renames a duplicate prompt foreign key (a brief `ACCESS EXCLUSIVE` lock): on a large journal, run `mix phoenix_kit.update` in a quiet window.

### Added

- **`subject_key:` on every verb** — who asks when it is not a PhoenixKit user (a visitor, a tenant). Stored on the usage row (V7) and, with no user, it selects the per-user spend caps, so visitors are capped one by one. `config :phoenix_kit_ai, unknown_user_as_subject: true` makes a `user_uuid:` that names no user count as its own subject. Pass an opaque or hashed id, never an e-mail.
- **A per-run ceiling: `run_budget:`** (dollars) with `run:` and `run_since:`. Once the run's successful rows cost that much, calls are refused with `{:error, {:run_budget_reached, run}}` (a refusal row); `Runs.ceiling_reached?/1` tells a job it is done, `Runs.ceiling/3` asks without a call, and `vision_batch/3` stops with `stopped: :run_budget`.
- **`PhoenixKitAI.ContentHashes`** — "has this page changed since the last crawl": a stored hash per `(namespace, source_key)` (V7 table), `check/3` (reads only), `record/4`, `unchecked_since/3`.
- **Translation pins:** each persisted translation remembers the source it was made from; `Translations.stale?/5`, `stale_languages/4` (`languages:` reads by exact keys) and `translation_pins/3` find translations a re-crawl made stale.
- **`PhoenixKitAI.Fetch`** — one page for crawl-style input: robots.txt (RFC 9309), per-host pace, retries, a deadline, a size bound, and main-content extraction to clean text. Every connection (each redirect hop and robots.txt included) is pinned to an address checked as public (Mint, no pool). The host owns the crawl.
- **The review envelope: `PhoenixKitAI.Reviews` and AI → Reviews.** An app puts an AI result up for a person's word; it is confirmed or rejected once, with the app's `on_decide` handler (`config :phoenix_kit_ai, review_handlers:`) in the decision's transaction. New sub-permission **`ai.review`** decides without the rest of `ai.manage`. V7 table `phoenix_kit_ai_reviews`.
- **A Content-Security-Policy lint** (`test/csp_inline_tags_test.exs`) and AGENTS.md notes for running the module under a nonce-only host policy.

### Changed

- The "unsafe URL" error now reads "That URL cannot be fetched from here" (it is shared by the image verbs and Fetch). Fetch errors have page-neutral messages that never show the URL.
- AI → Reviews lists pending reviews oldest first.
- The Endpoints and Prompts pages' `:page` assign has a module-specific name.

### Fixed

- `up(version: n)` with `n < 5` on a database without core's AI tables (a fresh database under core 3.x) adopts them first instead of failing.
- The duplicate foreign key on `phoenix_kit_ai_requests.prompt_uuid` is consolidated to one name (V7).

## 0.31.0 - 2026-11-23

No migration.

### Added

- **The provider's request id on a failed call's row.** `metadata.provider_error.request_id` holds the id the provider's error response carried — `request-id` (Anthropic), `x-request-id` (OpenAI and its shape), `x-amzn-requestid` (Amazon Bedrock) — next to the `status`, `code` and `retry_after_s` already kept there, to look the call up on the provider's side. It is not content, so it stays on the row with request content capture off.

### Changed

- **Failure log lines name the call.** `AI completion (anthropic) failed: 400 (invalid_request_error), read as insufficient_credits` — the kind of call and the endpoint's base provider (`Completion.call_label/2`), plus the provider's code; a refusal read as one of the module's classes now logs one line of its own. Never the provider's words.

### Fixed

- **Anthropic's credit-balance 400 is money.** A 400 `invalid_request_error` whose message starts "Your credit balance is too low" (the prepaid-balance body, on neither of Anthropic's error pages) is `{:error, :insufficient_credits}`, so it is never retried. It is matched only on a 400 and only at the start of the message, so a rate limit quoting the same words stays `:rate_limited`.
- **An integer `error.code` in a 200 counts as the HTTP status only in 100–599**, on chat and on the image adapters' chat path; any other number (Z.ai's 1113, an overlong one) reads as a 502 and stays the row's `provider_error.code` instead of being dropped as a status-echo. A 200 error with a string or no code on the image chat path is a 502 too, not `:invalid_response_format`.

## 0.30.0 - 2026-11-15

Requires PhoenixKit core 3.5.0 or later. No migration.

### Added

- **Claude and the other Amazon Bedrock models through the Converse API.** A chat call on an `amazon_bedrock` endpoint whose model is not `openai.*` (an `eu.anthropic.*` / `global.anthropic.*` inference profile, a model or profile ARN) goes to `POST <base URL host>/model/<model id>/converse` with the integration's Bedrock API key, through the same limiter, retries and error vocabulary as other chat calls (`PhoenixKitAI.Providers.BedrockConverse`). The request and answer are translated from and into the chat-completions shape: system blocks, merged turns, tool calls and results, `data:` URL images, tools and `tool_choice`, sampling by the Anthropic rules for a Claude model, stop reasons, usage. The `openai.gpt-oss-*` models stay on the OpenAI-compatible URL. Converse reports no cost: set a manual price on a Bedrock endpoint before relying on a spend cap.
- **The endpoint form's manual model-ID entry also sits under a fetched model list,** for an id the list does not show.
- **Embedding roles:** `embed/3` takes `role: :query | :document` and applies the model family's convention (`input_type`, a prefix or a query instruction) from `PhoenixKitAI.EmbeddingConventions`, overridable per endpoint in `provider_settings["embedding"]`.
- **`embed_many/3`** splits a long list by the model's batch limits, embeds the parts (optionally in parallel) and merges the vectors in order with summed usage and cost.
- **`translate_query/3`:** one cached chat call that translates a search query into the index's language, returning the query unchanged on any failure.
- **OpenRouter provider preferences** for chat and embeddings (`provider_settings["provider_preferences"]`, a call's `provider:`), and `encoding_format`, `input_type` and `user` passed through on embeddings.
- OpenRouter's live embedding model list (`GET /embeddings/models`, kept for an hour; `embedding_models_live:` / `embedding_models_ttl:`).

### Changed

- **The `phoenix_kit` requirement is `>= 3.5.0 and < 4.0.0`.** The fallbacks for older cores are gone (`Web.Access` always checks the session through core's `SessionRef`).
- The AI translate button sits at the end of the language tab row instead of taking a row of its own under the tabs; the progress bar shows under the tabs only while a translation runs.
- Gemini embedding batches are capped at 100 inputs, as measured through OpenRouter.

### Fixed

- **A non-ASCII project title or site URL** (Cyrillic, accents) in `X-Title` / `HTTP-Referer` made every completion fail with `invalid_header_value`; it is percent-encoded now. Anthropic's model list asks for one `lifecycle[]` per stage, so retired models are listed again.
- `embed_many/3` with a caller cache key answered every part with the first part's vectors; and one `cache: [key: …]` reused with two `dimensions:` returned the first size's vector for both.
- An embedding row records the dimensions actually sent, not the endpoint's; a base64 vector holding NaN or infinity is `:invalid_response_format` instead of a shorter vector, and `normalize: true` no longer raises after the paid call.
- On Bedrock, `tool_choice: "none"` leaves the tools out instead of offering them.
- The endpoint form's "Or enter a model ID the list does not show" is translated in every shipped language.

## 0.29.1 - 2026-11-08

### Added

- **German, Spanish, French, Italian and Chinese.** The module translated only into Estonian and Russian, so its pages, Dictate and its error messages showed English to a host in any other of core's languages; Dictate's "Writing down what you said…" was the first a consuming app noticed. Every entry is now translated into `de`, `es`, `fr`, `it` and `zh`, in the register core's own catalogue uses for each language. A test keeps every shipped language complete.

## 0.29.0 - 2026-11-08

No migration. See "Changed" for error returns that are new for existing callers.

### Added

- **Speech to text in the Playground.** A "Speech to text" card records a clip with core's audio recorder (PhoenixKit 3.4 and later) or takes a picked file, plays it back, and writes it down with `transcribe/3`. The clip stays, so it can be run again with another model (suggested from the models known to take audio), language hint, path (automatic, chat or `/audio/transcriptions`) or instructions. The last five answers are listed with endpoint, model, path, language, length, time and cost, and each can be copied or used as the chat message. Before any call a hint says which path the settings take and whether the model is known to hear. The chat message has a `Dictate` button with the same settings, so the component a host embeds can be tried as it is.
- **`PhoenixKitAI.Numbers`:** integers and decimals as the page's language writes them. The admin pages use it: `128,000` and `2.5` in English, `128 000` and `2,5` in Estonian and Russian, where `128,000` read as 128.
- `Budget.check/3` takes the moment the windows are taken at; `PhoenixKitAI.Web.MessageShape.describe_exit/1` describes a task's exit without its payload.
- Core 3.4.0 ships the audio recorder, so `Dictate` records on a host that has updated core; before, it showed nothing to record with.

### Changed

- **An HTTP client error that is not a transport error** (an invalid header value, a body that does not decode) is `{:error, {:connection_error, {:http_error, module, tag}}}` (`{:error, :invalid_json_response}` for an image adapter's undecodable body) instead of carrying the exception, and is not retried. Its text in a flash or a usage row names only its kind.
- **A 200 whose JSON is not an object** (`[]`, `42`) is `{:error, :invalid_response_format}`, and a 200 with an `error` and no answer is an error whatever its shape, classified by its code (a 502 when it has none). Before, the first raised and the second was a success the request cache kept. Text to speech no longer returns such a body as audio.
- **A failure row's `metadata.error_reason`** with content capture off is the whole reason when it holds no text (`{:api_error, 500}`), else its tag, for every verb.
- **Retry and limiter options are checked:** a `retry:` setting that is not a positive integer is its default (with a warning), and `concurrency: [wait: :infinity]` waits for a slot.
- **A `user_uuid:` that is not a uuid has no per-user spend cap,** as it already had no per-user task limit. The endpoint and site caps apply.
- Translations: 191 Estonian and Russian corrections against one glossary (`dev_docs/guides/translation-glossary.md`). The endpoint form's parameter labels, placeholders and badges, the voice languages and the permission description are now translated, counts take their plural forms, and a few English texts are clearer ("The check found changes", "Who is notified").

### Fixed

- **A stored API key with a stray character no longer reaches the log, a flash or a usage row.** The client's error held the whole `Authorization` header and was logged and stored as it was; a key pasted with a trailing newline or space is also trimmed now. Likewise a truncated answer no longer reaches the log or the row with content capture off, and is not retried and paid again.
- **A usage row is written whatever the call carried.** A NUL character in a message or an answer, or a `model:` longer than the column, made PostgreSQL refuse the row: the caller got a raise after the provider was paid (or, with `request_log_mode: :async`, the row was lost and the caps never counted the call). Labels are cut to fit, NUL characters dropped, and a database error while writing a row is logged instead of raised.
- **Spend caps:** a refusal just before midnight no longer takes the next month's (or day's) one notice; a visitor id no longer reads as a database outage after every call; a failed read no longer makes a warning fire again for a crossing already warned about; a node warns for each month's crossing; of the callers finding the month's sum expired only one scans, and a slow scan no longer replaces a newer sum; a cap not migrated yet stops a vision batch whose items carry their own options.
- `retry: [max_attempts: nil]` no longer retries for ever, `concurrency: [wait: :infinity]` no longer leaves a slot taken, and `model: ""` is no model on the vision and image verbs, as on chat. The endpoint cache no longer raises when it restarts during a lookup.
- The Playground's chat no longer holds the page while the model answers, and its log lines no longer carry what was typed (a realtime event) or a task's arguments (an exit). Dictate's and the endpoint form's exit lines now say which exception it was.

## 0.28.0 - 2026-11-05

Run `mix phoenix_kit.update` after upgrading: migration V6 adds the `audio_input`
capability flag. See "Changed" for error returns that are new for existing callers.

### Added

- **`PhoenixKitAI.Web.Components.Dictate`: speech into a page.** A live component that takes a clip from core's audio recorder, runs `transcribe/3` off the LiveView process and sends the page `{:dictated, id, text}`, trimmed and never empty. With `into` the words also go into a `<textarea>` or `<input>` (`mode`: `:append`, `:replace` or `:at_cursor`) and fire an `input` event, so the form's `phx-change` runs. A failure shows under the button; with `show_error={false}` the page gets `{:dictation_failed, id, reason}` instead, and `message/1` gives the same words. Any other attribute is a `transcribe/3` option, and `endpoint` takes a uuid, a name or a struct. A page that defines `handle_info/2` needs a clause for `{:dictated, …}`. The recorder is not in a released core yet (3.3.0 is the latest): until then the component compiles and shows nothing to record with.
- The module declares the task **`ai.dictation`** (`needs: [:audio_input]`).
- **`PhoenixKitAI.transcribe/3`: speech to text**, the reverse of `speak/3`. It takes the recording's bytes (WAV, MP3, FLAC, OGG, WebM, M4A, the format read from the bytes), `%{data:, format:}` or a `data:audio/…` URL, and returns `{:ok, %{text, language, model, transport, duration, request_uuid, cost}}`. A recording without speech is `{:ok, %{text: ""}}`, not an error. It takes one of two paths, picked per provider and model: a chat request with the audio as an `input_audio` part, answered as JSON (OpenRouter always, so Gemini or GPT-4o audio), or `POST /audio/transcriptions` for a speech-to-text model (`whisper-1`, `gpt-4o-transcribe`, Groq, Mistral's Voxtral transcribe). `transport:` picks one by hand. The options are `model:`, `instructions:` (part of the prompt, or Whisper's `prompt`), `language:`, `format:`, `temperature:` (default 0) and those of every verb (`task:`, `user_uuid:`, `cache:`, `capture_request_content:`, …). Each call is logged as a `"transcription"` request with tokens, cost, the audio's format, size and length, never the audio itself. An adapter can name its path with the new optional `PhoenixKitAI.Provider.transcription_transport/2`. New app env: `:max_audio_bytes` (25 MB).
- **The guard knows audio** (`:audio_input`, a hard need like `:vision`). A chat call with an `input_audio` part, or `transcribe/3` on its chat path, sent to a model that does not take audio is refused with `{:model_unfit, [:audio_input]}` before any request. The flag comes from OpenRouter's and DeepSeek's `audio` input modality; for Anthropic it is `:no`, for Mistral `:unknown`. It can be declared on an endpoint ("Audio" in the Current Model panel) and appears as a badge. Tasks can declare `needs: [:audio_input]`.
- Migration **V6** adds the `audio_input` flag column to `phoenix_kit_ai_model_capabilities` (`unknown` by default). Run `mix phoenix_kit.update`. Until it has run, the capability snapshot neither loads nor saves, and the cache fills from the catalogues on its first refresh, as with V2.
- **A site-wide monthly spend cap** (`ai_monthly_cap`, US dollars, `0` or blank for none), next to the daily caps. It covers the calendar month of the site time zone, and a call over it returns `{:error, {:budget_exceeded, :global_month}}` before any provider call. The month's sum is reused for 30 seconds, and read on every check from the warn percent up (`:budget_month_cache_ttl`, milliseconds, `0` for off). Watchers are told of a refusal once per local month. A vision batch stops on it, whoever its items are for.
- **Images in embeddings:** `embed/3` takes `{:image, input}`, `{:image, input, caption}` and `%{image:, text:}` next to texts for multimodal models. The answer names its `"space"` (`"<model>:<dimensions>"`): vectors from two spaces are not comparable.
- **Located answers:** `detect_regions/4`, `describe_image/3` with `regions:`, `extract_text/3` with `boxes: true` and `check_statements/4` (supported, contradicted or insufficient, with the deciding image and box; `confirm:` keeps a contradiction only when a second check agrees). All boxes are `PhoenixKitAI.Box`, read in the format of the model that answered (`:box_formats`, a call's `box_format:`).
- **`vision_batch/3`:** one vision verb over many items with a status per item, a `budget:` stop and a stop on refusals every later item would hit. `group: n` asks several plain items in one call, with an equal share of the cost.
- **`fallback_models:`** on `describe_image/3`, `extract_text/3` and `compare_images/4` (and the verbs built on them) runs the verb again with the next model on errors another model could avoid; never on a refusal, a key or balance error or an input error.
- **Runs:** `run:` and `step:` on every verb tag every row the call writes. `run_costs/2` totals a run by step and model, and `list_requests/1` and `get_usage_stats/1` filter by them.
- Vision results carry `:cost`.

### Changed

- **A JSON answer cut off at the output limit is an error,** vision or chat: `{:error, {:output_truncated, text}}`, billed and logged. A text answer carries `truncated: true`.
- **A vision verb's safety refusal is `{:content_policy, _}`** (a 400, 403 or 422, or a 200 with `finish_reason: "content_filter"`, as the image adapters already said). Plain chat keeps its generic errors. A text answer with no text is `:empty_response`.
- **A model id the provider does not serve is `:model_not_found`** on every call, instead of a generic `{:api_error, _}`.

### Fixed

- **A chat message's audio, images and files are no longer stored as base64 in its usage row.** Each media part is kept as a placeholder with its type, format and size (`PhoenixKitAI.MessageParts`), in both `messages` and `request_payload`. A three-minute WAV used to add about 15 MB to a row, stored twice.
- **The Usage tab's request details no longer crash on a message whose content is a list of parts.** Opening such a row raised in the template, and the error put up to about 4 KB of the part's base64 into the log. Text parts now show as text and media parts as "Audio (wav, 5.8 MB), not stored". Rows written before this fix show the same way; their bytes are not displayed. A row's `input` (speech, a transcription prompt) now shows too.
- **Installs with a named schema:** every read of Oban's table now takes the running instance's prefix. Without it the translation dedupe stopped working with no error, and the same translation was billed twice. The legacy key migration is no longer marked complete without having run.
- **A provider's words about a failed call sit behind the capture gate** (`metadata.provider_error_message`, a retention content key) and stay out of the log; a safety refusal's text is masked. A non-string message or a NUL byte no longer raises, and an error sent with a 200 is not read as audio.
- **Vision answers:** a JSON array no longer raises out of a verb after a paid call; an object without a regions list is unparsed; a refused fallback no longer stops a batch; one bad image fails one item of a group, not its neighbours; numbering from 0 is read as such, while a right numbering with an extra entry numbered 0 is left as it is; `timeout:`, `retry:` and `concurrency:` reach the vision verbs; a caller's cache key no longer serves the verdicts of other statements.
- OpenRouter's transient 402 is retried. A `concurrency:` list without a key keeps the endpoint's limit, and `retry: nil` keeps the configured policy.
- A money limit in the old unit is refused, not removed. A queued manual cleanup leaves out a kind whose period changed after it was queued.
- The Playground no longer puts endpoint A's model list in endpoint B's select when the endpoint changes during the load.

## 0.27.0 - 2026-10-27

### Added

- **The module supplies the manifest of its 8 tables** (`expected_schema/0`, `PhoenixKitAI.ExpectedSchema`), so `mix phoenix_kit.repair` and `mix phoenix_kit.doctor` check and repair them again, now from the module's own chain instead of core's manifest. Generated from `PhoenixKitAI.Migrations` by core's `dev_docs/squash/generate_module_manifest.exs`, never edited by hand. Core uses it from the first release after 2.64.1; before that nothing reads it. Repair is additive (it creates what is missing and reports the rest) and checks the tables only while the database is at the chain's current version. No migration.

### Changed

- **Core pin widened to `>= 2.65.0 and < 4.0.0`:** works with core 3.x (core 3.0 stops creating the module tables; this module's own chain builds its tables). The floor is the first core with the `file_references/0` and `expected_schema/0` callbacks, which now carry `@impl PhoenixKit.Module`.

- The migration chain is now V5 and adopts `phoenix_kit_ai_endpoints`,
  `phoenix_kit_ai_prompts` and `phoenix_kit_ai_requests`, which core's chain
  created before the module had one (core's V135 baseline plus V164, V169,
  V193 and V223). `CREATE TABLE IF NOT EXISTS`, guarded constraints and
  indexes, identical to what a fresh core builds: a no-op on every existing
  install. The adoption runs ahead of V2's statements, because V2 and V4 touch
  those tables. `down/1` never drops them. With it the chain builds all eight
  tables without core (`test/integration/migrations_build_alone_test.exs`,
  core's `ModuleChainCheck`). A change to these tables is now a version here,
  never a core migration. See core's
  `dev_docs/plans/2026-10-25-module-table-ownership.md`.

## 0.26.1 - 2026-10-24

### Fixed

- The Playground shows a call's logged cost under `request_log_mode: :async` too
  (#56). A cost known only from the usage row (Anthropic's list price, a catalogue
  or manual price) used to vanish because the row was still queued; the Playground
  now waits once, up to 2 s, for the queue before reading it. Synchronous logging
  and a full queue take the old path.

### Changed

- Dependencies updated: PhoenixKit 2.64.1.

## 0.26.0 - 2026-10-24

Requires PhoenixKit `~> 2.64`. Upgrade both packages together, then run
`mix phoenix_kit.update`: core V223 converts the request journal and this module's
V4 converts spend caps, task money limits and manual prices from legacy
millionths into dollar strings. Custom callers must pass dollar strings or
`Decimal` amounts instead of scaled integers.

### Added

- AI tasks declare required model capabilities, with model recommendations,
  endpoint declarations and a cached capability catalogue.
- Task guard checks capabilities before calling a provider, supports verified-only
  operation, private off-purpose flags, blocks, watchers and activity notifications.
  `ai.manage` controls guard changes and sensitive reasons.
- Task and per-user limits track requests, tokens and dollars across calendar
  periods, with warnings, overrides and explicit forgiveness. A task may disable
  its per-user limits.
- Chat tool calling preserves tool calls and tool results across rounds, including
  JSON/schema response modes, and records the calls in the usage journal.
- Concurrency limits with queued admission, retry backoff, per-call model selection,
  endpoint/credential lookup caches and optional asynchronous request logging.
- Manual per-million-token pricing for models whose catalogue has no price.

### Changed

- Costs, prices and spend caps use decimal dollars throughout. Usage costs retain
  18 decimal places; ambiguous legacy numeric settings fail closed until migrated.
- Provider models, headers and capability rules follow core's integration registry.
  Endpoint forms follow the selected provider and connection, and the Playground
  shows estimated cost where available.
- Journal writes suppress database query logging so request content is not logged.

### Fixed

- Provider errors expose safe classifications instead of response bodies or credentials.
- Endpoint ordering uses the name as a deterministic tie-breaker; connection-change
  form parameters preserve intent and invalidate stale discovery state.
- Guard identity checks, native provider model filters, alert routing and stale
  permission checks were corrected during the merged PR reviews.
- The core dependency floor now requires V223. LiveView tests authenticate real
  fixture sessions, exercising current session rights, and the Anthropic header
  fixture no longer relies on overriding a built-in through a module contribution.

## 0.25.5 - 2026-10-13

### Fixed

- Switching the endpoint form's model type clears loading indicators when
  its connection is no longer connected and no replacement fetch starts.
- Model discovery resolves the current form selection when it finishes,
  preserving a model chosen during the fetch and an explicitly cleared model.
- Model and voice discovery no longer follows redirects, matching the
  completions and provider-adapter URL policy.
- Endpoint-form failures and discovery transport errors log only their shape.
  Model-fetch raises, exits and throws are caught before a task crash report
  can expose exception messages or stack arguments; the picker offers Retry.

## 0.25.4 - 2026-10-13

### Changed

- Keys and user content stay out of process messages and logs (PR #36): change
  broadcasts carry the record's uuid only, the endpoint form and the
  Playground pass connection / endpoint uuids and resolve the key where it is
  used, catch-all `handle_info/2` clauses log the message's shape, and a
  translation failure is logged and broadcast as a static `{category, detail}`
  pair.
- The endpoint form's model and voice fetch runs off the LiveView process
  (`start_async/3`), drops results for a connection or model type the operator
  has left, and always settles the loading state, including when the fetch or
  the validation task crashes.
- A saved `base_url` is checked against the image-fetch host policy, names
  included: a name resolving to an internal address (or ending `.internal`) is
  refused. Resolution happens only when the URL changes, in at most two
  seconds; the form's per-keystroke changeset never resolves. Chat and adapter
  requests no longer follow redirects.
- The translation sweep translates with `Translations.unattended_endpoint_uuid/0`:
  an explicit endpoint setting is binding (gone or disabled stops the tick as
  `:ai_unavailable`), and the "last used" endpoint is never consulted. A
  rate-limited translation job snoozes at most five times before it counts as
  an ordinary failure.
- `duplicate_prompt/3`, `enable_prompt/2`, `disable_prompt/2` and
  `reset_prompt_usage/2` take `:actor_uuid`; resetting usage logs
  `prompt.usage_reset`. A duplicated prompt keeps its system prompt.
  `search_prompts/2` matches LIKE metacharacters literally.

### Fixed

- Every `Integrations.validate_connection/2` result is handled (`:ok`,
  `{:ok, note}`, `:unverified`, `{:error, _}`); the latter two used to crash
  the endpoint form.
- A raise inside the translation engine ends in a terminal
  `translation_failed` event instead of a silent retry.
- Fold-out sections (`<details>`) stay open across re-renders.
- Toggling or deleting an endpoint or prompt that was removed in another tab
  shows a flash instead of crashing; client sort params are whitelisted.
- A failed validation task shows "The request could not be completed" rather
  than `Unexpected error: :request_failed`.

## 0.25.3 - 2026-10-06

### Fixed

- The legacy `api_key` migration marker is written once and stays
  (PR #35). `mix phoenix_kit.update` and `mix phoenix_kit.doctor` start the host
  with core's `update_mode` on, where `Settings.get_setting/2` answers `nil`
  without reading, so the marker looked absent and every such boot stamped a
  new value, adding a permanent settings-history entry each time. The check now
  reads the row itself.
- The `run_legacy_api_key_migration/0` docs said the legacy `api_key` column is
  never cleared; it is cleared to `""` when an endpoint is migrated.

## 0.25.2 - 2026-10-05

### Fixed

- Changing a sweep interval leaves an already-due scheduled tick at its original
  time instead of postponing it again.
- Translation sweep back-off checks the latest job even when it was queued
  before the 24-hour window. An older job discarded recently no longer masks a
  later success and holds the resource back.
- HexDocs source links use the `v`-prefixed release tags.
- Source-prefix tests use the public tuple return shape, removing unreachable
  branches and Elixir type warnings.

### Changed

- Newly provisioned shared translation prompts use `{{SourceFields}}` to send
  exactly the supplied fields, including custom names, without leaving absent
  fields as unbound slots. Existing operator-edited prompts are preserved;
  update their SOURCE block to `{{SourceFields}}` to adopt this format.

## 0.25.1 - 2026-10-05

### Fixed

- A translation could be queued twice by two simultaneous requests (a double
  click, or the same page open in two tabs) (PR #34). Both callers ran "is a
  job in flight?" before either inserted, so the model was called and billed
  twice and the second result overwrote the first. `Translations.enqueue/1`
  now takes a transaction-level advisory lock on the
  (resource, scope, target language) identity around the check and the insert.
  The second caller waits, then answers `conflict?: true`. Other resources and
  languages do not wait. A caller already inside its own transaction takes no
  lock and opens no nested transaction. If anything fails under the lock, the
  check and insert run once more without it, so a translation is never
  silently skipped.

## 0.25.0 - 2026-10-01

### Added

- **Endpoints by name** (PR #33). `PhoenixKitAI.get_endpoint_by_name/1` and
  `resolve_endpoint_by_name/1` find an endpoint by its name, ignoring case and
  surrounding spaces, so an app can say "Label reader" instead of carrying a
  uuid. Disabled endpoints are returned (calling one is still refused). With
  no exact match the oldest endpoint wins.
- **Per-user call cap.** `ai_daily_calls_per_user` (`Budget` scope
  `:user_calls`) caps how many successful calls one user makes in 24 hours,
  whatever each cost. Hitting it returns `{:error, {:budget_exceeded,
  :user_calls}}`. The `[:phoenix_kit_ai, :budget, :warning]` event reports
  call counts for this scope.
- **`source_prefix:`** on `list_requests/1` and `get_usage_stats/1` totals one
  app's calls across its many `source:` strings. LIKE wildcards in the prefix
  are matched literally.
- **`images_as:`** on `extract_text/3` says how several images relate:
  `:pages` (default), `:separate`, or a sentence of the caller's own. Per-call
  `temperature:`, `max_tokens:`, `top_p:` and `seed:` are documented.

### Changed

- The AI admin pages use core components (modal, accordion, status badge,
  checkbox toggle, select, button) and gettext the request-details labels.

### Fixed

- The endpoints and prompts pages relied on a table toolbar slot
  (`:toolbar_primary`) and an untitled `form_section` that exist only in
  unreleased core, so on released core the New Endpoint and New Prompt
  buttons were missing and the app compiled with warnings. They use
  `:toolbar_actions` and a plain card again.

## 0.24.1 - 2026-09-24

### Fixed

- **Translation parsing refuses marker lines that nobody asked for** (PR #31).
  Models sometimes turn a field's Markdown headings into marker lines
  (`---MINIATURE_DETAILS---`, `---SIZE AND USABLE SPACE---`) or repeat a
  requested marker. The first case used to cut the field short at that
  line; the second left the marker lines inside the value. Both now
  return `{:parse_error, {:unexpected_markers, names}}`. A section
  holding nothing but an unbound `{{slot}}` is still dropped silently.
- A translated value that quotes a `{{placeholder}}` its source does not
  contain (a model's note about an unbound prompt slot) returns
  `{:parse_error, {:placeholder_echo, fields}}` instead of being persisted
  with the note appended.
- `TranslateWorker` retries both new errors, like `missing_fields`, and
  classifies them for the activity log.
- Content that carries marker-shaped lines of its own
  (`----- Original Message -----`, `--- OR ---`) still translates. The
  response may contain as many such lines as the source values do.
  `Translation.parse_response/3` takes the source values as `sources:`.

## 0.24.0 - 2026-09-24

### Added

- **`PhoenixKitAI.TranslationSweep`** (PR #29). This is the shared engine
  behind a module's background AI-translation top-up. The module keeps its
  own Oban worker and implements the callbacks (`sweep_key/0`,
  `sweep_settings/0`, `sweep_resource_types/0`, `sweep_candidates/2`,
  `sweep_prompts/0`, and optionally `sweep_ready/1`). The engine handles the
  rest:
  - the self-rescheduling chain, with one waiting tick per worker
  - the gates
  - the `batch` and `max_in_flight` caps
  - skipping pairs that already have a job in flight
  - a 24-hour back-off for a pair whose latest job was discarded
  - the last outcome, stored under
    `ai_translation_sweep_last_run_<sweep_key>` and written only when it
    changes

  `reschedule/1`, `run_tick/2` (`:manual` skips only the automatic switch),
  `status/1` and `last_run/1` are there for a settings panel.

### Changed

- **Requires `phoenix_kit` 2.38 or later.** Activity entries now go through
  core's never-raising `PhoenixKit.Activity.log/3`, and the acting user is
  read through `PhoenixKitWeb.Actor`, which checks the scope first and then
  the current user. The module's own guard/rescue wrappers are removed.
- The legacy API-key migration test now asserts its activity entry.

### Fixed

- A sweep interval of zero, a negative number or an unreadable value is
  treated as one minute. Before, each tick scheduled the next one to run
  immediately, so the chain never paused.

## 0.23.2 - 2026-09-23

### Added

- **Terminology glossary for AI translation** (PR #30). The shared
  translation prompt has a new `{{Glossary}}` slot, filled from the
  `ai_translation_glossary_<target_lang>` setting, or from
  `ai_translation_glossary` when no per-language value is set. The
  per-language value replaces the shared one; the two are never combined.
  The text is passed to the model verbatim under a "TERMINOLOGY" heading,
  and renders as nothing when no glossary is configured.
  `Translation.translate_fields/6` takes a `glossary:` option to override
  the setting for one call (a binary), or to translate with no glossary
  (`nil`). If the settings lookup fails, the translation continues without
  a glossary and a warning is logged.
- `Translations.glossary/1` and `Translations.glossary_setting_key/1`.

### Upgrade note

- The shared prompt is only created on installs that don't have one yet;
  an existing prompt is never rewritten, because operators can edit it. On
  an install provisioned before 0.23.2, add a `{{Glossary}}` line to the
  "PhoenixKit Translate Content" prompt, above the SOURCE block, or the glossary
  settings have no effect.

### Changed

- `Glossary` joins `SourceLanguage`, `TargetLanguage` and `SourceFields`
  as a reserved translation-prompt variable.
- `mint` locked at 1.10.1 (EEF-CVE-2026-82672).

## 0.23.1 - 2026-09-17

### Fixed

- **A usage row is kept when a reference names no row** (PR #28).
  `create_request/1` used to fail the insert when `user_uuid`,
  `endpoint_uuid` or `prompt_uuid` named no row — a stale or external user
  id, an endpoint deleted mid-call — so a call already made and paid for
  vanished from the log and from every spend cap. The row is now written
  with that reference empty, the submitted id kept in
  `metadata["unresolved_refs"]`, and a warning logged. It still counts
  toward the endpoint and global caps it can be attributed to, never the
  per-user one. Any other validation failure still returns
  `{:error, changeset}`.
- **Every dangling reference is dropped, not just the first.** Postgres
  reports one broken foreign key per statement, so a row with both a ghost
  user and a deleted endpoint was still lost on the retry. The insert now
  retries until no new reference is refused.
- **The retry works inside a caller's transaction.** The refused insert
  used to abort the surrounding transaction, so the retry raised
  `in_failed_sql_transaction` out of an AI verb whose call had already
  succeeded. The insert runs under a savepoint whenever a transaction is
  open.

### Changed

- `Budget` keeps `status = 'success'` as a literal so core's V193 partial
  indexes on `(endpoint_uuid, inserted_at)` / `(user_uuid, inserted_at)`
  apply; the corresponding AGENTS.md TODO is removed.

## 0.23.0 - 2026-09-15

### Added

- **`{{SourceFields}}` prompt variable.** `Translation.build_variables/3`
  (used by the translation pipeline's `do_translate/6`) now also binds a
  computed `{{SourceFields}}` block — one `---MARKER---` section per field
  actually passed — alongside the existing per-field variables. A prompt
  template can be written against this single variable instead of one
  hardcoded slot per field, so it never has an unbound `{{fieldname}}`
  placeholder for a field the caller didn't supply. Additive: an existing
  prompt built on named slots (`{{title}}`, `{{Title}}`, …) keeps
  rendering exactly as before.
- **`Prompt.unbound_placeholders/1`** — returns the literal `{{...}}`
  sequences left in already-*rendered* text. `PhoenixKitAI.ask_with_prompt/4`
  and `complete_with_system_prompt/5` now call it after rendering: a
  leftover placeholder logs a `Logger.warning` and is recorded as
  `unbound_placeholders` in the request's metadata. Non-fatal — a prompt
  may legitimately contain a literal `{{...}}` unrelated to this engine —
  and metadata-neutral when nothing is unbound (no `[]` added to every
  request row).
- **`put_translation/4`'s `opts` now carries `:source_fields`.**
  `TranslateWorker` threads the `%{field_name => text}` it read via
  `source_fields/2` — captured *before* the AI call, not the resource's
  state at persist time, which can be seconds to tens of seconds later —
  through to the `Translatable` adapter. An adapter that doesn't need it
  (most don't) ignores the key; one that wants to fingerprint what was
  actually translated (e.g. to detect a source that changed again while
  the call was in flight) no longer has to reconstruct it from a
  possibly-stale `resource`.
- `TranslateWorker.retryable?/1` now also treats
  `{:parse_error, {:missing_fields, _}}` as retryable, within the existing
  `max_attempts: 3`. Insurance against ordinary model non-determinism on
  an otherwise well-formed prompt, not a substitute for one.

### Fixed

- **A failed AI request no longer drops its `:attribution`.**
  `log_failed_request/7` merges `attribution` into the request's metadata
  the same way the success path already did, so a timed-out or errored
  call stays traceable to the resource that triggered it instead of only
  the calls that happened to succeed.
- **A provider error delivered inside a 200 response body is now
  classified instead of discarded.** `Translation.handle_ai_response/2`
  normalizes `%{"error" => %{"code" => code}}` to the same
  `{:api_error, code}` shape the transport-error path already produces,
  so the existing retry classification picks up a transient failure
  (observed: a 504 reported in the body by OpenRouter) instead of
  discarding it on the first attempt.
- **`PK_AI_SKIP_DB=1` is reachable through `mix test` again.** The `test`
  alias ran `ecto.create --quiet` unconditionally, so on a machine with no
  reachable Postgres `ecto.create` itself exited nonzero before
  `test/test_helper.exs` ever loaded — the soft-skip documented there
  could never actually trigger via `mix test`. The alias is now a
  function that checks the same env var before deciding whether to
  provision the database at all.

### Fixed (post-merge review of #27)

- **A provider error in a 200 body is classified where the request is
  logged, not only in `Translation`.** `Completion.chat_completion/3` maps
  `{"error": {"code": N}}` through the same `handle_error_status/2` a non-2xx
  status uses, so the usage row is a failure (not a zero-token success), a
  429 comes back `:rate_limited` (snoozed by `TranslateWorker`, not retried
  against its attempts), 401/402 keep their own atoms, and the request cache
  never stores the error for a retry to replay.
- **Translation retries reach the model again with the request cache on.**
  `Translation.translate_fields/6` now passes `:cache` through, and
  `TranslateWorker` sends `cache: :refresh` from attempt 2 when the host's
  cache is enabled. Before, a `missing_fields` answer was stored on attempt 1
  and every retry replayed it.
- **The unbound-placeholder guard scans the template, not the rendered
  text.** New `Prompt.unbound_placeholders/2` (template, variables). A `{{...}}`
  inside source content is no longer reported as an unbound slot, logged, or
  written to request metadata outside the `capture_request_content` gate. A
  cache hit's row now carries `unbound_placeholders` like the fresh row, and
  the key is kept out of the cache key.
- **`mix test` no longer aborts when the database role cannot connect to
  `postgres`.** The alias's `ecto.create` is best-effort; `test_helper.exs`
  still aborts the run on a test database it cannot use.

No action is required from an existing consumer, `phoenix_kit_publishing`
included — every change above is additive: a new template variable, a
new metadata field, a new `opts` key adapters may ignore, and wider
retry/attribution coverage on paths that previously under-reported. A
`Translatable` adapter that wants the staleness-tracking use case this
was built for reads `opts[:source_fields]` in its own `put_translation/4`;
everything else keeps working unchanged.

## 0.22.0 - 2026-09-14

### Added

- **Spend caps** (PR #26). `PhoenixKitAI.Budget` enforces daily caps over
  the trailing 24 hours, globally, per endpoint and per `user_uuid:`, set
  as nanodollar settings (`ai_daily_budget`, `ai_daily_budget_per_endpoint`,
  `ai_daily_budget_per_user`; `0` = no cap). Every provider-calling verb
  returns `{:error, {:budget_exceeded, scope}}` once a cap is reached,
  cached answers included. A `[:phoenix_kit_ai, :budget, :warning]` event
  and a log line fire once per crossing of `ai_budget_warn_percent`
  (default 80). `Budget.status/2` reads spend without side effects.
- **Request cache.** `PhoenixKitAI.RequestCache` (ETS, supervised by
  `children/0`): `cache: true | [ttl:, key:, refresh:] | :refresh` on every
  verb, configured through `config :phoenix_kit_ai, request_cache: [...]`.
  A hit calls no provider and writes a zero-cost usage row marked
  `cached: true`, keeping the attribution and prompt link.
- **Structured output.** `schema:` / `json: true` on `ask/3`, `complete/3`
  and `describe_image/3` return the parsed JSON under `"json"` / `:json`.
  A model that rejects `response_format` gets one retry without it.
- `extract_text/3`: OCR by vision model, with typed blocks, the language,
  a legibility score, `has_illegible_text` and caller-named `fields:`.
- Host apps join the AI-translation pipeline via
  `config :phoenix_kit_ai, translatables: [{type, module}]`.
- A `[:phoenix_kit_ai, :request]` telemetry event fires per usage row.
- `user_uuid:` is recorded on every verb's usage row.
- Saved-prompt rows carry `metadata.prompt_snapshot.hash`.
- `get_usage_stats/1` accepts `until:`.
- Guide: `dev_docs/guides/spend-caps-and-caching.md`.

### Fixed

- **`dry_run:` no longer lifts the spend cap on verbs that ignore it.**
  Only `process_image/4` honours `dry_run:`. Any other verb given the
  option skipped the cap and still called the provider.
- **A prose answer to a JSON vision request keeps its cost.** It covers
  `describe_image/3`, `extract_text/3` and `compare_images/4`. The paid call
  used to leave only a zero-cost error row, invisible to the spend caps.
  It now writes its normal success row, usage included, and the verb still
  returns `{:error, {:no_json_in_response, text}}`. `Images.describe/3`
  takes an `:on_no_json` callback for this.
- A caller cache key (`cache: [key: …]`) on `extract_text/3` now includes
  `fields:`. A different field set no longer gets another set's stored
  answer.
- A usage row that fails to insert, such as one with an unknown
  `user_uuid:`, is logged as a warning instead of vanishing.
- The reorder audit rows name the first id that exists, not the first one
  given.

## 0.21.0 - 2026-09-14

### Added

- **Provider-neutral image processing** (PR #25). `process_image/4` edits
  images with named operations (`PhoenixKitAI.Images.Operations`:
  background treatments, reflections, relight, recolour, upscale, restyle
  and more, extendable through `:image_operations` config or a saved
  `image-op-<name>` prompt) composed into one prompt. Options are fitted to
  the model's published capabilities, dropped with a warning or refused
  under `strict: true`, and `dry_run: true` returns the plan without a
  request. `verify:` attaches a vision check of the result.
- `edit_image/4` for prompt-driven edits, `describe_image/3` (free text or
  schema-parsed JSON) and `compare_images/4` as vision verbs, plus
  `image_models/2`, `image_model/1`, `image_options/1` and
  `image_operations/0`.
- `PhoenixKitAI.Provider` behaviour with OpenRouter (unified `/images`),
  xAI (JSON `/images/edits`), OpenAI (multipart `/images/edits`, masks) and
  an OpenAI-compatible chat-completions default. Hosts add adapters through
  `:provider_adapters`.
- `PhoenixKitAI.Providers.HTTP`: one bounded, host-checked image fetcher
  (resolved addresses, every redirect hop, `:max_image_bytes`,
  `:allow_internal_image_urls`). Output URLs always come back as bytes.
- `image_edit` and `vision` request types, logged with image counts, byte
  sizes, operations and warnings, never the image bytes. Error payloads are
  kept only under the content-capture gate. A
  `[:phoenix_kit_ai, :image, :request]` telemetry event fires per call.
- Playground image-edit card: upload, operations, model override,
  capability-driven option selects, Describe and verify.

### Changed

- `generate_image/3` goes through the endpoint's adapter: OpenRouter
  endpoints now post to `/images` instead of `/images/generations`. The
  result also carries `:model` and `:warnings`.
- The Endpoints list defaults to newest first, matching what mount assigns.

### Fixed

- **Chat-completions image edits no longer accept options they never
  send.** On the OpenAI-compatible default adapter, and on OpenRouter with
  `transport: :chat`, only an aspect ratio reaches the provider. Yet
  `process_image/4` fitted `background`, `output_format`, `size` and the
  rest as if they were sent, without a warning, and `:remove_background`
  kept its "fully transparent" wording. A new optional
  `Provider.image_edit_options/2` callback declares what an edit sends:
  anything else is dropped with a `{:dropped_option, …}` warning, and the
  operation falls back to its white-background wording. Stored endpoint
  defaults the edit cannot send are left out without a warning.

## 0.20.1 - 2026-09-13

### Fixed

- **Admin page titles are translated again.** 0.19.3 moved every page's
  title into a plain-string `page_title` assign, which core's admin layout
  renders as the header — so the Playground and Prompts titles lost their
  Estonian and Russian translations (the next `gettext.merge` would have
  deleted them), and the endpoint/prompt form titles were never translated
  at all. Every title assign now goes through `gettext/1`; the catalogues are
  re-extracted with `et` and `ru` entries for the six new form-title msgids.
- The Endpoints LiveView derives its mount title/subtitle from the same
  helper `handle_params/3` uses instead of duplicating the strings.
- `test/test_helper.exs`'s connect-failure messages had lost their line
  breaks and pointed at a preflight diagnostic that isn't printed on that
  path; they carry the `createdb` hint again.
- `AGENTS.md` now documents the `ai.translation_added` /
  `ai.translation_failed` activity entries added in 0.20.0.

## 0.20.0 - 2026-09-10

### Added

- **`TranslateWorker` now writes an `ai.translation_failed` activity entry on
  every terminal failure**, mirroring the existing `ai.translation_added`
  success entry. Covers both `perform/1`'s setup-failure branch (bad args,
  unknown adapter, missing resource) and `fail/3`'s two terminal clauses
  (deterministic discard, or a retryable reason with attempts exhausted) —
  never on a pending retry, matching the existing PubSub broadcast's own
  silence there. The raw failure reason is never persisted verbatim; a new
  `classify_reason/1` reduces it to a short, static classification tag first,
  since some failure shapes can embed resource content (#24).

### Fixed

- **`classify_reason/1`'s persist-failure detail was unreachable.** The
  generic `{:persist_error, _reason}` clause matched before the specific
  `{:bad_put_translation, _other}` clause, which only ever matched a shape
  nothing in the module produces at the top level in production —
  `persist/2` always wraps it as `{:persist_error, {:bad_put_translation,
  _}}`. Every persist failure logged with `reason_detail: nil` instead of
  distinguishing "adapter returned a malformed shape." Reordered the clauses
  and added the analogous `{:persist_error, {:exception, _}}` case.

## 0.19.3 - 2026-09-07

### Fixed

- Removed duplicate page headings across AI admin pages (Endpoints, Prompts, Prompt form, Playground, Endpoint form) — each repeated the page title already shown in the top breadcrumb bar.
- Fixed the Endpoints page breadcrumb title going stale after switching to the Usage tab.

## 0.19.2 - 2026-08-21

### Changed

- **`ai_multilang_tabs` defaults now match core's headerless multilang
  tabs.** `show_header` / `show_info` default to `false`, so AI-enabled
  forms no longer keep a "Content Language" header row every other form
  has lost. Pass `show_header={true}` to restore it (#22).

### Fixed

- **The playground voice test no longer races `verify_on_exit!`.**
  `Session.send_text/2` and `finish/1` are casts; the LiveView handler
  returns before the session process consumes them. The mocks now signal
  the test process (#22).
- **Prompt/endpoint delete-button tests no longer assume HEEx attribute
  order** on `table_row_menu_button` (post-merge, surfaced by core
  2.13.5).

## 0.19.1 - 2026-08-14

### Fixed

- **A request referencing a missing prompt returned a 500 instead of a changeset
  error.** `Request.changeset/2` declared no `foreign_key_constraint` for
  `prompt_uuid` at all, so the violation escaped as a raw
  `Ecto.ConstraintError`. It now declares **both** names the constraint can
  carry: core's v135 adds this foreign key twice under two names, each block
  guarded only by its own, so a freshly migrated database has both while an
  older one has only `phoenix_kit_ai_requests_prompt_uuid_fkey`. Ecto matches by
  name and Postgres reports one `conname`, so the name that exists matches and
  the other is inert — and this stays correct now that core 2.4.0's V169
  converges the pair on the legacy name (#21, #19).

- **Three tests had been asserting behaviour this package no longer has**, and
  had been failing since 0.15.0/0.16.0 without blocking a release:
  `speak/3`'s response shape gained `:timestamps` in 0.16.0; TTS `cost_cents`
  stopped being `nil` in 0.15.0 when it began being estimated from
  `TtsPricing`; and the image-generation override test asked a stored `quality`
  default to disappear because `size` was overridden, which the code never did
  and never should. Nothing runs `mix test` automatically here — neither
  `precommit` nor CI on push — which is why they sat red.

### Changed

- Minimum `phoenix_kit` is unchanged at `~> 2.0`; the lockfile moves to 2.4.0.

## 0.19.0 - 2026-08-12

### Added

- **Per-module Gettext i18n (en/ru/et).** This package now owns a
  `PhoenixKitAI.Gettext` backend and its own catalogues under `priv/gettext/`
  (338 msgids per locale). Previously `use PhoenixKitWeb, :live_view`
  transitively supplied core's backend, so all 402 `gettext` calls here looked
  their msgids up in *core's* catalogue — the interface rendered in English
  whatever the locale, with nowhere for a translator to add strings for this
  package. Tab and permission-matrix labels are wired through
  `gettext_backend`/`gettext_domain`, and `translatable_labels/0` anchors the
  five labels declared as plain struct literals so `mix gettext.extract` can
  see them and `mix gettext.merge` stops deleting them (#17).
- **`PGDATABASE` / `PGPOOL` overrides for the test suite.** `config/test.exs`
  reads both from the environment, falling back to the previous hardcoded
  database name and `System.schedulers_online() * 2`. Without them the only
  way to run the `:integration` half of the suite was a Postgres role holding
  `CREATEDB` — which a shared or managed instance withholds, so those ~545
  tests silently excluded themselves and the run still exited 0. Same
  mechanism core `phoenix_kit` already uses. CI and a plain local `mix test`
  are unaffected (#18).

### Fixed

- **Foreign-key violations on `phoenix_kit_ai_requests` escaped as raw
  exceptions.** `Request.changeset/2` declared `foreign_key_constraint/2` for
  `:endpoint_uuid` and `:user_uuid` without an explicit `:name`, so Ecto
  derived `phoenix_kit_ai_requests_<field>_fkey` — but core's migration chain
  names these constraints `fk_ai_requests_endpoint_uuid` and
  `fk_ai_requests_user_uuid`. The derived names exist on no database, so
  neither declaration could ever match and both were dead code: logging a
  request against a since-deleted endpoint or user raised `Ecto.ConstraintError`
  out of `create_request/1` instead of returning `{:error, changeset}`. Both
  constraints now pin core's actual names, and a database-free test asserts
  no FK constraint on this changeset carries a derived `*_fkey` name.
- **Two translated strings had raw English stitched into them**, so no
  catalogue could translate them: the endpoint save-flash interpolated the
  literal `"created"`/`"updated"`, and the AI-translate scope picker
  interpolated `"language"`/`"languages"` through a hand-rolled pluraliser
  that hardcoded English's two-form rule, making Russian's three forms
  unreachable. Both now use real `gettext`/`ngettext` calls (#17).
- Several tooltips and count+noun fragments in the endpoints and prompts
  templates were never wrapped in `gettext()` at all, so they were invisible
  to extraction regardless of backend (#17).

### Changed

- Dependency updates: `phoenix` 1.8.11, `beamlab_ex_aws_sqs` 5.0.1, `xai`
  0.2.1, `hackney` 4.7.4 and the transitive set.

## 0.18.2 - 2026-08-11

### Fixed

- **`PhoenixKitAi.version/0` reported 0.18.0 in the 0.18.1 release.** The
  version is kept in three places — `mix.exs`, the hardcoded `version/0`, and
  the test asserting it — and 0.18.1 moved only the first, so the published
  package reported a version it was not and its own version test failed. All
  three move together here.

## 0.18.1 - 2026-08-11

### Changed

- Dependency updates: `phoenix_kit` 2.2.0 and the transitive set it pulls
  (`phoenix` 1.8.10, `hackney` 4.7.3). No source changes in this package.

## 0.18.0 - 2026-08-10

### Changed
- **⚠️ Requires `phoenix_kit ~> 2.0`.** The pin moved from `>= 1.7.214` to `~> 2.0`, so this release no longer resolves against core 1.7. Core 2.0.0 squashes the migration chain to a `V135` floor and *refuses* to migrate a database below it — read core's 2.0.0 CHANGELOG before upgrading, and check `mix phoenix_kit.status` first. A host below V135 must install `phoenix_kit 1.7.236` (the migration bridge) and migrate up to at least V135 before moving to 2.0. Nothing in this package touches migration internals; the change here is the pin itself.

### Added
- **Usage-sink dispatch (`handle_ai_usage/1`).** Every persisted `%Request{}` is now offered to each discovered module exporting `handle_ai_usage/1` — the zero-coupling observer seam, mirroring the Translatables discovery pattern. Best-effort per sink: a sink that raises, throws, or exits is logged and never breaks request logging. First consumer is the projects work ledger's AI attribution. See `PhoenixKitAI.dispatch_usage_sinks/1`.
- **Opaque `:attribution` metadata on AI calls.** Callers may pass `attribution: %{...}`; it is normalized to string keys and recorded verbatim into request metadata. This package never interprets it — usage sinks do. `TranslateWorker` and the form glue now populate it with `resource_type` / `resource_uuid` / `actor_uuid`.
- **VALUE MODE for AI-translate on unsaved forms.** A `FormBinding` may now export the optional `source_fields/2` callback returning the primary-language values straight from the live form's assigns. When present, `:new` forms get AI translation instead of being disabled-until-saved: with no record for the Oban worker to load, the glue translates the live values through the same `Translation.translate_fields/6` core, over supervised tasks (concurrency 4) that self-send results in the exact message shape the PubSub path delivers — so the whole progress/stall/apply state machine is reused unchanged, and the applied changeset persists with the eventual create. Bindings without the callback keep the old behaviour.

### Documentation
- `Request.cost_cents` is documented at the schema as the misnomer it is: the stored unit is the same 1/1,000,000-of-a-dollar unit `TtsPricing` uses, **not** cents, so cents = value ÷ 10,000. Multiple external reviewers had misread it; the field name is kept for schema compatibility.

## 0.17.1 - 2026-07-27

### Changed
- **Stop calling the deprecated `PhoenixKit.Users.Auth.Scope.admin?/1`.** `PhoenixKitAI.Web.AuthHelpers.admin?/1` now calls `Scope.can_access_admin_area?/1`, the name core renamed it to in phoenix_kit 1.7.214. The old name is a pure `@deprecated` delegate to the new one, so **no behavior changes** — this only silences the deprecation warning host apps were eating on every compile of this library, with no way to fix it themselves. Our own `AuthHelpers.admin?/1` keeps its name (it feeds the `"admin" | "user"` `actor_role` string in `actor_opts/1`), but its doc now states what it actually reports: admin-*area* access, true for any permission holder rather than only the Admin role.
- Dependency floor raised to `phoenix_kit >= 1.7.214` — `can_access_admin_area?/1` does not exist below it, so an older core would be an `UndefinedFunctionError` at call time rather than a warning.

## 0.17.0 - 2026-07-22

### Added
- **`<.ai_multilang_tabs>` component.** Wraps core's `PhoenixKitWeb.Components.MultilangForm.multilang_tabs/1` with the AI-translate button/progress/hint row bundled underneath in the canonical placement — the "just enable it" entry point for the layout every consumer (catalogue, projects, publishing) was previously hand-building. Attrs mirror `multilang_tabs/1` plus an `ai_translate` config map from `FormGlue.ai_translate_config/1`; when that's `nil` or disabled, renders byte-identical to core's tabs alone, so the attr is safe to pass unconditionally. The modal is not bundled (HTML forbids nested `<form>`s) — keep `<.ai_translate_modal>` outside the host's outer form as before. See PR #14.

## 0.16.0 - 2026-07-16

### Added
- **`:with_timestamps` option for `PhoenixKitAI.speak/3` / `Completion.text_to_speech/3`, xAI only.** xAI's `POST /v1/tts` accepts `with_timestamps: true` and returns character-level timing (`audio_timestamps.graph_chars`/`graph_times`, parallel arrays) alongside the audio — useful for caption sync, karaoke-style highlighting, or word-level playback in host apps. `decode_xai_audio/3` now parses that into a flat `timestamps: [%{char:, start:, end:}]` list (word boundaries aren't given directly — split on whitespace to derive them); `nil` when not requested or the response doesn't include it. Ignored by Mistral/OpenAI (`timestamps` is always `nil` there too, for a uniform return shape regardless of provider) — neither offers anything equivalent on their TTS APIs (only on their separate speech-*to*-text models, the wrong direction). No price difference confirmed against xAI's pricing page; adds latency for xAI's post-synthesis alignment pass. Verified against the live API, not just documented shape — the response genuinely does switch from the usual raw-binary body to the documented JSON envelope when this flag is set (unlike the base default-shape assumption fixed in 0.14.1, this one held up).
- `phoenix_kit_ai_requests` TTS metadata gains `has_timestamps: boolean` for observability.

## 0.15.1 - 2026-07-16

### Fixed
- **xAI TTS pricing was wrong by ~3.6x.** `TtsPricing`'s xAI rate shipped in 0.15.0 as $4.20/1M characters — sourced from an OpenRouter resale listing, not xAI's own direct-API rate (this module only ever calls xAI's own `POST /v1/tts`, never OpenRouter's proxy of it). Corrected to **$15.00/1M characters**, confirmed against xAI's own pricing page (a flat per-character rate, no per-model breakdown — consistent with TTS having no model concept at all for xAI). Every xAI `cost_cents` value recorded under 0.15.0 is undercounted by the same factor; host apps that care about historical accuracy should recompute those rows (`input_chars * 15` nanodollars) rather than trusting the stored value.

## 0.15.0 - 2026-07-16

### Added
- **Estimated cost for TTS requests.** `cost_cents` (nanodollars) on a `tts` request row was always `nil` — no TTS provider self-reports cost the way OpenRouter's chat completions do (no `usage` object at all in an `/audio/speech` or xAI `/tts` response), so unlike chat/embeddings there was nothing to extract. New `PhoenixKitAI.TtsPricing` module estimates it from a hand-maintained per-provider rate table instead: Mistral and xAI bill per character (`$16` / `$4.20` per 1M chars respectively) and `input_chars` is exact, so those are exact given the rate is current; OpenAI bills per token with no token counts to read back, so it uses the commonly-cited blended rate (~$0.015/min of audio) applied to a duration estimated from `audio_bytes` at the assumed 128kbps MP3 bitrate — an estimate, not exact. Rates are dated in the module doc and will need periodic manual updates as providers change pricing; an unpriced provider still returns `nil`, same as before.

## 0.14.1 - 2026-07-15

### Fixed
- **xAI batch TTS decode against the live API.** `Completion.text_to_speech/3`'s xAI path (`POST /v1/tts`) assumed the documented `{"audio": <base64>, "content_type", "duration"}` envelope. Verified against a live endpoint: the response is the raw audio bytes (e.g. MP3) with status 200 — same ambiguity the OpenAI-compatible path already tolerates. `decode_xai_audio/3` now accepts both shapes, falling back to raw binary only when the body is not JSON at all (so a real error JSON with a missing/null `"audio"` still surfaces as `:invalid_audio_response` rather than the JSON text misread as audio).
- **xAI image-generation form defaults no longer send OpenAI-only fields.** The Endpoint form's Image Generation defaults for xAI are now aspect ratio / resolution (stored in `provider_settings`), and `generate_image/3` applies those as `:aspect_ratio` / `:resolution` instead of the OpenAI `image_size` / `image_quality` columns. OpenAI / OpenRouter keep the existing size/quality behaviour.

### Added
- **xAI batch REST TTS** (landed in 0.14.0, documented here). `speak/3` dispatches to `POST /v1/tts` for xAI endpoints — a single request, complete audio file back — distinct from the Playground's streaming WebSocket path. Request fields: `text`, `voice_id`, `language` (default `"auto"`), nested `output_format`, optional `speed`.

## 0.14.0 - 2026-07-15

### Added
- **Image generation.** `PhoenixKitAI.generate_image/3` (and `Completion.generate_image/3`) call the provider's `POST /images/generations` — the same path and response envelope across OpenAI, OpenRouter, and xAI, so one implementation covers all three (unlike TTS, which needed a separate xAI-specific function). Falls back to the endpoint's stored `image_size`/`image_quality` when the caller passes neither.
  - The Endpoint form gets a new "Image Generation" model type (with its own size/quality picker), gated on the Integrations registry's `:image_generation` capability via `Endpoint.image_gen_model_picker?/1` — shown for OpenAI, OpenRouter, and xAI; correctly absent for providers with no image-gen models (Mistral, DeepSeek).
  - `Endpoint.kind/1` now recognizes image-gen models (`dall-e-*`, `gpt-image-*`, `grok-imagine-image*`, etc.) for admin-UI badging instead of falling back to chat.
  - New `request_type: "image"` in usage tracking (added to `Request`'s valid types).
- **xAI batch REST TTS** via `POST /v1/tts` (dispatched from existing `PhoenixKitAI.speak/3` / `Completion.text_to_speech/3`). Synchronous counterpart to the streaming Playground panel — generate once, cache, serve.
- Depends on `phoenix_kit ~> 1.7.196` (adds the `:image_generation` capability to OpenRouter and xAI — OpenAI already had it).

### Fixed
- **Endpoint form: hide the non-functional TTS model type for xAI.** xAI TTS is not model-based (`POST /v1/tts` takes `voice_id`, nothing in `GET /models`), so picking "Text-to-Speech" always returned an empty model list. `Endpoint.tts_model_picker?/1` hides the option for xAI and resets `model_type` when switching an endpoint onto xAI while TTS was selected.
- **`:image_gen` model filter for xAI.** Relied on `architecture.modality`, which xAI's `/models` never returns — `grok-imagine-image` / `-quality` never matched. No-modality branch now uses `image_price` / id substring the same way the `:text` exclusion already did.

## 0.13.0 - 2026-07-14

### Fixed
- **Streaming voice played nothing at all, with zero errors.** The `XaiVoiceStream` JS hook only created its `AudioContext` reactively when the first audio chunk arrived via `push_event` — not a synchronous user gesture, so browser autoplay policy silently created it `suspended` and nothing ever played. Now unlocked on the first click after the panel mounts (covers the "Connect" click), plus a defensive `resume()` before scheduling each chunk.
- **Silent on iOS Safari specifically**, even after the fix above — WebKit has historically needed a sound actually *played* synchronously within the gesture, not just `resume()` alone. Now plays a zero-length silent buffer in the same click handler (the same technique Howler.js/Tone.js use); a no-op everywhere else.
- `PhoenixKitAI.Realtime.Session` discarded the return value of `send_text`/`send_text_done`, and the Playground silently dropped every realtime event except `"error"` — both now log, which is how the two bugs above were actually found and confirmed fixed (real audio chunks were arriving from xAI the whole time; the bug was entirely client-side).

### Added
- **Visual status feedback in the streaming voice panel.** Audio played via the Web Audio API has no visible player at all, so there was previously no way to tell "silently not working" apart from "actually playing" short of trusting your ears. The panel now shows a live `AudioContext` state, a chunks received/scheduled counter, and a "Test speaker" button that plays a tone independent of xAI entirely — isolates broken audio output (wrong device, muted/silent-switch, OS-level block) from a broken xAI pipeline.
- **Live voice picker.** `OpenRouterClient.fetch_xai_voices/2` hits xAI's `GET /v1/tts/voices` (a different endpoint/shape from `fetch_voices/2`'s Mistral `/audio/voices`) and populates a "Voice" dropdown — includes any custom/cloned voices on the account, not just the 5 built-ins (Ara/Eve/Leo/Rex/Sal), which is why this fetches live instead of hardcoding the list. Falls back to the 5 built-ins if the fetch fails. Disabled once connected — the voice is fixed at connect time, baked into the WebSocket URL by `Xai.Realtime.connect_tts/1`.

## 0.12.2 - 2026-07-14

### Fixed
- **The `cowlib`/`gun` advisory noted in 0.12.0 no longer applies.** `xai` 0.2.0 made `gun` (and `mint`) optional adapters for its gRPC transport (`Xai.Chat`/`Xai.Video`, which this module never calls) instead of a hard dependency. Bumping to `xai ~> 0.2` and not separately depending on `gun` drops `gun`/`cowlib` out of this module's dependency tree entirely — confirmed via `mix deps.get`/`mix.lock` — rather than merely not exercising the vulnerable code path at runtime.
- Depends on `xai ~> 0.2` (was `~> 0.1`).

## 0.12.1 - 2026-07-14

### Fixed
- **0.12.0's `XaiVoiceStream` JS hook bundle never actually shipped.** `package[:files]` in `mix.exs` didn't list `priv`, so `priv/static/assets/phoenix_kit_ai.js` — declared via `js_sources/0` — was left out of the published Hex tarball entirely. Any host app depending on `phoenix_kit_ai` from Hex (not a local path dep) failed to compile with `js_sources/0 bundle not found` the moment the `:phoenix_kit_js_sources` compiler tried to vendor it. `priv` is now included; verified via `mix hex.build`'s file listing.

## 0.12.0 - 2026-07-14

### Added
- **Streaming voice for xAI endpoints.** The Playground gets a "Streaming Voice (xAI)" panel — shown only for endpoints on a provider declaring the `:realtime_voice` capability (xAI, as of `phoenix_kit ~> 1.7.194`) — that connects to xAI's realtime TTS WebSocket (via the new `xai` Hex package's `Xai.Realtime`) and streams synthesized audio back in near-real-time as PCM chunks instead of waiting for a full request/response render.
  - `PhoenixKitAI.Realtime.Session` — a `GenServer` owning one realtime connection per Playground session; monitors the owning LiveView so the socket closes automatically when the LiveView goes away (LiveView `terminate/2` isn't reliable without `trap_exit`, so cleanup is driven from here instead), and runs under a `DynamicSupervisor` (`restart: :temporary` — a dead/ended session is never auto-restarted).
  - A new `XaiVoiceStream` JS hook (`priv/static/assets/phoenix_kit_ai.js`, wired via `js_sources/0`) schedules the streamed 16-bit PCM chunks through the Web Audio API for gapless playback.
  - `OpenRouterClient.resolve_api_key/1` is now public so the realtime session can resolve the endpoint's API key the same way the REST completion path does.
  - Scope is streaming **output** only (type text, hear it spoken) — no microphone input / full-duplex voice agent.
- Depends on `phoenix_kit ~> 1.7.194` (adds the xAI `:realtime_voice` capability) and the new `xai ~> 0.1` package.

### Known issues
- `xai`'s gRPC transport pulls in `gun`/`cowlib`, which currently carries two unpatched upstream advisories (`cowlib` 2.18.0: CVE-2026-43966 MEDIUM, CVE-2026-43969 LOW — both in outgoing HTTP header/cookie construction). No fixed `cowlib` release exists yet; `xai`'s own maintainers accept the same risk for the same reason. This module only uses `Xai.Realtime` (WebSocket, via `websockex`) — the vulnerable gRPC/`gun` code path is never exercised at runtime here. Accepted; re-evaluate once `cowlib` patches upstream.

## 0.11.2 - 2026-07-13

### Fixed
- **`:instructions` steering silently dropped for dated OpenAI TTS snapshots.** `supports_instructions?/1`'s `~r/^gpt-4o.*-tts$/` anchored on the model string ending right at `-tts`, so a pinned dated snapshot (e.g. `gpt-4o-mini-tts-2025-12-15`, as OpenAI publishes for this family) never matched — the exact language-steering hint 0.11.0 added to fix homograph mispronunciation ("come"/"fine" read as English) was being discarded again for any host pinning a dated model. The regex now allows an optional trailing `-YYYY-MM-DD`.

## 0.11.1 - 2026-07-13

### Fixed
- **`:instructions` on TTS no longer breaks Mistral with HTTP 422.** 0.11.0's claim that Mistral's `/audio/speech` schema "allows unrecognized JSON properties" was wrong — `voxtral-*-tts` hard-rejects an unrecognized `instructions` field with a 422 and returns no audio at all. `Completion.text_to_speech/3` now only sends `instructions` to models known to support steering (the `gpt-4o*-tts` family); it's silently dropped for everything else, including older OpenAI `tts-1`/`tts-1-hd` (which predate the field) and Mistral. Dropping the hint degrades pronunciation quality; sending it to an unsupported model destroyed the whole request, so dropping is the only safe default.

## 0.11.0 - 2026-07-12

### Added
- **`:instructions` option for `PhoenixKitAI.speak/3` / `Completion.text_to_speech/3`.** Forwards steerable instructions text to `/audio/speech` (accent, tone, pacing, and which language to read ambiguous input as) — needed for `gpt-4o-mini-tts` and similar steerable models. Fixes a real mispronunciation case: without a way to tell the model which language the input is in, a host app's Italian TTS read homographs like "come"/"fine" as English words. Sent only when the caller passes it (same provider-neutral pattern as `:voice`/`:voice_id`); Mistral's `/audio/speech` schema allows unrecognized JSON properties, so the field is safe to send unconditionally rather than gated per-provider.

## 0.10.0 - 2026-06-18

### Changed
- **The translation modal pre-selects the endpoint you actually used last.** `Translations.default_endpoint_uuid/0` now resolves in order: (1) the `ai_translation_endpoint_uuid` setting (admin override), (2) the endpoint of the most recent **successful chat request** in the AI history (`phoenix_kit_ai_requests`) whose endpoint is still enabled, (3) the first enabled **non-reasoning** chat endpoint (reasoning/"thinking" models break the `---FIELD---` structured-response parser), then (4) the first enabled endpoint. Because the shared `AITranslate.FormGlue` consumes this, the catalogue / projects / publishing translation modals all benefit. The history lookup is a single indexed `ORDER BY inserted_at DESC LIMIT 1` query at mount, gated on AI being enabled (PR #11).
- **Dependency refresh.** `phoenix_kit` 1.7.155 → 1.7.162, `leaf` 0.2.24 → 0.3.0 (pulls in `mdex` / `mdex_native`), `phoenix_live_view` 1.2.1 → 1.2.3, `finch` 0.22 → 0.23, `sourceror` 1.12.0 → 1.12.2. The `phoenix_kit ~> 1.7.155` requirement is unchanged. Dropped the orphaned `earmark` lock entry and flattened an internal `Translations` helper to keep `mix precommit` (`credo --strict`, `deps.unlock --check-unused`) green.

### Fixed
- **`default_endpoint_uuid/0` now actually fails open on a missing AI-requests table.** The new history lookup was wrapped in `safe_ai/2`, which only rescues `UndefinedFunctionError` / `FunctionClauseError` / `ArgumentError` — so a missing or pre-migration `phoenix_kit_ai_requests` table (which raises `Postgrex.Error`) would crash the translation modal at mount instead of degrading to `nil`. The query now carries its own `rescue`, mirroring `job_in_flight?`, so any query error falls through to the next resolution step.
- **AI endpoint form: TTS voice state bugs.** The Mistral voice field is matched by provider **prefix** (a `mistral`-prefixed integration key still maps to `voice_id`), and the stored default voice is cleared when the integration/provider changes — voice slugs are provider-specific, so a Mistral voice must never be sent to OpenRouter on the next `speak/3`. Submitted `provider_settings` now merge onto the endpoint's existing settings instead of replacing them.

## 0.9.0 - 2026-06-15

### Changed
- **Provider list is now discovered dynamically from the Integrations registry** instead of a hardcoded `~w(openrouter mistral deepseek)` whitelist. `Endpoint.valid_providers/0` and `Endpoint.provider_options/0` are built from `PhoenixKit.Integrations.Providers.with_capability(:ai_completions)`, and `Endpoint.default_base_url/1` / `Endpoint.provider_label/1` read each provider's `base_url` / `name` from the registry. Any provider that declares the `:ai_completions` capability — built-in (OpenAI, OpenRouter, Mistral, DeepSeek) or contributed by an external module via `integration_providers/0` — now appears in the AI Endpoint provider picker automatically, with no code change here. In particular, **OpenAI endpoints are now configurable** out of the box.
- Requires **`phoenix_kit ~> 1.7.155`** (adds `Providers.with_capability/1` and `Providers.base_url/1`).

### Fixed
- **Version sync.** `version/0` (and its compliance test) were stranded at `0.1.5` while `mix.exs` had moved to `0.8.0`; all three version sources are realigned to `0.9.0` per the AGENTS.md release checklist.

## 0.8.0 - 2026-06-10

### Added
- **Voice picker for TTS endpoints.** When a TTS endpoint's provider exposes a voice catalogue, the endpoint form's "Default Voice" field becomes a two-level **speaker → mood** picker (Mistral Studio style) instead of a free-text box — pick a speaker (grouped/labelled by language), then its mood; the resolved voice slug is what's stored:
  - `PhoenixKitAI.OpenRouterClient.fetch_voices/2` — fetches `GET /audio/voices` (Mistral-specific; ~30 presets in a single `limit=100` page) and returns a normalized `[%{slug, name, language, gender, tags}]`. The `slug` (e.g. `en_paul_neutral`) is what `/audio/speech` accepts as `voice`, so it stores/sends straight through `speak/3`.
  - The picker fetches inline after the model fetch (reusing the validated key + base_url), only for the TTS type. Providers without a voices endpoint (e.g. OpenRouter) return non-200 and the form falls back to the free-text field — kept provider-neutral.
  - Required-voice hint: when the voice picker is shown (Mistral) and no voice is selected, the form warns that a voice is required — Mistral's `/audio/speech` returns `400` without a `voice`/`ref_audio`.
  - The endpoint's stored default voice is sent on the provider's documented field: `voice_id` for Mistral (matches its OpenAPI schema; the voices catalogue is Mistral-specific so a stored voice is always a Mistral slug), `voice` for everything else (OpenRouter / OSS vLLM presets). An explicit caller-supplied `:voice`/`:voice_id` is never overridden.

## 0.7.0 - 2026-06-10

### Added
- **Model-kind icon column on the AI Usage endpoints list.** A leading icon column (before the endpoint name, in both the table and card views) shows at a glance what kind of model each endpoint points at:
  - Text-to-Speech → `hero-speaker-wave`, Embedding → `hero-rectangle-stack`, Chat/Completion → `hero-chat-bubble-left-right`, each with a tooltip.
  - Classification is inferred from the model id via the new pure helpers `PhoenixKitAI.Endpoint.kind/1` (`:chat | :tts | :embedding`) and `kind_icon/1`, reusing the same `tts`/`embed` substring heuristic as the model picker (endpoints store no explicit type).

### Changed
- **Compacter endpoints toolbar.** The sort/filter UI now shares one row with the New Endpoint button + card/list toggle (moved from the `:sort_bar` slot into the core table's `:toolbar_title` slot) instead of stacking a second row beneath them. No core/`phoenix_kit` change required.

## 0.6.0 - 2026-06-10

### Added
- **Model-type selector on the endpoint form** (Chat / Text-to-Speech). Picking a type filters the fetched model list so TTS models no longer sit undifferentiated in the chat dropdown:
  - New `:tts` model type in `PhoenixKitAI.OpenRouterClient` (`fetch_models_by_type/3`, `model_matches_type?/2`). Since neither Mistral nor OpenRouter expose an audio modality flag, TTS models are matched by `tts` in the model id/name (e.g. `voxtral-mini-tts-2603`); the `:text`/Chat filter now excludes them so the chat picker stays clean. Speech-to-text/transcription models are intentionally not matched (no dedicated type yet).
  - The form re-runs its existing fetch with the selected `model_type`; editing an endpoint infers the type from its saved model id (TTS endpoints open on the TTS filter).
- **Per-endpoint default TTS voice.** A "Default Voice" field (shown only for the TTS type) is stored in `provider_settings["voice"]`; `PhoenixKitAI.speak/3` falls back to it when the caller passes no `:voice`/`:voice_id`. No migration — `provider_settings` is already a map.

## 0.5.0 - 2026-06-10

### Added
- **Text-to-speech support** (`PhoenixKitAI.speak/3`). Synthesizes speech from text through a configured AI endpoint and returns the raw audio bytes, mirroring the `embed/3` path (shared endpoint resolution, credential validation, error mapping, and request logging):
  - `PhoenixKitAI.speak(endpoint_uuid, text, opts)` → `{:ok, %{audio: binary(), format: String.t()}}`. Options: `:voice` (preset id) / `:voice_id` (saved/cloned id) — only the present one is sent, keeping the package provider-neutral — plus `:response_format` (default `"mp3"`) and `:source`.
  - `PhoenixKitAI.Completion.text_to_speech/3` posts to `/audio/speech` and decodes both response shapes: Mistral hosted base64-JSON (`{"audio_data": "<base64>"}`) and the raw binary audio body used by OpenRouter / OSS vLLM.
  - Request log gains a `"tts"` `request_type`. TTS carries no token usage (per-character billing), so rows record `input_chars`, `audio_format`, and `audio_bytes` instead; the input text honours the existing `capture_request_content` PII gate.
  - New `:invalid_audio_response` error reason in `PhoenixKitAI.Errors` for an unreadable/empty audio response.

## 0.4.0 - 2026-06-08

### Added
- **AI translation pipeline + UI (moved from core).** A generic, multi-consumer AI-translation layer now lives in the plugin; consumers (publishing/catalogue/projects) wire in a tiny adapter + form binding and get the rest for free:
  - `PhoenixKitAI.Translatable` — adapter behaviour: `fetch/2`, optional scoped `fetch/3`, `source_fields/2`, `put_translation/4`, optional `pubsub_topics/1`
  - `PhoenixKitAI.Translation` — the `ask_with_prompt/4` call + structured `---FIELD---` response parser, with every failure path normalized to `{:error, atom_or_tuple}`
  - `PhoenixKitAI.Translations` — enqueue, scope-aware in-flight dedup, payload-minimal PubSub broadcasts, `missing_languages/3`, and idempotent default endpoint/prompt provisioning
  - `PhoenixKitAI.TranslateWorker` — the generic Oban worker (threads `resource_scope` to `fetch/3` when the adapter exports it; transient-vs-deterministic retry/snooze/discard classification)
  - `PhoenixKitAI.Translatables` — duck-typed adapter discovery scanning `PhoenixKit.ModuleRegistry` for `ai_translatables/0`
  - `PhoenixKitAI.Components.AITranslate{,.Embed,.FormBinding,.FormGlue}` — the shared AI-translate modal UI + LiveView state/progress/stall glue
- **Reasoning-model parser hardening** (`PhoenixKitAI.Translation.parse_response/2`): strips balanced `<think>`/`<thinking>`/`<reasoning>`/`<thought>` blocks before parsing (an unclosed block is left intact so a real answer is never deleted) and anchors opening `---MARKER---` to start-of-line, so chain-of-thought that mentions a marker inline can't open a section. Reasoning output degrades to a clean `:no_markers` parse error instead of a mis-parsed blob that overflowed a consumer's column on persist.
- `PhoenixKitAI.Routes.ai_path/0` — plugin-owned `/admin/ai` path helper (was a module-specific helper in core's `PhoenixKit.Utils.Routes`)
- Reasoning-model UX hint under the endpoint selector in the AI-translate modal: reasoning models are slower and may return unstructured output — prefer a standard model for translation
- Env-gated local-path dep override in `mix.exs` (`<APP>_PATH`, e.g. `PHOENIX_KIT_PATH=../phoenix_kit`) for cross-repo development; unset resolves to the published Hex pin, so `mix deps.get` / `mix hex.publish` / CI are unaffected

### Changed
- Dependency refresh (`mix.lock`)

### Fixed
- AI-translate form applies a completed translation to the live changeset only for languages this session dispatched — a translation triggered in another session/tab on the same resource no longer clobbers unsaved edits
- `mix precommit` green end to end (credo `--strict` 0 issues, dialyzer 0 errors): closed pre-existing alias-order / nesting / alias-usage findings via behavior-preserving extraction, and removed a dialyzer-dead clause in `Translation`

## 0.3.0 - 2026-05-18

### Added
- Manual sort mode on the endpoints list — picking "Manual" turns rows + cards into a drag-to-reorder `SortableGrid` target; `reorder_endpoints/2` rewrites `sort_order` via the shared `PhoenixKit.Utils.Reorder.reorder/4` two-phase primitive
- Reorder mutations log a single `endpoint.reordered` / `prompt.reordered` activity row with count metadata
- Optional Provider Settings (HTTP-Referer / X-Title) default from `PhoenixKit.Settings` (`site_url` / `project_title`) via `get_setting_cached/1`; per-endpoint fields act as pure overrides

### Changed
- **Minimum `phoenix_kit` is now 1.7.112** — this release uses `PhoenixKit.Utils.{Reorder,Values,Format}` and the `<.form_section>` / `:sort_bar` core components
- Endpoints + Prompts admin tables adopt `<.table_default toggleable>` (card + table views); sort UI moved to the core `:sort_bar` slot
- Endpoint form, Prompt form, Playground migrated to `<.form_section>` / `<.form_actions>` / core inputs — drops ~500 lines of hand-rolled form boilerplate
- Recent Requests table migrated to `<.table_default>`; columns tiered by importance against the admin sidebar breakpoint
- AI pages expand to full width on large screens
- `parse_sort_*` and actor-resolution helpers extracted to `PhoenixKitAI.Web.{SortHelpers,AuthHelpers}` (~75 lines of duplication removed)
- `reorder_prompts/2` migrated to the shared `Reorder.reorder/4` primitive (was an inline single-phase transaction); takes `[uuid]` instead of `[{uuid, sort_order}]`
- i18n: 14+ raw English strings wrapped in `gettext/1`; `@sort_options` moved to a request-time function so `gettext.extract` sees the labels

### Fixed
- Stable `:uuid` tiebreaker on every endpoint/prompt sort branch — tied sort-field values no longer reshuffle between pages/refreshes
- Replaced the bogus `{:id, "ID"}` endpoint sort option (no `id` column — it silently fell through to default sort) with `{:inserted_at, "Created"}`
- Endpoint "Enabled" toggle now submits a hidden `false` companion so unchecking actually persists
- `PromptForm` gained a `handle_info/2` catch-all so an unexpected message can't crash the form
- Quality sweep: all credo `--strict` findings closed (5 complexity refactors via behavior-preserving extraction); `mix precommit` green end to end

## 0.2.1 - 2026-05-12

### Fixed
- `format_price/1` no longer crashes on JSON-integer pricing (free-tier `0` from OpenRouter); coerces via `value * 1.0` before `:erlang.float_to_binary/2`
- Provider dropdown on `/admin/ai/endpoints/new` no longer surfaces the mount-default `"openrouter"` as a dead-end option when the operator has no OpenRouter integration configured

### Added
- Stale-fetch guard on `:fetch_models` — if the operator switches integrations between Task scheduling and message delivery, the response is dropped instead of repopulating models for the wrong integration

### Changed
- Quality sweep: 7 of 12 pre-existing credo findings closed (two `cond`→`if/else` conversions, five nested-module alias suggestions in tests) plus one dialyzer dead-pattern clause removed

## 0.2.0 - 2026-05-02

### Added
- Multi-provider support: Mistral and DeepSeek endpoints alongside OpenRouter
- Reasoning chain-of-thought capture (reasoning_effort, reasoning_max_tokens) in request history
- Strict-UUID Integrations API — endpoints pin to a specific integration row via `integration_uuid`
- Legacy `api_key` auto-migration with idempotency guards and `:persistent_term` rate-limiting
- Integration-health badges on endpoints list (missing, error, not connected)
- Integration name + masked API key display on endpoint cards
- SSRF guard on `base_url` (blocks localhost, RFC1918, link-local, IPv6 loopback/ULA)
- `endpoint.masked_api_key/1` head+tail mask (first 8 + last 4 chars)
- Provider-switch resets model selector to avoid stale cross-provider model IDs

### Changed
- Move LiveView data loading from `mount/3` to `handle_params/3` (avoids double-fetch)
- Endpoint form wires through changeset on integration deselect
- `OpenRouterClient` lazy-promotes legacy provider strings to `integration_uuid` on read
- Model fetcher generalized to any OpenAI-compatible `/models` endpoint
- DRY credential resolution across completion, validation, and model fetch

### Fixed
- Provider-switch URL reuse bug — switching provider now fetches models from the new provider's base URL
- Duplicated `mask_api_key/1` removed from Endpoints LiveView (consolidated into schema helper)
- `migrate_legacy/0` now surfaces inner `:error` instead of masking it as `{:ok, _}`
- Snapshot-based UUID lookups in migration prevent N+1 queries
- Compile warnings resolved against phoenix_kit 1.7.x

## 0.1.5 - 2026-04-12

### Fixed
- Add routing anti-pattern warning to AGENTS.md

## 0.1.4 - 2026-04-06

### Changed
- Migrate API key management to centralized PhoenixKit.Integrations system
- Endpoint provider field now stores integration connection UUID
- Endpoint form uses shared IntegrationPicker component
- Declares `required_integrations: ["openrouter"]`

## 0.1.3 - 2026-04-02

### Changed
- Update dependencies

## 0.1.2 - 2026-03-25

### Removed
- Remove leftover `PhoenixKitAI.Migrations.V1` module — all migrations are handled by the parent PhoenixKit package

### Fixed
- Clean up migration references in README

## 0.1.1 - 2026-03-25

### Fixed
- Fix wrong GitHub org in README git dependency (mdon → BeamLabEU)
- Remove unused test.setup/test.reset mix aliases (no local migrations)
- Clarify migration module is called by parent app, not run directly

### Added
- Add versioning & releases section to AGENTS.md

## 0.1.0 - 2026-03-24

### Added
- Extract AI module from PhoenixKit into standalone `phoenix_kit_ai` package
- Implement `PhoenixKit.Module` behaviour with all required callbacks
- Add `PhoenixKitAI.Endpoint` schema for AI endpoint configurations (provider credentials, model, generation parameters)
- Add `PhoenixKitAI.Prompt` schema for reusable prompt templates with `{{Variable}}` substitution
- Add `PhoenixKitAI.Request` schema for request logging (tokens, cost, latency, status)
- Add `PhoenixKitAI.Completion` HTTP client for OpenRouter chat completions and embeddings
- Add `PhoenixKitAI.OpenRouterClient` for API key validation and model discovery
- Add admin LiveViews: Endpoints, EndpointForm, Prompts, PromptForm, Playground
- Add route module with `admin_routes/0` and `admin_locale_routes/0`
- Add `css_sources/0` for Tailwind CSS scanning support
- Add migration module (v1) with `IF NOT EXISTS` for all 3 tables (run by parent app)
- Add behaviour compliance test suite
- Add prompt unit tests (variable extraction, substitution, validation)
