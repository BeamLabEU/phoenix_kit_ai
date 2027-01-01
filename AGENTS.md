# AGENTS.md

Guidance for AI agents working on `phoenix_kit_ai`.

## Overview

AI endpoint management, prompt templates, chat completions, embeddings
(text and images), text-to-speech, speech-to-text, image generation and editing, reading and
locating things in images (boxes, regions, checking statements against
images, batches), realtime voice, and per-request usage tracking. Providers are OpenAI-compatible (chat on Amazon
Bedrock's other models goes through its Converse API, translated both ways —
`PhoenixKitAI.Providers.BedrockConverse`) and are discovered at runtime
from core's `PhoenixKit.Integrations` registry
(`PhoenixKit.Integrations.Providers.with_capability(:ai_completions)`), so there
is no hardcoded provider whitelist. Implements the `PhoenixKit.Module`
behaviour for auto-discovery by the host application; it is a library, and the
host supplies endpoint and router (`config/` exists only for tests).

- **Depends on:** `phoenix_kit` `>= 3.15.0 and < 4.0.0` (Hex; floor 3.15.0,
  the core this module is built and tested against, ceiling open through 3.x.
  Core 3.x does not create this module's tables). No sibling
  `phoenix_kit_*` deps. Non-kit deps: `phoenix_live_view` `~> 1.1`, `gettext` `~> 1.0`, `xai`
  `~> 0.2` (realtime voice only — `Xai.Realtime`; `gun` is deliberately
  not added so cowlib's CVE surface stays out of the tree), `mint` `~> 1.6`
  (`Fetch.Pinned`'s connection; already in the tree through Req), `beamlab_countries` `~> 2.2 and >= 2.2.1`
  (amounts of money by language, `PhoenixKitAI.Money.format/2`; already in the
  tree through core), `rustler`
  (optional, lets the transitive `mdex_native` NIF source-build), plus
  `lazy_html` and `mox` in `:test`.
- **Consumed by:** `phoenix_kit_catalogue`, `phoenix_kit_publishing`,
  `phoenix_kit_projects`, `phoenix_kit_restyle`, `phoenix_kit_ecommerce` — all
  through the `PhoenixKitAI` context module.
- **Admin surface:** one parent tab `AI` at `ai` with six subtabs —
  `ai/endpoints`, `ai/prompts`, `ai/lab`,
  `ai/usage`, `ai/tasks`, `ai/reviews`. The Lab has two tabs in one frame
  (`Web.Lab`: the tab bar and the history column, filtered by tab, "All"
  for both kinds): **One-shot** (`Web.Experiments`, a *run* at
  `ai/lab/<uuid>`; the old `ai/playground[/<uuid>]` and
  `ai/experiments[/<uuid>]` addresses still open it) and **Conversation**,
  in two modes (`Lab.conversation_modes/1`): turn by turn (`Web.LabChat`,
  `ai/lab/chat[/<uuid>]`) and Live (`Web.LabLive`, `ai/lab/live[/<uuid>]`,
  the old `ai/lab/voice` too: a live voice call with xAI's voice agent,
  `Web.LiveTalk` as a `live_render/3` child). Both are kept as a *chat*, a
  live one with `input["live"]`. An item opened in the wrong tab's or
  mode's address is sent to its own. Sub-routes for the new/edit forms come from
  `route_module/0`.
- **Module key** `"ai"`; settings prefix `ai_`.

## What this module does NOT do

- **No column change for `phoenix_kit_ai_endpoints`, `_prompts` or
  `_requests` in core.** Core 2.x's chain created them first; core 3.x no
  longer does, and V5 of this module's chain adopts or builds them and owns
  their shape; core
  refuses a migration that touches a module table (V223 was the last). A
  change is a new version in `PhoenixKitAI.Migrations`, then schema +
  changeset edits here — see "Database & migrations".
- **No per-completion Activity logging.** `PhoenixKit.Activity.log/3` runs on
  endpoint/prompt CRUD and enable/disable toggles, on both the success and
  failure branches, via the `log_failed_*_mutation/3` pipe-step helpers with
  PII-safe `error_keys` metadata, and on each terminal outcome of an AI
  translation job (`ai.translation_added` / `ai.translation_failed`, the
  latter carrying only a static classification tag, never the raw reason).
  Per-request usage already lives in `phoenix_kit_ai_requests`.
- **No forced legacy `endpoint.api_key` migration.**
  `OpenRouterClient.resolve_api_key/1` keeps pre-Integrations endpoints working
  through a three-tier fallback (`integration_uuid` → legacy `provider` string →
  `api_key` column, with a `Logger.warning` only when it reaches the column).
  The migration is opt-in: a host calls
  `PhoenixKit.ModuleRegistry.run_all_legacy_migrations/0` from
  `Application.start/2`, which invokes `PhoenixKitAI.migrate_legacy/0`.
- **No crawling of its own.** `PhoenixKitAI.Fetch` fetches one page when
  a host asks (robots.txt, per-host pace, retries, clean text); the host
  owns the crawl — what to visit, when, and what to do with the text. No
  JavaScript is run.
- **No public HTTP/API surface.** Admin-only; consumers call the `PhoenixKitAI`
  context module.
- **No file storage of its own.** Image verbs take bytes or URLs in and hand bytes back;
  the caller stores results (core's Storage, usually). The one exception is
  AI → Lab's composer, which keeps the media of each experiment in core's
  Storage, in a system library "AI Lab" (slug `ai-playground`,
  `PhoenixKitAI.Experiments.Files`): an upload is stored there and a file
  picked from another library is copied in, so the experiment can be run
  again after the original is edited or deleted; an image answer's pictures
  are kept there too. The other is the Automation node `ai.video_frames`,
  which keeps the frames and soundtrack it cuts in a hidden system library
  "AI automation media" (`phoenix-kit-ai-automation`,
  `PhoenixKitAI.AutomationMedia`, owned by the site's first Owner by uuid)
  so an item carries file uuids, not megabytes; a node saved before its
  "Keep frames and sound as" setting existed keeps the data inline. Nothing
  deletes the files on a schedule (identical bytes come back as the file
  stored first, so its age says nothing about whether a run needs it); the
  library is listed in Media for Owner/Admin (`media_listing: :admins`, not
  managed), who delete what is no longer wanted there. Only the request row
  is kept, and never the image or audio bytes — a chat message's media
  parts are stored as placeholders with their size (`PhoenixKitAI.MessageParts`).
- ⚠️ **The Automation nodes read any Storage file by uuid** (every node that takes a picture, an audio file or a
  video: `AutomationNodes.media/2`), hidden libraries included, with no
  owner or library check: a run has no actor to check against (a triggered run
  is started by nobody), and whoever edits a workflow or a step's input decides
  what it sends to a provider. So `automation.edit` and `automation.operate`
  are trusted-staff permissions; their descriptions say so.
- **No `gun` dependency, on purpose** (see Depends-on: cowlib's CVE
  surface). The `:gun.*` compile warnings a host may see come from the
  optional WebSocket adapter inside the `xai` package; they are harmless
  unless the host runs realtime voice, and that host owns the decision to
  add `gun` itself.
- **No Oban for completions.** Chat, TTS, transcription, embeddings and
  image calls run synchronously. Oban is used only by the AI-translation pipeline
  (`PhoenixKitAI.TranslateWorker`, and the sweep chains consuming modules
  run through `PhoenixKitAI.TranslationSweep`) and by the journal cleanup
  (`PhoenixKitAI.JournalPruneWorker`).
- **No streaming chat responses.** `Completion` returns a full
  `{:ok, response}` and the Lab is request/response. Realtime *voice* is
  the one streaming path, and it is a separate WebSocket transport. (OpenRouter
  speech is streamed on the wire because OpenRouter requires it, but read
  whole before `speak/3` returns.)
- **No automatic cleanup without a period.** The request journal, its
  content and the guard's events are kept forever until a person sets a
  period for them (AI → Usage, `PhoenixKitAI.Retention`); the nightly job
  that `oban_crons/0` puts in the host's crontab deletes nothing until then.
  No `VACUUM` is run from code either.

## Commands

```bash
mix deps.get
mix test                     # the alias tries `ecto.create` first; aborts if the test database is unusable
PK_AI_SKIP_DB=1 mix test     # no Postgres on this machine: unit tests only (never in CI or before a release)
mix precommit                # compile --warnings-as-errors + docs --warnings-as-errors + format + credo --strict + dialyzer; run before every commit
```

`phoenix_kit*` deps resolve from Hex. To run against a local checkout, export
`<APP>_PATH` (the dep's app name upper-cased plus `_PATH`); `pk_dep/3` in
`mix.exs` swaps the Hex pin for a `path:` dep at resolve time. Unset means the
Hex pin, so `mix hex.publish` is unaffected. Run `mix deps.get` with the var
exported before the first `mix test` (a stale lock aborts on the optional
`igniter` dep), and never commit a hand-edited `path:` tuple.

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix deps.get && PHOENIX_KIT_PATH=../phoenix_kit mix test
```

Other useful invocations:

```bash
mix test test/phoenix_kit_ai/completion_test.exs:25   # one test by line
mix test --include destructive                        # opt-in destructive-rescue LV test
```

Repo-local aliases:

- `mix quality` — `format` + `credo --strict` + `dialyzer` (applies formatting).
- `mix quality.ci` — `format --check-formatted` + `credo --strict` + `dialyzer`: it CHECKS formatting rather than applying it, so run `mix format` first.

## Conventions

- **Module key** `"ai"` everywhere; **tab ids** prefixed `:admin_ai_`; **URL
  segments** use hyphens, never underscores (`"ai/endpoints"`). A test asserts
  no tab path contains `_`.
- **Paths** always come from `PhoenixKit.Utils.Routes.path/1`, or from
  `PhoenixKitAI.Routes.ai_path/0` which wraps it — never a hardcoded or
  relative string.
- **Routing** uses the route-module pattern: `PhoenixKitAI.Routes` defines
  `admin_routes/0` and `admin_locale_routes/0`, the same routes with and
  without the `/:locale` prefix, and `route_module/0` returns it. Tabs are
  declared in `admin_tabs/0` with `path:`, not `live_view:`. Never hand-register
  a plugin LiveView route in the host's `router.ex` — PhoenixKit injects module
  routes into its own `live_session :phoenix_kit_admin`, and a hand-written
  route loses the admin layout and crashes socket navigation.
- **LiveViews** `use PhoenixKitWeb, :live_view`, and every LiveView or component
  that calls `gettext(...)` **also** needs `use Gettext, backend:
  PhoenixKitAI.Gettext` on the line immediately after it. `:live_view` imports
  gettext macros bound to core's `PhoenixKitWeb.Gettext`; without the module's
  own line, calls resolve against core's catalogue instead of this module's
  `priv/gettext/` with no compile error. Admin LiveViews do not wrap templates
  in `LayoutWrapper`. Admin assigns available: `@phoenix_kit_current_scope`,
  `@current_locale`, `@url_path`.
- **A nested view (`live_render/3`) starts with no language**: core's
  `on_mount` sets the locale in the page's process only. The parent passes its
  locales in the session and the child's `mount/3` puts them
  (`Web.LabLive` → `Web.LiveTalk`); without it the texts turn English once the
  child connects.
- **Edit pages are named by their record** (core's header-trail rule,
  BeamLabEU/phoenix_kit#1105): the trail stops at the list (`page_crumbs:
  [Endpoints]`, no record crumb), the tab reads "Edit <name>" (`page_title`)
  and the header shows the name alone (`page_heading`), "Untitled" when the
  name is blank. Core's `PhoenixKitWeb.PageHeading.assign_edit/3` assigns
  both, in core's own catalogue (so in every language core ships, `pl` and
  `uk` included); no `path:` is passed, since the edit page is the record's
  only page. Core's admin `on_mount` clears `page_heading` (and
  `page_heading_path`) on every `handle_params/3` after the first, so the
  page assigns it where the record is loaded and again on a patch that keeps
  the record (`keep_edit_heading/1` in both forms); `Test.Hooks` mirrors
  that reset. New-record pages set no heading.
- **Gettext backend** is this module's own `PhoenixKitAI.Gettext`
  (`otp_app: :phoenix_kit_ai`), catalogues in this repo's `priv/gettext/`
  (`en`, `de`, `es`, `et`, `fr`, `it`, `ru`, `uk`, `zh` — the languages core
  ships, less `pl`) — not core's. After adding a string run
  `mix gettext.extract && mix gettext.merge priv/gettext`, then fill every
  non-English `msgstr` by hand, in the terms of
  `dev_docs/guides/translation-glossary.md` and the register core's own
  catalogue uses for the language (et: singular imperative, "sina"; ru: «вы»,
  the infinitive on buttons; uk: «ви», the infinitive on buttons; de: "Sie"; es: "usted"; fr: "vous"; it: "tu";
  zh: 您; busy labels are nouns), and leave no `fuzzy` entry behind — gettext
  ignores it. `test/phoenix_kit_ai/gettext_catalogues_test.exs` fails on an
  untranslated, fuzzy or placeholder-losing entry in any language; a new
  language is `mix gettext.merge priv/gettext --locale xx`, all of it
  translated, and its code in that test's `@shipped`. `mix gettext.merge` deletes any `.po` entry
  missing from a freshly extracted `.pot`, so a string can never be hand-typed
  into a `.po` alone. Labels declared as plain string literals in
  `admin_tabs/0` and `permission_metadata/0` are invisible to the extractor and
  are anchored by `PhoenixKitAI.translatable_labels/0` via `dgettext_noop/2`;
  adding a tab or renaming a label means adding the msgid there too. `priv`
  must stay in the package `files:` or every Hex install renders raw msgids.
  Core's `guides/per-module-i18n.md` has the full setup.
- **JS hooks** ship in the prebuilt bundle `priv/static/assets/phoenix_kit_ai.js`
  under the namespaced global `PhoenixKitAIHooks`, declared by `js_sources/0`
  and folded into `window.PhoenixKitHooks` by the `:phoenix_kit_js_sources`
  compiler. That fold is last-write-wins across every module's bundle and
  core's own hooks, so a new hook's name carries the `PhoenixKitAI` prefix
  (`PhoenixKitAIModelGridSearch`, not `ModelGridSearch`). Prefer an existing
  core hook (`ResetSelect`, `CopyToClipboard`) before writing one. Never
  register a hook from an inline `<script>`: morphdom does not execute inserted
  script tags, so an inline hook vanishes on LiveView navigation.
- **Tailwind** classes are kept by `css_sources/0` returning
  `[:phoenix_kit_ai]`, which makes the installer add the right `@source`
  directive; without it module-specific classes get purged.
- **`enabled?/0`** must return `false` on any failure — it `rescue`s **and**
  `catch`es `:exit`, because a shutting-down connection pool exits rather than
  raising.
- **Activity logging** goes through the `log_failed_*_mutation/3` pipe-step
  helpers so failures are logged as well as successes, with PII-safe
  `error_keys` metadata instead of raw values. `PhoenixKitAI.Translation` also
  writes one `core.ai_translation.requested` entry per dispatched translation,
  giving a unified audit trail of AI spend across every consuming module.
- **Request-content PII gate**: message bodies, response content, captured
  reasoning and a provider's words about a failed call (they can echo the
  request) are all persisted only when `capture_request_content?/0` is true;
  otherwise the row records `content_redacted: true` and keeps tokens, latency,
  model and cost. Any new field carrying user text must sit behind the same
  gate. A call's `capture_request_content: false` may switch it off for that
  call; `true` on a call never overrides a global `false`. `speak/3` and
  `embed/3` ignore the per-call option (`transcribe/3` honours it). A failure
  row's `metadata.error_reason` is the whole reason only under the gate or
  when it holds no text (`{:connection_error, :nxdomain}`, `{:api_error,
  503}`); otherwise its tag (`:content_policy`) — every failure writer goes
  through the one `error_reason/2`.
- **No credential or user content in a process message, a broadcast or a
  log line.** A LiveView message names a connection or endpoint by uuid and
  the handler resolves the key; the change topics broadcast `{event, uuid}`;
  a catch-all `handle_info/2` logs `PhoenixKitAI.Web.MessageShape.describe/1`,
  never `inspect(msg)`; a task's exit in `handle_async/3` is logged through
  `MessageShape.describe_exit/1` (exception module and place, never its
  message or arguments); a translation failure is logged and broadcast as
  `TranslateWorker.classify_reason/1`'s pair, never the raw reason. An HTTP
  client error that is not a transport error (`Req.HTTPError`, a Mint error)
  leaves `Completion` and `Providers.HTTP` as its kind only,
  `{:http_error, module, tag}` (`HTTP.error_tag/1`): an invalid header value
  carries the bearer token, a decode error the whole answer. The one
  exception is `Dictate`'s `{:dictated, id, text}`: the words are what the page
  asked for, and the message never leaves the LiveView's own process.
- **Money** is US dollars as a `Decimal` everywhere (`PhoenixKitAI.Money`).
- **Numbers on a page** go through core's
  `PhoenixKit.Utils.Number.format(n, locale: :current)` (round a float first
  with `Float.round/2`): `128,000` / `2.5` in English, `128 000` (no-break
  space) / `2,5` in Estonian and Russian, where `128,000` reads as 128. A count that
  picks a word's form is `ngettext`, never `gettext` with `%{n}`; after an
  abbreviated total ("1.5K tokens") the form is the plural of many
  (`Web.Endpoints.plural_count/1`). Dollar amounts on a page
  or in a notification go through `PhoenixKitAI.Money.format/2`
  (`$1,234.50`, `1 234,50 $`; `BeamLabCountries.Formats` with the page's
  locale, not core's `Number.format_money/3`): `Request.format_cost/1`,
  `Web.Lab.money/1`, `GuardEvents.format_amount/2`. A form field, a setting and
  a log line keep the plain decimal string (`GuardEvents.format_usd/1`).
- **Error returns** are atoms or `{atom, detail}` tuples, rendered through
  `PhoenixKitAI.Errors.message/1`.
- No soft-delete sentinel: endpoints and prompts are hard-deleted.

### Landmines

- **A hook that filters or stamps must reapply itself on every patch.** Two
  in this bundle used to resolve once at `mounted()` and never again.
  `PhoenixKitAIModelGridSearch` keeps its filter in inline `style.display` on
  the CARDS, so cards arriving from a discovery round-trip render visible
  under a query still typed in the box, and morphdom resets the style on any
  card it re-renders — and because the hook is on the INPUT, a patch to the
  grid alone never calls its `updated()`. It watches the grid with a
  `MutationObserver` (childList only, so its own style writes cannot
  re-trigger it) and reapplies from `updated()` too.
  `PhoenixKitAIManualModelInput` re-resolves its sibling submit button on
  every patch instead of caching it: a patch can replace the button while
  leaving the input in place, and a cached reference then stamps
  `phx-value-model` onto a detached node.

- No template here carries an inline `<script>`, and none may: morphdom never
  runs a script tag it inserts, so a hook registered that way works on a hard
  page load and silently does nothing after a `live_redirect` (the console
  reads `unknown hook found for "…"`). Every hook lives in
  `priv/static/assets/phoenix_kit_ai.js` — `PhoenixKitAIManualModelInput` and
  `PhoenixKitAIModelGridSearch` for the endpoint form, `PhoenixKitAIScrollIntoView`
  (no page uses it since the chat card left the Playground; kept for its shape), `PhoenixKitAIDictate` on
  `Dictate`'s root when it has an `into`, `PhoenixKitAISpeak` (a chat reply read by the browser's `speechSynthesis`: the button names the words' element in `data-speak-from`; one reply at a time; hidden where the browser has none), `PhoenixKitAIImageMarkup` (the Lab's "Mark up": boxes, arrows and a pen on an attached image, the image in as a data URL, the marked copy back as one in `markup_save`; stored beside the original by `Files.store_bytes/4`, named "… (marked)", `marked_from` the original's file uuid, and sent in its place), `PhoenixKitAILiveTalk` for the live call (`Web.LiveTalk`: Start and End clicks, the microphone at the context's own rate resampled to 24 kHz 16-bit PCM and pushed as `audio` pieces of ~100 ms, the agent's `talk-audio` pieces played back to back, `talk-interrupt` stopping them; `ScriptProcessorNode`, so no worklet file a strict CSP would have to allow). The scroll hook is the shape to copy for a page-level
  listener: the cards dispatch `phx:scroll-into-view` on themselves via
  `phx-mounted` and it bubbles to the container hook, which binds in
  `mounted()` and unbinds in `destroyed()`. A `document.addEventListener` in
  `mounted()` would instead leak one live handler per navigation.
- Money is US dollars as a `Decimal`, stored as it is: a call's `cost`
  (core's V223, `numeric(28,18)`), the spend caps, task limits and their declared
  defaults, prices per 1M tokens. Never scale it into integers, and never write
  it into a JSON map as a number (it reads back as a float): `Money.to_json/1`.
  An integer where an amount is expected is refused (`Money.amount/1`) — the
  released versions stored integer millionths of a dollar, and reading one as
  dollars loosens a cap a million times. A float is refused too. This module
  needs core's V223 and its own V4: until both have run every call is refused
  with `:money_migration_required`, `{:budget_unmigrated, scope}` or
  `{:task_limit_unmigrated, task}`.
- A chat or embedding row's cost comes from `PhoenixKitAI.CallCost`, the
  first source with a price: the provider's `usage.cost` > the operator's
  catalogue price (OpenRouter `pricing`) > the endpoint's manual price
  (`provider_settings["pricing"]`, dollars per 1M tokens as decimal strings) > Anthropic's
  built-in rates (`AnthropicPricing`, from BeamLabEU/phoenix_kit_ai#47,
  overridable by `config :phoenix_kit_ai, :anthropic_prices`). The row's
  `metadata.cost_source` says which (`provider` / `catalogue` / `manual` /
  `table`). The answer's model is priced; with no price anywhere, the
  endpoint's model. The table never becomes a catalogue price
  (`Capabilities.prompt_price`), so a manual price corrects it.
  `PhoenixKitAI.reports_cost?/1` says whether any source prices an
  endpoint's model (`TaskLimits.money_counted?/2` reads it). Chat,
  embeddings and the vision verbs (`describe_image` / `extract_text` /
  `compare_images`, model: the answer's, else the call's `model:`, else the
  endpoint's) are priced by `CallCost`; a call without tokens gets no cost.
  Making or editing images (`generate_image` / `edit_image` /
  `process_image`) is priced per image or per call, so it keeps only the
  provider's own cost — no manual or table price. A manual price
  names its model (dropped when the model changes), has both halves, at most
  $10 000 per 1M tokens, and setting, changing or removing it needs
  `ai.manage` (the `:scope` option; an Owner always).
- `user_uuid:` on a verb must be a PhoenixKit user uuid. The usage row has a
  foreign key on it, so an anonymous or external id cannot be stored there:
  the row is written without it (`user_uuid` nil, the submitted id kept in
  `metadata["unresolved_refs"]` and as the row's `subject_key`; a warning
  logged for a uuid of no user) and counts toward the endpoint and global
  caps. The same applies to an `endpoint_uuid` or `prompt_uuid` that names no
  row (without the subject). Who asks when it is not a user is
  `subject_key:` (any string, the row's `subject_key`, chain V7): with no
  user it selects the per-user spend caps (`Budget`), so visitors are capped
  one by one. A user's call that also names a subject is checked against
  the user's caps, yet its row counts toward the subject's too (a tenant's
  cap sees its users' spend; their own calls are not held to it). A `user_uuid:` that is not a user, on its own, still selects
  no per-user cap (unchanged) unless `config :phoenix_kit_ai,
  unknown_user_as_subject: true`, and task limits know users only: their
  `:user` scope ignores `subject_key:`.
- A usage row is written whatever the call carried: a label longer than its
  column (`model` 150, `endpoint_name` 100, `prompt_name` 255) is cut, and NUL
  characters are dropped from every string (`Request.changeset/2`; PostgreSQL
  refuses them in text and jsonb). A database error while writing a row
  synchronously is logged by its class and code (`log_usage/1`), never
  raised into the caller of a paid call; the answer then names no row.
- Spend caps (`ai_daily_cap*` over the trailing 24 hours, `ai_monthly_cap` over
  the site time zone's calendar month, scope `:global_month`) read the usage
  table plus the node's calls in flight at their expected cost
  (`Reservations`), and calls held to the same cap are admitted one at a
  time, so callers overshoot only by what an estimate falls short, by the
  calls of other nodes, and on the monthly sum by up to 30 s of calls (it is
  cached, for 2 s only from 90% of the cap up),
  and a database error fails open (logged once per outage per scope per node;
  the monthly cap then uses the last good sum, and says so again every 10
  minutes once that sum is that old). A read that failed neither sets nor
  clears a scope's warn flag, so an outage does not warn again for a crossing
  already warned about; the monthly flag is the month's own. The check and its
  refusal event take one clock (`Budget.check/3`'s `now`), so a refusal just
  before midnight cannot use up next month's one notice. Of the callers that
  find the month's sum expired one scans (an atomic lease), and a slow scan
  never replaces a newer sum. Treat a cap as a brake on a
  runaway day, not as a hard invoice ceiling.
- The journal is no longer forever for its readers once a period is set.
  A total "for all time" (`get_usage_stats/1`, the Endpoints and Usage
  tabs) covers only what is kept — the tabs say "for the retained period,
  since <date>" — and the 30-day windows (model recommendations and
  `Recommendations.worked/2`, token medians, flags of the last 30 days, the
  30-day totals) see less under a period shorter than 30 days. Anything
  that needs older history copies it out first. Only the floor is
  promised: the current month, from local midnight two days before its
  first day (and the last 24 hours of content).
- Guard events changed behaviour: they used to be deleted after a fixed
  180 days by `GuardEventsPruneWorker`; now they are kept forever unless
  `guard_events` gets a period, so an install that relied on the old
  pruning sets one.
- What clearing the content leaves of personal data: the `error_message`
  column (`Errors.message/1` plus the provider's answer, cut and masked;
  a `{:content_policy, text}` refusal is the provider's text, which can
  paraphrase the request) goes only with the row, by the `requests` period,
  as do `metadata.unresolved_refs` (an id passed as `user_uuid:` that is no
  user) and the `metadata.provider_error.message` of rows written before those
  words moved to `provider_error_message`;
  the reasons and lift notes of blocks (`phoenix_kit_ai_guard_blocks`) are
  written by people and no period covers them. A row's `subject_key` (a
  caller's own id for a visitor — pass an opaque or hashed one, never an
  e-mail) goes with the row; the subject in a budget `limit_reached` event's
  ref goes with the event, by the `guard_events` period. Reviews
  (`phoenix_kit_ai_reviews`: the AI result in `payload` and
  `metadata.proposed_payload`, which can echo user text) are under no gate
  and no period, and every `ai` holder sees a preview of them on AI →
  Reviews: a host removes decided ones itself.
- Deleting and clearing do not shrink the table files: the space is reused
  after autovacuum. A large first run writes a burst of WAL (replicas,
  backups, disk). Nothing here runs `VACUUM`.
- A new `metadata` key carrying user text — anything written under the
  `capture_request_content?` gate — must be added to
  `Retention.content_keys/0`, or the content step leaves it behind for good.
  `test/phoenix_kit_ai/retention_content_keys_test.exs` writes each kind of
  row with capture on and off and fails on a gated key missing from the
  list.
- `test/phoenix_kit_ai/retention_client_timeout_test.exs` commits the
  `ai_journal_retention` row to the test database from connections outside
  the sandbox (to hold it under `FOR UPDATE`, and a save on its own repo
  instance), and removes the row and its committed `setting.changed`
  Activity entries itself, before each test and in `on_exit`. A run killed
  midway leaves them behind for every later run of this module and of any
  module sharing the database (`PGDATABASE`) until the test runs again.
- `PhoenixKitAI.Limiter` counts per node: in a cluster each node has its own slots,
  so a provider sees up to `limit × nodes` concurrent calls. The slot covers the whole
  call including retries; a retried 429 keeps its slot while it backs off, on purpose.
- With `request_log_mode: :async`, spend caps read rows that may not be written yet
  (a few ms behind), and rows still queued when the node is killed are lost. Leave it
  `:sync` where a cap must hold tightly. The Playground, which reads the call's row for
  its cost chip, waits for the queue once, up to 2 s, when the row is not there yet.
- `PhoenixKitAI.Cache` drops credentials on core's *system* integrations topic only; a
  personal connection's change is seen within `credential_cache_ttl`.
- The request cache is ETS on one node: it empties on restart, is shared
  across users (scope a caller `key:` yourself), and without the module's
  supervisor tree every lookup is a silent miss. Never use it as the store
  for "write once, keep forever".
  "Has this page changed since the last crawl" is `PhoenixKitAI.ContentHashes`
  (a table, keyed on a hash of the extracted text, not on the request):
  `check/3` only reads, `record/4` writes — record after the processing
  succeeded, or a failed page counts as done. A map's hash is over an
  encoding of the module's own (length-prefixed, type-tagged), never
  `term_to_binary`, whose bytes may change between OTP releases; a test pins
  one hash literal — changing it re-marks every stored source as changed.
- Clearing a field in the endpoint form must write `""`, not `nil`. The
  template's `@form.params[...] || @endpoint...` fallback treats `nil` as "no
  intent" and the old value reappears; `""` is truthy and wins.
- Do not combine `PGDATABASE=<shared db>` with `PHOENIX_KIT_PATH=../phoenix_kit`.
  `test_helper.exs` would then run the *local* core's migration chain against
  the shared database, moving the schema for every other module pointed at it.
- A `gettext(...)` call written *above* the `use Gettext, backend:
  PhoenixKitAI.Gettext` line in the same file binds to whichever backend was in
  scope at that point — core's. The symptom is silent: a msgid that also exists
  in core returns core's translation, one that does not returns raw English.

## Architecture

PhoenixKit scans `.beam` files at startup and auto-discovers modules with zero
host configuration: `use PhoenixKit.Module` persists a beam marker,
`ModuleDiscovery` scans the deps of `:phoenix_kit`, and routes are compiled into
the host router via `phoenix_kit_routes()`. API keys live centrally in
`PhoenixKit.Integrations`; each endpoint pins exactly one connection by
`integration_uuid`. `required_integrations/0` returns `["openrouter"]` —
Mistral, DeepSeek, OpenAI and xAI also work but are not required.

```
lib/phoenix_kit_ai.ex            PhoenixKitAI — Module behaviour + the whole public context
lib/phoenix_kit_ai/
  endpoint.ex prompt.ex request.ex   Ecto schemas
  completion.ex                  provider-agnostic HTTP client (chat, embeddings, TTS, /audio/transcriptions) — per-call timeout, retries with backoff; image verbs delegate to adapters
  transcription.ex               PhoenixKitAI.Transcription — speech to text: audio read and named, the path (chat `input_audio` or /audio/transcriptions), prompt, schema
  message_parts.ex               PhoenixKitAI.MessageParts — chat messages as a usage row stores them: media bytes replaced by their size
  limiter.ex                     PhoenixKitAI.Limiter — per-key concurrency slots + FIFO waiting line around provider calls
  reservations.ex                PhoenixKitAI.Reservations — what calls in flight are expected to cost, counted by the caps and task limits; the per-person admission lock
  call_policy.ex                 PhoenixKitAI.CallPolicy — the host's own check before a call that spends (`:call_policy`)
  cache.ex                       PhoenixKitAI.Cache — short-lived endpoint + credential lookup cache, dropped on change broadcasts
  temp_file.ex                   PhoenixKitAI.TempFile — a temporary file for bytes a tool reads from a path: random name, created exclusively, 0600, a failed write is `{:storage_write, reason}`
  request_log.ex                 PhoenixKitAI.RequestLog — writes usage rows off the caller (request_log_mode: :async)
  provider.ex                    PhoenixKitAI.Provider behaviour + adapter resolution by provider key
  providers/                     adapters: openrouter (unified /images), xai, openai (multipart), openai_compatible (chat parts), http (shared Req door), elevenlabs (speech);
                                 bedrock_converse.ex — chat on Amazon Bedrock's Converse API (Claude), request and answer translated from and into the chat shape
  images.ex images/              generic image layer: operations → prompt, option fitting, describe/compare, model-capability cache;
                                 images/regions.ex — schemas, prompts and parsing of located answers (regions, text boxes, statements)
  box.ex                         PhoenixKitAI.Box — the one box type ([x0, y0, x1, y1] fractions, top-left) and each model's box format
  vision_batch.ex                PhoenixKitAI.VisionBatch — one vision verb over many items, per-item status, budget and fatal stop
  runs.ex                        PhoenixKitAI.Runs — a run's totals from the journal (`run:` / `step:` tags), its ceiling (`run_budget:`)
  content_hashes.ex content_hash.ex   PhoenixKitAI.ContentHashes — "has this content changed": a stored hash per (namespace, source key)
  reviews.ex review.ex review_handler.ex   PhoenixKitAI.Reviews — the review envelope: pending → confirmed / rejected once, the app's on_decide in the transaction
  fetch.ex fetch/                PhoenixKitAI.Fetch — optional page fetching for crawl-style input: robots.txt (fetch/robots.ex), per-host pace and robots cache
                                 (fetch/host_state.ex, in children/0), retries, a size bound, main-content extraction to clean text (fetch/extract.ex)
  openrouter_client.ex           generic across providers despite the name
  embedding_conventions.ex       PhoenixKitAI.EmbeddingConventions — per-model-family query/document conventions (`input_type`, prefixes, instructions), batch limits
  capabilities.ex                what a model can do (catalogue + declared), ETS cache process
  task_spec.ex tasks.ex          AI task declarations (`ai_tasks/0`), the registry, fitness for a task
  recommendations.ex             models for a task grouped by capability (verified / possible / experimental) + models that worked (journal, 30 days)
  guard.ex                       the call-time check: needs of a call, fitness, require_parameters; ai.manage; admit/4; off-purpose reports, self_flag?, anomaly rules
  guard_blocks.ex guard_block.ex   blocks of a person in a task's block group: rights, the per-node cache; the V3 schema
  task_limits.ex                 task limits: calendar windows, limits in force, counting from the journal, forgiving
  guard_events.ex guard_watch.ex   guard events, dedupe, watchers, notifications; the model_unfit watch process
  oban_query.ex                  PhoenixKitAI.ObanQuery — reads of Oban's table, in the schema the host's Oban runs in
  retention.ex                   PhoenixKitAI.Retention — journal retention: periods, boundaries and the floor, preview, foreign-key check, chunked cleanup, last-run stamp; the policy block (who, defaults, limits)
  journal_prune_worker.ex        the nightly and manual cleanup job (Oban, `default` queue, unique)
  guard_events_prune_worker.ex   shim of the old 180-day prune: only queues JournalPruneWorker
  migrations.ex model_capability.ex   the module's own migration chain; capability snapshot schema
  task_setting.ex task_user_limit.ex guard_event.ex   schemas of the chain's V2 tables
  errors.ex                      error atom -> gettext string
  ai_model.ex routes.ex          model struct; admin sub-routes
  gettext.ex                     PhoenixKitAI.Gettext backend
  tts_pricing.ex                 hand-maintained TTS rate table
  realtime/session.ex            one xAI streaming text-to-speech WebSocket (`connect_tts`); no page uses it since the Voice tab left
  realtime/talk.ex               one live voice call with xAI's voice agent (`connect_realtime`) per `Web.LiveTalk`
  translat*.ex translate_worker.ex   generic AI-translation pipeline
  components/ai_translate*       reusable translate button/glue components
  web/                           admin LiveViews: Endpoints, EndpointForm, Prompts, PromptForm, Lab (the frame), Experiments (One-shot), LabChat, LabLive, LiveTalk, Tasks;
                                 journal_retention.ex + components/journal_retention_card.ex (the Usage tab's retention card); access.ex (rights now, per event);
                                 components/message_content.ex (a stored message's content parts on the request details);
                                 components/dictate.ex (speech into a page: core's recorder, then `transcribe/3`)
```

Notes on the less obvious modules:

- `completion.ex` builds `<base_url>/chat/completions` and friends; a missing
  `base_url` falls back to `Endpoint.default_base_url(provider)` and raises
  `ArgumentError` rather than misrouting the request. `extract_content/1` and
  `extract_reasoning/1` normalise the `reasoning` / `reasoning_content` /
  `thinking` variants.
- `openrouter_client.ex` handles API-key validation, model and voice discovery
  (`fetch_models_grouped/2` takes `:base_url` and `:fallback_provider` for
  slash-less model ids like Mistral's and DeepSeek's) and the three-tier
  credential resolution. `/models` gets a 15s timeout; chat gets 120s in
  `Completion`.
- `realtime/session.ex` and `realtime/talk.ex` are `GenServer`s under the `DynamicSupervisor`
  contributed by `children/0`, `restart: :temporary`. The WebSocket links to the
  session, not the LiveView, so a socket crash only kills the session; the
  reverse direction is handled by monitoring the LiveView pid, because
  LiveView's `terminate/2` is not reliably called.
- `translation.ex` is the single orchestration layer every consuming module
  wraps in its own worker: prompt rendering with `{{SourceLanguage}}` /
  `{{TargetLanguage}}` / `{{SourceFields}}` / `{{Glossary}}` / arbitrary
  field variables (those four names are reserved — a resource field named
  exactly `"Glossary"` would be overwritten), a parser for the
  `---FIELD_NAME---` response shape, and error normalisation so every failure
  path returns `{:error, atom_or_tuple}`. Adapters are duck-typed through
  `ai_translatables/0` discovery.

### Data model

| Table | Schema | Notes |
|---|---|---|
| `phoenix_kit_ai_endpoints` | `PhoenixKitAI.Endpoint` | (module chain V5, adopted from core) provider credentials, model, generation params, `provider_settings` |
| `phoenix_kit_ai_prompts` | `PhoenixKitAI.Prompt` | `{{Variable}}` templates |
| `phoenix_kit_ai_requests` | `PhoenixKitAI.Request` | per-request usage log |
| `phoenix_kit_ai_model_capabilities` | `PhoenixKitAI.ModelCapability` | capability snapshot of the endpoints' models (module chain) |
| `phoenix_kit_ai_task_settings` | `PhoenixKitAI.TaskSetting` | a task's limits, warn percent (module chain V2) |
| `phoenix_kit_ai_task_user_limits` | `PhoenixKitAI.TaskUserLimit` | a user's personal limits in a task (module chain V2) |
| `phoenix_kit_ai_guard_events` | `PhoenixKitAI.GuardEvent` | what the guard noticed; `dedupe_key` unique where set (module chain V2) |
| `phoenix_kit_ai_guard_blocks` | `PhoenixKitAI.GuardBlock` | a person blocked from a block group until lifted; one active per group and person (module chain V3) |
| `phoenix_kit_ai_reviews` | `PhoenixKitAI.Review` | AI results waiting for a person: `pending` → `confirmed` / `rejected`, decided once (module chain V7; `PhoenixKitAI.Reviews`) |
| `phoenix_kit_ai_experiments` | `PhoenixKitAI.Experiments.Experiment` | a Playground experiment: input, attachments (Storage file uuids), targets, label, note, star, `parent_uuid` of the one it was edited from (module chain V8) |
| `phoenix_kit_ai_experiment_results` | `PhoenixKitAI.Experiments.Result` | one model's answer in an experiment: `pending` / `running` / `ok` / `error` / `skipped`, output, output JSON, cost, latency, the usage row (module chain V8) |
| `phoenix_kit_ai_content_hashes` | `PhoenixKitAI.ContentHash` | what a source (`namespace`, `source_key`) held when last recorded: its content hash, `changed_at` / `checked_at` (module chain V7; `PhoenixKitAI.ContentHashes`) |

### PubSub topics

| Topic | Subscribe helper |
|---|---|
| `phoenix_kit:ai:endpoints` | `subscribe_endpoints/0` |
| `phoenix_kit:ai:prompts` | `subscribe_prompts/0` |
| `phoenix_kit:ai:requests` | `subscribe_requests/0` |
| `phoenix_kit:ai:capabilities` | `Capabilities.subscribe/0` |
| `phoenix_kit:ai:guard` | `TaskLimits.topic/0` (`GuardWatch` subscribes) |
| `phoenix_kit:ai:reviews` | `Reviews.subscribe/0` |
| `phoenix_kit:ai:experiments` (and `…:<uuid>`) | `Experiments.subscribe/0,1` |

Every message is `{event, uuid}`; a subscriber that needs the record reads
it by uuid. The capabilities topic carries
`{:capabilities_refreshed, base_urls}` after a catalogue refresh that changed
the cache, with the base URLs that changed. The guard topic carries
`{:task_limits_changed, task_key}` after a change of a task's limits, so
every node drops its cached limits of the task, and
`{:guard_blocks_changed, block_group}` after a block or a lift, so every
node drops its copy of the active blocks.

### Settings & permissions

Settings: `ai_enabled` (boolean, default `false`) is the module toggle;
`ai_legacy_api_key_migration_completed_at` is the idempotency marker for
`migrate_legacy/0`; `ai_translation_sweep_last_run_<sweep_key>` holds each
translation sweep's last outcome, written by `PhoenixKitAI.TranslationSweep`.
Spend caps (`PhoenixKitAI.Budget`): `ai_daily_cap`,
`ai_daily_cap_per_endpoint`, `ai_daily_cap_per_user` — dollar strings per
trailing 24 hours — and `ai_monthly_cap` (the whole site per calendar month of
the `time_zone` setting, scope `:global_month`, its sum cached 30 s, 2 s
from 90% of the cap up), `0` = no cap (the released `ai_daily_budget*` keys held
millionths; V4 copies them over and a scope with only its old key refuses
calls) — plus `ai_daily_calls_per_user` (a count of
successful calls per user, scope `:user_calls`), and `ai_budget_warn_percent` (default 80),
read through the settings cache. Every provider-calling verb (not the
realtime voice session) checks them first and returns
`{:error, {:budget_exceeded, scope}}` once one is reached, cached answers
included; only a `process_image/4` dry run skips the check (no other verb
honours `dry_run:`). A refused call is written as a usage row (see
"Feature notes").

The call-time guard: `ai_guard_verified_models_only` (boolean, default
`false`, switched on AI → Tasks) refuses a call whose model's capability
for a requirement is unknown instead of letting it through; while it is on,
a new or changed capability declaration on an endpoint needs `ai.manage`
(`create_endpoint/2` / `update_endpoint/3` take `scope:`).
`ai_guard_watchers` (JSON text of a list of user uuids, ≤ 1000 characters;
empty = every Owner) is who gets the guard's `"ai_guard"` notifications.

AI translation: `ai_translation_endpoint_uuid` / `ai_translation_prompt_uuid`
pick the shared endpoint and prompt; `ai_translation_glossary_<target_lang>`
(exact string match, no `de-DE` → `de` fallback) overrides — never appends
to — the shared `ai_translation_glossary`. Plain text passed verbatim into
the prompt's `{{Glossary}}` slot, uncapped. A blank value cannot be stored,
so `Settings.delete_setting/1` is how a language falls back to the shared
key; `translate_fields/6`'s `glossary:` option overrides both (`nil` = none).

Journal retention (`PhoenixKitAI.Retention`): `ai_journal_retention` is
one JSON document, `{"content": P, "requests": P, "guard_events": P,
"changed_at": {"content": ISO, …}}`, each `P` either `"forever"` or
`{"n": N, "unit": "day" | "month" | "year"}` (N 1..36 500 days, 1..1 200
months, 1..100 years). No setting means every kind forever, the default;
a save writes the kinds it did not change out as they are (a missing one
as `"forever"`). Read without the settings cache; a database error, a
value of the wrong form or out of range, or a finite period without its
`changed_at` reads as `"forever"` with a log warning (the last also lands
in `settings/0`'s `unconfirmed`, its stored period in `unconfirmed_periods`;
the card's form shows that period, and saving it as shown applies it,
through the preview of a first finite period).
`put_settings/3` writes it through core's
`update_json_setting_with_module/4` with `actor_uuid:` and
`source: "settings"`, so core's own `setting.changed` entry is the audit
of a change; `changed_at` is set by the server, for the changed kinds
only. `ai_journal_retention_last_run` is the runs' stamp, written with
`history: false` (no settings history; the manual run's person is inside
the JSON): `scheduled` and `manual` entries (`at`, `status` `ok` /
`failed` / `skipped`, `error` — a class, never a message — `counts` of
`content` / `requests` / `guard_events` / `guard_reasons`, `more_left`,
`content_batch`, `failure_logged_at`, `actor_uuid` on a manual one), plus
`content_done_before` (content below it is already cleared; only moves
forward), `content_resume` (`{"lower", "upper"}`, an interval above that
point already cleared, skipped by the next content step) and
`rows_deleted_before` (the earliest boundary below which any run deleted
journal rows; never cleared, so the "retained since" notes stay after a
run that deletes nothing).

Permissions: the module permission `"ai"` from `permission_metadata/0`,
checked with `Scope.has_module_access?/2`, and four sub-permissions.
`"ai.view_usage"`: the Usage tab (every request with its prompt and
response). `"ai.manage_endpoints"`: creating, editing, enabling,
reordering and deleting endpoints — the base key still lists them, and the
recommendations panel's create link needs this key. Both are checked by
`Web.Access.can?/2` (an Owner always) at mount or patch and again in every
event that reads or writes what they gate: the tabs declare `path:`, so
core's route gate admits any `ai` holder and the tab `permission:` only
hides the sidebar entry. Core keeps a viewer on the page when only a
sub-key is revoked, so `Web.Endpoints` implements core's
`phoenix_kit_scope_changed/1` to recompute both gates and leave the Usage
tab (dropping loaded requests) the moment `ai.view_usage` is lost; any new
page with a sub-key gate needs the same callback. `migrate_legacy/0` grants each once to every role
that held `ai` (flags `ai_view_usage_backfilled`,
`ai_manage_endpoints_backfilled`, set only after every grant succeeded; the
roles' keys are read with the module's own query, which raises, because
core's `get_permissions_for_role/1` reads a failed lookup as "no keys").
The endpoint form leaves on a lost `ai.manage_endpoints`; the Tasks page
reloads private reasons and clears editors on a scope change; the Usage
card refreshes its retention rights and drops previews when `ai.manage`
is lost. Regaining a permission never restores a discarded confirmation.
`"ai.review"`: confirming or rejecting AI results on AI → Reviews
(`Guard.may_review?/1`; `ai.manage` and Owners may too; seeing the list
stays on the base key).
`"ai.manage"`: changing the task guard (limits, personal limits, forgiving,
watchers, "only verified models", declaring capabilities while that is on,
a task's self-flag mode, blocking and lifting), seeing the reasons of a private task's flags and
blocks, and the journal's retention — the periods of all three kinds, their
preview and a cleanup by hand (`Retention.may_set?/2` / `may_run?/2`, the
policy kept in one block at the top of `Retention`; `owner_only_kinds/0`
is empty). Seeing the periods and the runs' outcome on the Usage tab
needs `ai.view_usage` as well as the base `ai` permission.
An Owner always may (`Guard.may_manage?/1`); core grants a new
sub-permission to Admin once while Admin holds `ai`. Every context function
that changes the guard or the retention takes the actor's scope and checks
it; the Tasks page and the Usage page's retention card check again per
event, against the socket's scope and the scope as it is now
(`PhoenixKitAI.Web.Access`: the session's, through core's `SessionRef`). The card's acting events
go through `Access.manage_scope/1`, which hands back the scope it checked
so the context function gets that same, current scope.

### Application env

| Key | Default | Purpose |
|-----|---------|---------|
| `:capture_request_content` | `true` | Persist message/response content in request `metadata`; `false` writes `content_redacted: true` instead (tokens/latency/cost still recorded). A call may only narrow it: `capture_request_content: false` on `complete/3` / the image verbs redacts that call; `true` does not override a global `false` |
| `:capture_request_memory` | `false` | Opt-in per-request `:memory` snapshot in metadata — debug only |
| `:allow_internal_endpoint_urls` | `false` | Bypass the SSRF guard on `Endpoint.base_url` (an internal address, a name resolving to one, `*.local` / `*.internal` are rejected; non-http(s) always is) — for self-hosted Ollama etc. |
| `:embedding_models` | `[]` | Extra embedding models appended to `OpenRouterClient.fetch_embedding_models/2`; non-list values are warned about and ignored, and entries without a string `"id"` are dropped with a warning |
| `:embedding_models_live` | `true` | `false` makes `OpenRouterClient.fetch_embedding_models/2` return the curated list without reading OpenRouter's `GET /embeddings/models` (config/test.exs does) |
| `:embedding_models_ttl` | `3_600` | Seconds the live embedding model list is kept |
| `:req_options` | `[]` | Extra `Req` opts appended to every HTTP call — tests use it for `Req.Test` plug stubs |
| `:realtime_module` | `Xai.Realtime` | Swappable realtime client; tests point it at a Mox mock of `Xai.RealtimeBehaviour` |
| `:experiment_files` | `PhoenixKitAI.Experiments.Files` | Where the Playground reads experiment attachments (`read/1`) and stores image answers (`store_bytes/4`); tests point it at a stand-in |
| `:realtime_price_per_minute` | `"0.08"` | Dollars per minute of a live voice call (xAI's price when written; a string or `Decimal`), for its usage rows |
| `:audio_recorder` | `PhoenixKitWeb.Components.Core.AudioRecorder` | The recorder `Dictate` and the Playground render; tests point it at a stand-in that delivers a clip on a click, since no browser records in them |
| `:provider_adapters` | `%{}` | Provider key → `PhoenixKitAI.Provider` module, merged over the built-in adapters (add a provider without touching this module) |
| `:image_operations` | `%{}` | Extra or replacement image operations for `PhoenixKitAI.Images.Operations` (string or atom keys) |
| `:max_image_bytes` | `25_000_000` | Largest image accepted as input or fetched as output by the image verbs |
| `:max_audio_bytes` | `25_000_000` | Largest recording `transcribe/3` accepts (OpenAI's limit); a call's `max_audio_bytes:` wins |
| `:translatables` | `[]` | `[{resource_type, adapter_module}]` a host app registers for the AI-translation pipeline without being a kit module; configured entries win over module-declared ones |
| `:request_cache` | `[]` | `ttl:` (seconds, default 86 400), `sweep:` (300), `max_entries:` (10 000), `max_value_bytes:` (8 000 000), `default:` (`true` caches every verb unless a call says `cache: false`); read per call by `PhoenixKitAI.RequestCache` |
| `:task_registry_retry_ms` | `60_000` | How long a task registry built while a module's `ai_tasks/0` failed is kept before the next access builds it again |
| `:task_providers` | `[]` | A host app's own modules whose `ai_tasks/0` declares AI tasks (see Feature notes) |
| `:task_registry_callback_timeout_ms` | `5_000` | How long the registry builder waits for one module's `ai_tasks/0`; a timeout counts as a failure |
| `:task_registry_build_timeout_ms` | `30_000` | How long a caller waits for the builder before answering from the last cached registry |
| `:retry` | `false` | Retries for chat / embeddings / TTS calls: `true` (defaults) or `[max_attempts: 3, base_delay: 1_000, max_delay: 30_000, retry_timeouts: false]`; a call's `retry:` wins. Retried: HTTP 408/429/500/502/503/504/520–524/529 (never a 429 about money — an exhausted balance or quota), OpenRouter's transient 402 (`:rate_limited`) and transport errors other than a timeout; `Retry-After` honoured up to `max_delay`. A setting that is not a positive integer (`nil`, `:infinity`) is its default, with a warning — `max_attempts: nil` used to retry for ever. A client error such as an invalid header is never retried. Off by default so callers with their own retry/snooze logic (`TranslateWorker`) are unaffected |
| `:timeout` | `120_000` | Receive/connect timeout (ms) for chat / embeddings / TTS calls; a call's `timeout:` wins |
| `:concurrency` | `%{}` | Concurrency limits per key, `%{"provider:openrouter" => 8, "endpoint:<name or uuid>" => 2}` — the most specific key wins; a call's `concurrency: [limit:, key:, wait:, notify:]` or `concurrency: false` overrides. See `PhoenixKitAI.Limiter` |
| `:concurrency_defaults` | `[]` | `wait:` (ms a call waits for a slot, default 30_000, or `:infinity`) and `max_waiting:` (line length before `:concurrency_queue_full`, default 1_000); any other value is the default, checked before the call takes its place in line |
| `:endpoint_cache_ttl` / `:credential_cache_ttl` | `300` | Seconds `PhoenixKitAI.Cache` keeps a resolved endpoint / integration credentials; `0` turns that cache off (config/test.exs does). Entries are also dropped on the endpoints broadcast / core's system integrations topic |
| `:request_log_mode` | `:sync` | `:async` writes usage rows from `PhoenixKitAI.RequestLog` instead of the calling process (same insert, broadcast, telemetry and sinks); `create_request/1` stays synchronous |
| `:request_log_max_queue` | `10_000` | Async backlog above which callers write synchronously again (no row is dropped) |
| `:budget_month_cache_ttl` | `30_000` | Milliseconds `PhoenixKitAI.Budget` reuses the month's spend sum (2 s at most from 90% of the cap up); `0` turns the cache off (config/test.exs does) |
| `:log_cache_hits` | `true` | `false` skips the zero-cost usage row of a cache hit (a call's `log_cache_hit:` wins); the hit telemetry event still fires |
| `:box_formats` | `%{}` | Model-id prefix → how that model writes a box (`:yx_1000`, `:xy_1000`, `:xy_fraction`, `:yx_fraction`), merged over the built-in table (`PhoenixKitAI.Box.format_for/2`; longest prefix wins; a call's `box_format:` wins over both). An unknown value is ignored with a warning |
| `:allow_internal_image_urls` | `false` | Lift the image-fetch host policy (loopback / link-local / RFC 1918 / `.local`, resolved addresses included) — tests and air-gapped installs only; separate from the endpoint base-URL switch |
| `:fetch` | `[]` | Defaults of `PhoenixKitAI.Fetch` (a call's options win): `user_agent:`, `robots:` (`true`), `robots_ttl:` (3 600 s), `robots_unreachable:` (`:deny`), `rate_limit_ms:` (1 000 per host), `max_crawl_delay_ms:` (30 000), `max_attempts:` (3), `base_delay_ms:` (500), `max_delay_ms:` (10 000), `timeout:` (15 000), `deadline:` (60 000 ms for the whole call, else `{:error, :deadline}`), `max_bytes:` (2 000 000), `max_redirects:` (5), `allow_internal:` (`false` — every address of the host must be public, and the connection is pinned to the checked address: `Fetch.Pinned`, Mint, no pool), `keep_html:`, `headers:`, `req_options:` (only with a `plug:`, i.e. `Req.Test` stubs). A value of the wrong kind (`max_bytes: nil`, a negative number, a non-boolean switch) is that option's default, with a warning naming the option. A `Retry-After` longer than `max_delay_ms:` or the time left is not waited for: the 429/503 is the result, and a 429/503 naming a wait holds the host's next slot on the node (an hour at most). Pace and the robots cache key the host lower-cased, without a trailing dot |
| `:unknown_user_as_subject` | `false` | `true`: a `user_uuid:` that names no PhoenixKit user (a visitor's own id, a uuid of no user) counts for the per-user spend caps as the subject its rows are written under (`Budget.unknown_user_as_subject?/0`); off, such a call selects no per-user cap unless it names a `subject_key:` |
| `:call_policy` | `nil` | A host module with `admit_ai_call/1` (`PhoenixKitAI.CallPolicy`): asked before every call that spends (after the task limits and caps, cache hits included) and by `check_spend/2` (live calls, every 15 s); `{:error, reason}` refuses with `{:policy_refused, reason}` and a refusal row. A host's prepaid credit or plan quota lives here |
| `:call_policy_on_error` | `:refuse` | A policy that raises, throws or answers something else refuses the call (`{:policy_refused, :policy_failed}`, logged); `:allow` lets it through |
| `:usage_sinks` | `[]` | Host modules with `handle_ai_usage/1`, given every journal row with its cost after the call (refusals left out), beside the kit modules that export it |
| `:unpriced_calls` | `:allow` | `:refuse`: a call on an endpoint no source prices (`TaskLimits.money_counted?/2` for the call's needs; for the call's own model, else the endpoint's; speech needs OpenRouter or a provider `TtsPricing` has a rate for) is refused with `{:unpriced_model, model}` instead of being logged at no cost. The Endpoints tab marks such endpoints "Cost not counted" |
| `:review_handlers` | `%{}` | Review kind → module implementing `PhoenixKitAI.ReviewHandler` (`on_decide/1`, optional `summary/1`), run when a review of the kind is decided |
| `:journal_prune` | `[]` | Options of the journal cleanup (`PhoenixKitAI.JournalPruneWorker` → `Retention.run/3`): `request_batch:` 1 000, `content_batch:` 500 (halved after a chunk's `statement_timeout`, down to `content_min_batch:` 50, which is capped at `content_batch`), `event_batch:` 1 000, `pause_ms:` 50 between chunks (at most 5 000; a longer one is 5 000, with a warning), `max_rows:` 1 000 000 per counter per run, `statement_timeout_ms:` 30 000 and `lock_timeout_ms:` 5 000 per chunk, `time_limits:` `%{requests: 600_000, content: 360_000, guard_reasons: 60_000, guard_events: 120_000}` (ms). An invalid value falls back to its default with a warning; time limits that would not fit in the job's 25-minute `timeout/1` — their sum plus, per counter, one `pause_ms` and one chunk and one probe at `statement_timeout_ms` + 5 s (a counter overruns its slice by at most that; the content step starts no later range once its slice is over), plus a minute — fall back to the defaults as a whole, and a `statement_timeout_ms` too long for even the default slices (32 500 − `pause_ms` / 2 or more; 32 475 at the default pause) is lowered, with a warning naming it, to the largest that fits (`Retention.run_options/1`; the run never budgets past `timeout/1`). `lock_timeout_ms` is not part of the budget: PostgreSQL's statement timeout bounds a lock wait too. `:now` and `:actor_uuid` are ignored (they are the job's own); a value that is not a keyword list is ignored with a warning. `preview_timeout_ms:` (60 000) is the statement and lock timeout of a preview's counts, read separately; past it the preview is `{:error, :preview_timeout}` |

### Providers

Provider data comes from the Integrations registry, so `Endpoint.valid_providers/0`,
`provider_options/0`, `default_base_url/1` and `provider_label/1` all read
registry entries. **Adding a provider is one registry entry in core**
(`capabilities: [:ai_completions]` plus `base_url`) and zero edits here,
provided the API exposes `<base_url>/chat/completions` and `/models`.

- The changeset deliberately does **not** `validate_inclusion(:provider, …)`:
  legacy rows hold UUIDs or `provider:name` strings, and the UI dropdown is the
  enforcement surface.
- Switching provider in the form clears the integration, model list and params,
  `provider_settings["voice"]` and `base_url` — with `""`, per the landmine
  above.
- **The connection picker** is the form's own `EndpointForm.connection_picker/1`
  (not core's `integration_picker`): each card is a toggle button with
  `aria-pressed` and a radio mark, its status badge ("Connected", …) apart
  from the selection, inside a labelled `role="group"`; >6 cards get core's
  `IntegrationPickerSearch` hook. **Auto-pick:** a provider's only *usable*
  connection (one with credentials, `Integrations.connected?/1`) is picked on
  a new endpoint's mount (after a recommendation's prefilled one) and when the
  provider changes — never on an edited endpoint's mount, and on a provider
  change only when nothing is stored or it is the stored connection. With
  several usable connections nothing is picked. An unpick is not undone while
  the provider stays. An orphaned `integration_uuid` renders a
  "deleted/missing" warning card; there is no silent rebinding on PubSub
  changes.
- OpenRouter's `/models` excludes embeddings; `OpenRouterClient.fetch_embedding_models/2`
  reads `GET /embeddings/models` (cached in `:persistent_term`, an hour; a
  failed fetch keeps the last list, else the curated one in source, for a
  minute). `config/test.exs` turns the request off (`embedding_models_live: false`). Mistral's `/v1/models` returns chat and
  embeddings together, and its `/audio/voices` feeds the TTS voice picker.
- Endpoint cards show an enabled badge, an integration-health badge
  (missing/error/not-connected), and a masked key via
  `Endpoint.masked_api_key/1` (the last 4 characters only — every base
  `ai` holder sees the list). A stored key is never rendered in clear,
  the legacy `api_key` notice on the form included — it shows the masked
  form and asks for an Integration instead. `integrations_by_uuid` is loaded once per render
  to avoid an N+1.
- **Image verbs pick an adapter by provider key** (`PhoenixKitAI.Provider.for_endpoint/1`):
  OpenRouter, xAI and OpenAI have their own; everything else gets the
  OpenAI-compatible default. A new image provider is an adapter module plus
  a `:provider_adapters` entry — no edits to `Completion` or `Images`.
  Speech to text asks the adapter's optional `transcription_transport/2`
  which path to take (OpenRouter: always `:chat`); without it the model's
  name decides (`Transcription.by_model/1`).
- Endpoint-form model fetching drives `models_loading` /
  `models_loading_slow` (10s hint) / `models_error` with Retry, all consolidated
  in `start/stop_model_fetch_indicators/1`. Neither round-trip runs in the
  LiveView process: validation is a supervised task, the `/models` fetch is
  keyed by `{:model_fetch, endpoint_id, connection_uuid, model_type}` in
  `start_async/3`. Both success and failure are ignored after a change of
  endpoint, connection or model type. Two endpoints can share credentials
  and still use different model catalogues.
- The chat model list keeps every model whose only output is text
  (`output_modalities == ["text"]`, or the right side of `modality`), so
  models that also take images are in it. Each card carries the model's
  `PhoenixKitAI.Capabilities` as badges (images, documents, audio, image
  generation, tools, JSON schema; a grey "?" with a hint where nobody
  verified it; an Anthropic model's lifecycle) and no price badge where the
  listing names no price; where the catalogue says nothing, the
  Current Model panel offers checkboxes that declare capabilities in
  `provider_settings["capabilities"]` for that model id only (the changeset
  drops a declaration naming another model; each change is an
  `endpoint.capabilities_declared` activity). An Anthropic endpoint's list
  comes from the native `/v1/models` (all pages, all lifecycle stages),
  with the headers the core registry declares for `anthropic`
  (`validation.extra_headers`; `anthropic-version` of this module when it
  has none). DeepSeek's `/models` (input/output modalities, context window)
  and Mistral's `/v1/models` (`capabilities.vision`, `function_calling`,
  context length) are catalogues too; OpenAI, xAI and Z.ai list no
  capabilities (`:unknown` unless declared). With "only verified models"
  on, an `:unknown` need refuses the call — image generation included
  (`generate_image` / `edit_image` / `process_image` need `:image_output`),
  so on OpenAI / xAI / Z.ai endpoints mark "Image generation" (and the
  other capabilities their tasks need) on the endpoint first. Audio in
  (`:audio_input`) comes from OpenRouter's and DeepSeek's `audio` input
  modality; Anthropic's is `:no`, Mistral's `:unknown`. A chat call with an
  `input_audio` part needs it, and so does `transcribe/3` on its chat path.
- The `base_url` guard resolves a name only when the URL is being changed,
  for two seconds at most, never for the provider's registry default and
  never from `change_endpoint/2` (a form's per-keystroke changeset); a name
  that does not resolve is accepted. Chat, embeddings, TTS and adapter calls
  do not follow redirects.

### Completion behaviour

- **Per-call model and fallbacks**: `model:` replaces the endpoint's model for one
  chat or embedding call — it is the model the guard checks, the cache keys and the
  usage row names and prices; `models: [...]` is sent to OpenRouter as its
  model-routing fallback list (the call's model first) and ignored for other
  providers, and is part of the cache key. A fallback that answered is the row's
  `metadata.answered_model` (`Request.other_model/2`: a provider prefix on one side,
  letter case or a dated snapshot of the asked model is the same model).
- **Answers that are not answers**: Req never decodes a response body
  (`decode_body: false` in `Completion.post_once/4`); every caller decodes
  it. A 200 with an `error` and no `choices` / `data` (chat, embeddings,
  TTS, the image adapters' chat path) is an error of the HTTP status its
  integer `code` names (100–599), or of a 502 when it names none or another
  number (Z.ai's 1113 stays the row's `code`) — never a success the request
  cache would replay. A 200 whose
  JSON is not an object (`[]`, `42`) is `:invalid_response_format`; one that
  does not parse is `:invalid_json_response`, not a retried transport error.
- **Usage accounting**: OpenRouter chat calls send `usage: {include: true}` so the
  response carries `usage.cost` (stored in dollars as it came, so even a
  $0.00000004 call keeps its cost); other providers don't get it.
- **Delivery options** — `retry:`, `timeout:`, `concurrency:`, `log_cache_hit:` — change
  how a call is made, not what is asked, so they are dropped from the cache key.
  The vision verbs take them too; the image adapters do not (see TODOs). In
  `concurrency:`, options that name neither `key:` nor `limit:` (`wait:`, `notify:`)
  only change how the call waits: it takes the slots of a call without them.
- **Endpoints by name**: `get_endpoint_by_name/1` / `resolve_endpoint_by_name/1`
  let an app name an endpoint ("Label reader") instead of carrying its uuid;
  case-insensitive, surrounding spaces ignored on both sides.
- **Usage by source prefix**: `list_requests/1` and `get_usage_stats/1` take
  `source_prefix:` (LIKE-escaped) to total one app's calls across its many
  `source:` strings.
- **Runs**: every verb takes `run:` and `step:` (strings, at most 200
  characters; `Guard.run_tag/1`), stored on every row the call writes —
  success, error, refusal, cache hit — through the admission's
  `row_metadata` / `task_metadata`. `run_costs/2` totals a run by step and
  model; `list_requests/1` and `get_usage_stats/1` filter by `run:` /
  `step:`. Not part of the cache key (`cacheable/1` drops them), so two
  runs over the same input share an entry. `process_image(verify:)` passes
  them to its check. The tag has no index: pass `since:` on a large
  journal. A run's own ceiling: `run_budget:` (dollars) with `run:` (and
  `run_since:`) refuses a call once the run's successful rows and its
  calls in flight on the node cost that much — `{:run_budget_reached, run}`, a refusal row, checked in `admit/4`
  after `Budget`; `Runs.ceiling_reached?/1` tells a job it is done rather
  than failed, `Runs.ceiling/3` / `run_ceiling/3` asks without a call,
  `vision_batch/3` stops with `stopped: :run_budget`. A ceiling without a
  run or not an amount is refused before the gate, with no row
  (`Runs.validate_ceiling/1`), and so is a `run_since:` that is not a
  `DateTime` (`{:invalid_run_since, :not_a_datetime}`). Not in the cache key.
  Pass `run_since:` (the job's start, counted from the start of its second:
  rows are stamped to the second): without it each check reads the tag's
  whole history, unindexed; a run `vision_batch/3` tags itself starts at the
  batch, and `process_image(verify:)`'s check is held to the edit's ceiling.
  A journal that cannot be read lets the call through, logged, as the caps
  do.
- **Image embeddings**: `embed/3` takes images (`{:image, input}`,
  `%{image:, text:}`), checked and inlined by `Images.normalize_inputs/2`
  and sent as OpenRouter multimodal `content` inputs; the image bytes are
  never on the row (`image_count` is). The answer carries `"space"`
  (`"<model>:<dimensions>"`); vectors from two spaces are not comparable.
  No guard need is implied — a text-only model answers images with a
  provider error.
- **Embedding roles**: `embed/3`'s `role: :query | :document` applies the
  model's convention from `PhoenixKitAI.EmbeddingConventions` (an
  `input_type` value for Gemini 001, Cohere, Voyage and Nvidia — sent only
  to OpenRouter endpoints, where the values were checked; a prefix for
  gemini-embedding-2 and e5; a query instruction for Qwen3-Embedding and
  e5-instruct, `instruction:`), overridable per endpoint in
  `provider_settings["embedding"]` (sent on any provider). An unknown family
  gets nothing: Voyage and Nvidia answer 400 to an `input_type` they do not
  know. Never named `:task` — `cacheable/1` drops that; `:role`, the
  resolved `:input_type`, `:instruction` and `:normalize` are in the key
  (and in a caller key's material), so a query vector never answers for a
  document; a call's `dimensions:` is in a caller key's material too (the
  ordinary key has it already). The row records `role`, `input_type`, `templated`, `normalized`
  and the `dimensions` actually sent; `mistral-embed` never gets
  `dimensions` (422). `embed/3` also passes `encoding_format` (base64 is
  decoded back to floats), `user` (not in the key) and OpenRouter
  `provider:` preferences; `normalize: true` L2-normalises.
  `embed_many/3` splits a list by the table's limits and merges in order.
- **Provider preferences**: `Completion.provider_preferences/2` builds
  OpenRouter's `provider` object: the endpoint's
  `provider_settings["provider_preferences"]`, the call's `provider:` over
  it (OpenRouter endpoints only; non-JSON values dropped with a warning),
  and the guard's `require_parameters: true` over both. A call cannot lift
  the endpoint's restrictions: `ignore` lists are joined (so a `retry_on:`
  retry keeps the endpoint's exclusions), `only` is the providers both
  allow, and the endpoint's `zdr: true`, `tee: true`,
  `enforce_distillable_text: true`, `data_collection: "deny"`,
  `allow_fallbacks: false`, `require_parameters: true` and lower `max_price`
  prices hold. `/images` and `/audio/transcriptions` are sent only the keys
  OpenRouter's schema lists for them (`provider_preferences/3`: no
  `max_price`, `quantizations`, `require_parameters`, `tee` or
  `enforce_distillable_text`: these do not hold there). The
  endpoint form edits `ignore` ("Never route to these providers"),
  `require_parameters`, `zdr: true` and `data_collection: "deny"` (which
  rules out training on the data, not keeping it: that is `zdr`) on an
  OpenRouter endpoint; an endpoint's own
  `require_parameters` makes the guard leave out the parameters the
  model's list lacks, as a hard need does. Every request to OpenRouter sends
  the object: chat (vision and transcription's chat path are chat),
  embeddings, speech, `/images` and the chat transport of pictures
  (`Providers.OpenRouter`; the call's part is `provider_routing:`), and
  `/audio/transcriptions` (as JSON in a form field). A new OpenRouter path
  must send it too, or an endpoint's data restrictions do not hold there.
- **`retry_on: [:empty]`** on `complete/3` also asks again after a JSON
  request's empty answer (`{:no_json_in_response, ""}`; who answered and
  its cost come from the process dictionary, same process), and
  `describe_image/3` (and the verbs on it: judge, classify, tags) takes it
  too, rotating through the whole gate. A billed but unusable chat JSON
  answer joins `take_unparsed_cost/0`'s sum, unless a rotation already put
  it into `"attempts_cost"`; the Automation nodes add that sum to a step's
  cost. `require_content: true` books the empty answer it turns into
  `:empty_response` (and the attempts before it) into the same sum. A retry
  that fails at the provider hands back the attempt before it; a retry the
  gate refuses (a run's ceiling, a cap, a limit, the balance) returns that
  refusal. An earlier answer with something in it (asked again only for
  `:unexpected_reasoning`) is never lost to a later empty answer, failure or
  refusal.
  `:unexpected_reasoning`, and an empty answer cut off at the output limit,
  are asked again only on an OpenRouter endpoint whose answer names its
  upstream provider: a direct connection has no other host, and the same one
  would reason, or be cut off, and be paid, again. An Automation step that
  ends on such a cut-off fails for good (`take_cut_off/0`). With `cache:`, an
  answer the retry (or `require_content:`) would reject is never stored and a
  stored one is a miss; the answer a retry settles on is stored under the
  first attempt's key (`with_cache/6`).
- **Billed calls beside the ordinary answer**: attempts that timed out are
  counted on the row (`metadata.timed_out_attempts`, cost unknown). An
  OpenRouter BYOK call costs its fee plus `upstream_inference_cost`, both in
  `metadata.byok`. An image request answered in words over the chat transport
  writes a `success` row, `unparsed`, with its cost, and still returns
  `{:no_image_in_response, text}`. A failed Automation step is
  `{:error, reason, %{cost: cost}}` only when the engine passes
  `ctx.error_cost: true`.
- **Automation node defaults**: `ai.embed`'s "Normalise vectors" is off by
  default, like `embed/3` (the result says `normalized`): a node saved before
  the setting existed has no value, and Automation's editor shows and stores
  the declared default, so a default of on would switch such a node's index to
  unit vectors on its next edit. The node reads only the effective setting,
  so a step's override counts. Every node that asks a chat or vision model
  but Transcribe takes "Fallback models", tried in turn on an error another
  model could avoid (`fallback_reason?/1`); `complete/3` has no
  `fallback_models:`, so Ask a model and text-only Judge/Classify go through
  `PhoenixKitAI.complete_trying/3`, the same loop.
- **"Reasoning off"** (off by default) is on every node that asks a chat or
  vision model: Describe, Judge, Classify, Tag image, Read text, Ask a model
  and Transcribe (chat path only). It sends `reasoning_enabled: false` and
  clears the endpoint's stored effort and thinking budget for the call (a
  provider that takes no reasoning options, such as Bedrock Converse, sends
  nothing). It goes out in OpenRouter's `reasoning` form, and is translated for
  Anthropic, DeepSeek and Z.ai (`thinking: {"type": "disabled"}`; Z.ai only on
  GLM-4.6 to 5.2, the ones that can). On DeepSeek and Z.ai only a call's own
  `reasoning_enabled: false` counts: the form stores `false` for a box nobody
  ticked, which there never did anything. OpenAI, Mistral and xAI still get
  the `reasoning` object as it is. A vision call never applies the endpoint's
  stored reasoning, so the node setting is its only switch.
  `describe_image/3` rotates on `:empty`
  only, so an answer that reasons anyway is asked again only on the
  `complete/3` paths (Ask a model with "Ask again", text-only Judge/Classify),
  routed to another host on OpenRouter only.
- **`translate_query/3`**: one cached chat call translating a search query
  (default into English, skipping printable ASCII for English); returns
  the query unchanged on any failure and never raises.
- **Several images in `extract_text/3`**: `images_as:` says how they relate —
  `:pages` (one document, the default), `:separate`, or a caller's own
  sentence — and is part of a caller-supplied cache key.

- **Reasoning capture**: `extract_reasoning/1` is persisted to
  `phoenix_kit_ai_requests.metadata.response_reasoning` by `log_request/8` and
  rendered collapsed in the Usage modal, behind the PII gate.
- **Image editing and processing**: `edit_image/4` takes reference images
  (bytes, `%{data:, content_type:}`, `%{url:}`, or data/http URL strings,
  all inlined as data URLs) plus a prompt and canonical options, and hands
  them to the endpoint's adapter: OpenRouter → `POST /images` with
  `input_references` (`transport: :chat` keeps the chat-completions path
  with `modalities`/`usage.include`); xAI → JSON `/images/edits`; OpenAI →
  multipart `/images/edits`; anything else → chat completions with
  `image_url` parts. `process_image/4` is the generic entry point: named
  operations become one prompt, options are fitted to the model's published
  capabilities (dropped with a warning, or refused under `strict: true`),
  and `verify: true` attaches a vision check of the result.
  `describe_image/3` / `extract_text/3` / `compare_images/4` are the
  vision verbs (`"vision"` request type) through the adapter's optional
  `vision/3`; `extract_text/3` is OCR by vision model — a fixed schema
  (text, typed blocks, language, confidence) plus caller `fields:`. Outputs are
  always bytes (URL results are fetched, bounded, same host policy as
  inputs); `dry_run: true` returns the plan without a request; a safety
  refusal is `{:content_policy, message}`. A prose-only answer is
  `{:error, {:no_image_in_response, text}}`.
  Logged with tokens, the cost (vision: `CallCost`, like chat; making or
  editing images: `usage.cost` when reported), image counts and byte
  sizes, operations and warnings; the image bytes themselves are never
  persisted. **Never send a provider a permanent Storage URL — inline the
  bytes.** `dev_docs/guides/image-processing.md` has the full picture.
- **Image generation**: `generate_image/3` goes through the endpoint's
  adapter (OpenRouter `POST /images`, everyone else `/images/generations`)
  and fills omitted options from the endpoint's stored defaults —
  `image_size` / `image_quality` columns and `provider_settings["aspect_ratio"]`
  / `["resolution"]` — but only the ones the adapter can send (xAI takes no
  `size`).
- **ElevenLabs** (`Providers.ElevenLabs`) is speech only: no `:ai_completions`,
  so `Endpoint.speech_only?/1` is true, `kind/1` of its endpoints is `:tts`
  whatever the model is called, and `authorize` refuses every other verb. Pick
  an endpoint for chat from `chat_providers/0` or past `speech_only?/1`, never
  from `valid_providers/0`. Its errors are under `detail` with misleading
  statuses (a wrong key is 400, a spent quota 401): `ProviderError` reads them.
- **TTS**: `speak/3` posts to `<base_url>/audio/speech` and decodes both
  Mistral's base64 JSON and raw binary, returning `{:ok, %{audio, format}}`.
  OpenRouter has no `/audio/speech`: on an OpenRouter endpoint `speak/3`
  asks a speaking chat model (`openai/gpt-audio`, `gpt-audio-mini`) to read
  the text, streamed (`stream: true` with `modalities: ["text", "audio"]`
  and `audio: {voice, format: "pcm16"}`; OpenRouter refuses audio output
  unstreamed), joins the 24 kHz mono PCM pieces into a WAV
  (`Completion.stream_audio/3`) and returns `format: "wav"`, `transcript:`
  (what it said) and the stream's `usage.cost`, which the row keeps with
  its tokens instead of the `TtsPricing` estimate. Every result carries
  `:cost` (the row's).
  The endpoint form has a `:text`/`:tts` model-type selector (heuristic: a
  `tts` substring in the id or name) and switching it clears the model. The
  default voice lives in `provider_settings["voice"]` — key `voice_id` for
  Mistral, `voice` otherwise. Logged as `request_type: "tts"` with
  `input_chars` / `audio_format` / `audio_bytes`, same PII gate. No provider
  reports a TTS cost, so `TtsPricing` estimates it from a hand-maintained rate
  table.
- **Speech to text**: `transcribe/3` (`PhoenixKitAI.Transcription`) takes
  bytes, `%{data:, format: | content_type:}` or a `data:audio/…` URL (format
  sniffed from the bytes; empty, over `:max_audio_bytes` or unreadable is
  refused before the gate, with no row). Two paths, chosen by
  `Transcription.transport/2` — the call's `transport:`, else the
  adapter's `transcription_transport/2`, else the model's name (`whisper`,
  `transcribe`, `stt`, `asr` → `:transcriptions`): `:chat` sends one user
  message with the prompt and an `input_audio` part (Mistral: a bare base64
  string) and asks for `{text, language}` by `schema:` (the same 400/422
  retry without `response_format`); `:transcriptions` posts multipart to
  `<base_url>/audio/transcriptions` (`file`, `model`, `prompt` from
  `instructions:` — never to Mistral, which refuses unknown fields —,
  `language`, `temperature`) through `Completion.transcription/3`, with
  chat's timeout, retries and limiter. `temperature` defaults to 0; the
  endpoint's stored sampling options are not merged (the endpoint may be
  configured for another model's work). No speech is `{:ok, %{text: ""}}`.
  The result carries `text`, `language` (a tag or nil), `model`,
  `transport`, `duration` (WAV header or provider), `request_uuid`, `cost`.
  Row: `request_type: "transcription"`, tokens, cost through `CallCost`
  (a provider that bills by the second and reports no cost leaves it nil;
  `billed_audio_seconds` records its count), `transport`, `audio_format`,
  `audio_bytes`, `audio_seconds`, `language`; under the gate the chat
  path's `messages` (the audio a placeholder) or the transcriptions path's
  `input`, and the words as `response`. An unparsed, cut-off or filtered chat
  answer writes its row (`unparsed`, `truncated`) and returns
  `{:no_json_in_response, _}` / `{:output_truncated, _}` / `{:content_policy, _}`
  (`Images.billed_answer?/1` keeps the failure row from being written as well).

## Database & migrations

Tables `phoenix_kit_ai_endpoints`, `phoenix_kit_ai_prompts` and
`phoenix_kit_ai_requests` were created by core 2.x's versioned chain before
this module had one; core 3.x does not create them. **V5 adopts them** (see below): the chain owns their shape, so
a schema change to one is a new version here, never a core migration (core
refuses them since V223). Core's V135 baseline plus V164, V169, V193 and V223
shaped them; the floor 2.65 carries all of those.

`migration_module/0` returns `PhoenixKitAI.Migrations`, the module's own
chain for all of its tables (`mix phoenix_kit.update` runs it after core's). Version marker: `COMMENT ON TABLE phoenix_kit_ai_model_capabilities
IS 'ai_schema:<N>'`. Every statement guards itself, so the chain re-runs
cleanly; additive only. V1 creates `phoenix_kit_ai_model_capabilities`
(unique `(base_url, model)`, flags `yes`/`no`/`unknown`), the snapshot
`PhoenixKitAI.Capabilities` loads at start. V2 creates
`phoenix_kit_ai_task_settings` (unique `task_key`),
`phoenix_kit_ai_task_user_limits` (unique `(task_key, user_uuid)`, deleted
with the user) and `phoenix_kit_ai_guard_events` (`kind` CHECK — a new kind
is a new version; unique `dedupe_key WHERE dedupe_key IS NOT NULL`; user
`CASCADE`, endpoint/request/actor `SET NULL`), and the index
`phoenix_kit_ai_requests_task_inserted_at_index` on core's journal,
`((metadata->>'task'), inserted_at)` with no status condition (core's
schema repair reports extra columns of its tables, not extra indexes), and
`file_input` / `image_output` flags on the snapshot (`unknown` until a
later version fills them). V3 creates `phoenix_kit_ai_guard_blocks`
(user `CASCADE`; origin event, blocker and lifter `SET NULL`; reason and
lift note ≤ 500; one active block per group and person — unique
`(block_group, user_uuid) WHERE lifted_at IS NULL`). V4 converts money to dollar strings (needs core's V223 `cost`). V6 adds the
`audio_input` flag to the snapshot (`unknown` by default, the same CHECK as
the others); down to 5 drops it. V7 adds `phoenix_kit_ai_requests.subject_key`
(`varchar(255)`, nullable) and its partial spend index
`phoenix_kit_ai_requests_subject_spend_idx`; down to 6 drops both. V7 also
leaves one foreign key on `phoenix_kit_ai_requests.prompt_uuid` (below) and
creates `phoenix_kit_ai_content_hashes` (unique `(namespace, source_key)`,
`source_key` ≤ 2 048) and `phoenix_kit_ai_reviews` (status CHECK, note ≤ 1 000;
`request_uuid` → the journal `SET NULL` with a partial index, as journal
retention's foreign-key check requires; `decided_by_uuid` → users `SET NULL`);
down to 6 drops both. V8 adds the `video_input` flag to the snapshot and
creates `phoenix_kit_ai_experiments` (parent and user `SET NULL`) and
`phoenix_kit_ai_experiment_results` (experiment `CASCADE`; endpoint and
`request_uuid` `SET NULL`, the latter with a partial index); down to 7 drops
all three. V5 adopts
the three core-created tables: `CREATE TABLE IF NOT EXISTS`, guarded
constraints and indexes, exactly as a fresh core builds them, a no-op on
every existing install. **It is emitted ahead of V2's statements, not last**
(`version_up/3`): V2's foreign keys and its journal index, and V4's
conversions, touch those tables, and without core's copy only V5 creates
them. The number is still the next one; a target below 5 builds the old chain,
except that its V2 runs the same adoption inside one `DO` block when any of
the three tables is missing (a fresh database under core 3.x), so a host's
old `up(version: 3)` migration file still builds a fresh database.
Down from 5 only moves the marker and never drops an adopted table. Down to 2
drops it (V3's table); down to 1 drops what V2 added; down to 0 also the snapshot, which the next
refresh rebuilds.

**Before V2 on a host with a large journal, measure it**
(`SELECT count(*), pg_size_pretty(pg_total_relation_size('phoenix_kit_ai_requests'))`)
and run the update in a quiet window: the index is built with a plain
`CREATE INDEX`, which holds a SHARE lock on `phoenix_kit_ai_requests` — every
AI call's usage row waits — until it is built. `CONCURRENTLY` is not
possible in this chain: the wrapper `mix phoenix_kit.update` generates for a
module's migration has no `@disable_ddl_transaction`, so the chain runs in
the migration's transaction, where `CREATE INDEX CONCURRENTLY` is refused;
running it on another connection from inside the migration would wait for
that very transaction to end. It needs a change in core's generator (a
module asking for a non-transactional wrapper), not here. A host that
edits its committed wrapper to `@disable_ddl_transaction true` still gets
the plain build: the chain does not switch to `CONCURRENTLY` on its own.

**V7 must run before the new code starts.** `Request` has a `subject_key`
field, so on a V6 database every usage-row insert and every journal read
fails (rows are lost, `Budget` fails open). V7's partial index on
`phoenix_kit_ai_requests` is a plain `CREATE INDEX` too: measure the journal
and pick a quiet window as for V2 (the index is empty, but the build still
scans the table under a SHARE lock), and the prompt key's drop or rename
takes a short `ACCESS EXCLUSIVE` lock.

Between new code and the migration (code on V2, database still on V1) the
capability snapshot cannot be loaded — its new columns are missing — and
`Capabilities` starts with an empty cache, logged, until its first refresh;
nothing fails. Migrate before starting the new code (`upgrade.sh` does).

Primary keys are UUIDv7 (`@primary_key {:uuid, UUIDv7, autogenerate: true}`),
and every table-backed schema must `use PhoenixKit.SchemaPrefix` so its queries
target the schema core's migrations installed into — a conformance test asserts
this, because a missing prefix is invisible on public installs and broken on
prefixed ones. A query skips the prefix the same way when it names a table as a
string, so kit tables are always queried through their schema (core's
`PhoenixKit.Settings.Setting` for the settings), and Oban's table, which no schema
of ours covers, through `PhoenixKitAI.ObanQuery.scoped/1`.

`Request` declares `foreign_key_constraint` for `endpoint_uuid`, `user_uuid`
and `prompt_uuid`, each by the name the database carries. The prompt key used
to exist under two names depending on install age (core's V135 added it twice,
and V5's adoption adds `phoenix_kit_ai_requests_prompt_uuid_fkey` beside an
`fk_ai_requests_prompt_uuid`); V7 keeps that one name — dropping the `fk_`
duplicate, or renaming it when it is the only one — so the changeset declares
one name (`Migrations.prompt_fk/0`).

## Testing

Test database `phoenix_kit_ai_test`.

- **Unit tests** (schemas, changesets, pure functions) always run. **Integration
  tests** need PostgreSQL — `PhoenixKitAI.DataCase` and `LiveCase` auto-tag
  `:integration`. The `test` alias in `mix.exs` tries `ecto.create` (best
  effort: a role without CONNECT on `postgres` skips it), then
  `test_helper.exs` preflights the database and **raises** when it is
  unusable rather than quietly excluding the tag — a broken database used to
  report "0 failures" with most of the suite skipped. `:integration` is
  excluded only under the explicit `PK_AI_SKIP_DB=1` opt-out.
- The schema is built by `PhoenixKit.Migration.ensure_current(TestRepo, log: false)`
  — core's own chain, the same call a host makes — and then by this module's
  chain through `Ecto.Migrator` and `PhoenixKitAI.Test.SchemaMigration`. It re-applies newly shipped
  migrations on every boot; the older `Ecto.Migrator.run(TestRepo, [{0, PhoenixKit.Migration}], …)`
  pattern silently stopped re-applying once `0` was recorded in
  `schema_migrations`, so never reintroduce it. A test database older than core's
  floor stops the run with `PhoenixKit.Migrations.BelowFloorError`; its advice,
  `mix test.reset`, is core's alias and does not exist here. Drop the database and
  let the next `mix test` build it, or point `PGDATABASE` at a new one.
- `test_helper.exs` explicitly `Code.require_file`s the support modules (Elixir
  1.19's `mix test` no longer auto-loads them), then boots the minimal runtime
  the suite needs: `PhoenixKit.PubSub.Manager`, `PhoenixKit.Cache.Registry` +
  the named `:settings` cache (without them every cached settings read/write
  logs an "unknown registry" warning and the suite never exercises the cached
  path production runs; `DataCase`/`LiveCase` clear the cache around each test
  so a value read inside the sandbox's transaction cannot outlive the
  rollback), `PhoenixKit.ModuleRegistry`,
  `PhoenixKit.Users.RateLimiter.Backend` (without it user fixtures die on a
  missing ETS table), `PhoenixKit.TaskSupervisor` (the endpoint form's
  validate-then-fetch uses `Task.Supervisor.start_child/2`),
  `PhoenixKitAI.Realtime.Supervisor`, and the test `Endpoint` with
  `server: false`. It also forces the URL-prefix cache so admin paths resolve
  under `/en/admin/ai/…`, which is what the test router scopes.
- `test/support/`: `test_repo.ex`, `test_endpoint.ex`, `test_router.ex`,
  `test_layouts.ex` (minimal Phoenix stack), `data_case.ex`, `live_case.ex`
  (`fixture_endpoint/1`, `seed_openrouter_connection/2`, `fake_scope/1`),
  `hooks.ex` (the `:assign_scope` `on_mount`), and `activity_log_assertions.ex`
  (`assert_activity_logged/2` / `refute_activity_logged/2`).
- `config/test.exs` reads `PGDATABASE` and `PGPOOL` for the repo's `database:`
  and `pool_size:`, falling back to `phoenix_kit_ai_test` and
  `System.schedulers_online() * 2`. Set both to point the suite at a database
  it does not own, e.g. one shared with sibling modules — but see the landmine
  about combining it with `PHOENIX_KIT_PATH`.
- Destructive-rescue tests live in `test/phoenix_kit_ai/destructive_rescue_test.exs`
  (`async: false`); the LiveView-mounted one is tagged `:destructive` and needs
  `--include destructive`.
- Conformance tests guard two cross-repo invariants:
  `test/core_pin_conformance_test.exs` rejects a three-segment `~> 3.x.y` core pin
  (which would exclude every later core minor and break consumers, never this
  repo) and a path override reaching a commit;
  `test/schema_prefix_conformance_test.exs` asserts every table-backed schema uses
  `PhoenixKit.SchemaPrefix`.
- `test/phoenix_kit_ai_test.exs` covers the behaviour callbacks: `module_key/0`,
  `module_name/0`, `version/0`, `admin_tabs/0`, `css_sources/0`, `js_sources/0`,
  `permission_metadata/0`.
- `Xai.RealtimeBehaviour` is mocked with Mox via the `:realtime_module` app env.

## Feature notes

- Every provider-calling verb goes through one gate and one wrapper:
  `authorize/5` (endpoint usable; the user is not blocked from the task,
  `PhoenixKitAI.GuardBlocks`; the model fits what the call and its
  task need, `PhoenixKitAI.Guard`; the task's limits have room,
  `PhoenixKitAI.TaskLimits`; spend caps have room) and `with_cache/6`
  (key, lookup, zero-cost hit row). A new verb joins both or it is not a
  verb — `dev_docs/guides/spend-caps-and-caching.md` holds the semantics
  of caps, cache, structured output and telemetry. A refusal past the
  endpoint check (`{:task_disabled, key}`, `{:task_blocked, group}`, `{:model_unfit, missing}`,
  `{:model_unverified, unclear}`,
  `{:task_limit_exceeded, scope, unit, period}`, `{:budget_exceeded,
  scope}`) writes an error row through `refuse/4`,
  marked `metadata.refused: true`; `dispatch_usage_sinks/1` skips those.
- AI tasks: modules declare `%PhoenixKitAI.TaskSpec{}`s in `ai_tasks/0`
  (duck-typed); `PhoenixKitAI.Tasks` keeps the registry, `fitness/2` (a
  speech-only provider's endpoint is unfit for a task with any need),
  `endpoint_options/1` and `check_selection/2`. The registry is rebuilt
  only when the module set changes, or a minute after a build in which a
  module's `ai_tasks/0` failed (raised, exited or threw; meanwhile the
  module keeps the tasks it declared when it last answered, so a failure
  never hands its keys to a later declarer — before a first answer it has
  none) — not when code
  is hot-reloaded: a changed `ai_tasks/0` with the same modules needs a
  restart to show. Every verb takes `task:`; every row it writes
  (success, error, refusal, cache hit, unparsed JSON) carries
  `metadata.task`, and `:task` is not part of the cache key. A key no
  module declares is logged once and the call goes on. This module
  declares `ai.translation`, `ai.playground` and `ai.dictation`. A host app that is not a
  kit module lists its own modules in `config :phoenix_kit_ai,
  task_providers:` (run time; part of the registry's rebuild key): read
  after the registered modules, always `enabled: true` (`enabled?/0` is
  never asked of a provider — `Tasks.provider?/1`), a module listed both
  ways counts as a kit module. A colliding key keeps the first declaration
  (kit modules first, then providers in config order); the dropped one is
  warned about naming both and listed by `Tasks.collisions/0` on AI →
  Tasks. `spec.module` may therefore be a plain host module: never call a
  `PhoenixKit.Module` callback on it. One writer: `PhoenixKitAI.Tasks.Builder` (in
  `children/0`) builds, serially and always for the current config; reads
  stay a lock-free `:persistent_term` hit, and a miss asks the builder.
  Each `ai_tasks/0` runs in its own UNLINKED process
  (`spawn_monitor`) bounded by `:task_registry_callback_timeout_ms`
  (default 5 s): a crash, a crashing linked child or a timeout is that
  module's failure and never reaches the builder. Its reply goes to a
  process alias dropped when the wait ends (no stray late message), and a
  watchdog kills it at its deadline or when its caller dies. A call from
  inside a build (the builder, a process mid-inline-build, a callback, or
  anything a callback starts — callback processes are marked, found
  through `$callers`) answers from the last cached registry; an unrelated
  task of the builder's caller reads normally. Without the builder (a host not
  starting the kit's children) a caller builds a state for itself only —
  never cached, same runner and timeout. The test helper starts
  the builder (unlinked), so tests see caching as a host does. Read one snapshot per lookup (`Tasks.overview/0` for a page).
  An improper `task_providers` list is bad config (warned, its proper part
  used). A switched-off module's task refuses calls: `for_call/1`
  carries `enabled` from the same snapshot (the module's `enabled?/0` is a
  cached settings read), and `authorize/5` (and `Guard.admit/4`) refuse
  with `{:error, {:task_disabled, key}}` first, before blocks, the model
  check and the request cache, as a refusal row. With the AI module off
  that includes `ai.translation` and `ai.playground` — no other gate in
  the call path checked `ai_enabled` before. `TranslateWorker` does not
  retry it (not in `retryable?/1`): the job is discarded with a terminal
  `task_disabled` event. No task and an undeclared key are unaffected.
  The realtime voice sessions run no task, so they check the switch
  themselves: the Lab's live call refuses to start while the AI module is
  off, and `Realtime.Session` / `Realtime.Talk` close and stop on any send
  while it is off (`enabled?:` option).
- Task limits (`PhoenixKitAI.TaskLimits`): scope `:task` (every call of
  the task) and `:user` (one user in it) × money (dollars) / requests
  / tokens × calendar day / month in the site time zone. In force, cell by
  cell: the user's personal limit, else the task's default for users, else
  the declaration's `default_limits`; the task's own, else the
  declaration's. A task declared with `user_limits: false` (its module
  limits its users) has no `:user` scope: the declared and stored user
  values are ignored (kept), and `put_user_limits/4`, `forgive/6` of
  `:user` and `update_settings/3` with a user amount are
  `{:error, :user_limits_off}`. Empty is none, `0` allows nothing.
  Counted from the journal by `metadata->>'task'` (and `user_uuid`),
  `status = 'success'` only — a cache hit is one request and no money or
  tokens, a refusal never counts; money where a call has a cost
  (`PhoenixKitAI.CallCost`: the provider's own, else a catalogue, manual or
  built-in Anthropic price; `TaskLimits.money_counted?/2`, which for a task
  that makes images (`:image_output`) counts only the provider's own, and
  for one that reads them (`:vision`) is the chat rule — so a caller asking
  `money_counted?(endpoint, [:vision])` gets the chat answer). Checked in
  `authorize/5` after the model check and before `Budget`; a reached limit
  is `{:error, {:task_limit_exceeded, scope, unit, period}}` with a refusal
  row. Forgiving restarts one scope and period's count from that moment
  (kept only as a `limit_forgiven` event). `Guard.admit/4` checks the
  limits once for a piece of work (an assistant's turn) and gives a token
  for `guard_admission:`; calls with it skip the limits (not the model
  check, not `Budget`), only for the same task and user and until it
  expires. Tokens live in the request cache's flags table, on one node.
  A call reads the task's settings and personal limits from a per-node
  cache in the same table (dropped on every change through `TaskLimits`,
  here directly and on the other nodes through the guard topic; all of it
  when `GuardWatch` starts; each entry read again after 60 s, which bounds
  a lost broadcast and a change made inside the caller's transaction): a
  task without limits costs about one load a minute; the usage is read only
  when a limit is in force.
- Guard signals (`PhoenixKitAI.GuardEvents`): `limit_warning` (at the
  task's warn percent, default 80: a user's limit tells the user in the
  app, the task's the watchers), `limit_reached` (the user and the
  watchers; a `Budget` refusal too, scope `budget:<scope>`, once per local
  day), `limit_forgiven`, `model_unfit` (`PhoenixKitAI.GuardWatch`: a
  task's endpoint that was fit and is not after a catalogue refresh or an
  endpoint save, once a day per task and endpoint). Once per window is a
  unique `dedupe_key` inserted with `ON CONFLICT DO NOTHING`; only an
  insert that went through signals. Watchers: `ai_guard_watchers` (else
  every Owner) and the task's `watchers` callback, never the user; type
  `"ai_guard"`. Activity: `guard.<kind>` with the event as `resource_uuid`
  (never `target_uuid`). Texts carry no reasons and nothing of a call. A key
  that was inserted is also kept on the node until its window ends, so a
  limit past its threshold costs no further INSERT. `GuardWatch` emits
  `[:phoenix_kit_ai, :guard_watch, :look]` after each look. Events are
  kept until a period is set for them (journal retention, below; forever
  by default).
- Journal retention (`PhoenixKitAI.Retention`, applied by
  `PhoenixKitAI.JournalPruneWorker`): three kinds, each kept forever until
  a period is set. `content` — journal rows older than the period lose the
  `content_keys/0` from `metadata` and get `metadata.content_pruned_at`; the
  row, its cost, tokens and small keys stay; the `reason` of an
  `off_purpose` event older than the boundary is cleared too. `requests`
  — journal rows are deleted. `guard_events` — events are deleted. A
  period's boundary (`cutoff/3`) is local midnight N days back, or the
  start of the local month N months (years: 12·N) back, in the site time
  zone (an empty or unusable zone is UTC). Under every boundary, whatever
  its origin — the night, a preview, `run_now/2`, a job's arguments —
  `effective_cutoff/3` puts the floor (`floor/2`): rows and events newer
  than local midnight two days before the first of the current month are
  never deleted (the day and month task limits, a month's
  `limit_forgiven` events and the trailing 24-hour cap, which reaches into
  the previous month on the 1st, read them; the two days cover a change of
  the site's time zone and clock skew between nodes), and content newer
  than 24 hours is never cleared. A shorter period is clamped, not refused
  (the preview's `clamped`); a boundary after now is
  `{:cutoff_in_future, kind}`, one that is not a `DateTime`
  `{:invalid_cutoff, kind}`. The event an active block was set from
  (`origin_event_uuid`, `lifted_at IS NULL`) is neither deleted nor
  cleared while the block stands.
  Nightly (`oban_crons/0` → `{"17 3 * * *", PhoenixKitAI.JournalPruneWorker}`,
  core's `default` queue): a kind kept forever or changed less than 24 hours
  ago (`changed_at`) is skipped; with the module off the run is stamped
  `skipped`; a night whose last scheduled run is `ok` and under 20 hours
  old runs nothing and writes no stamp (once a night: a second crontab
  entry, the shim, a host's deliberate second schedule). By hand:
  `run_now/2` queues `JournalPruneWorker.manual_job/2` with the boundaries
  clamped, and the job clamps them again and leaves out a kind whose period
  changed after it was queued (a retry included; with none left it cancels,
  stamped `periods_changed`). One job at a time: Oban
  uniqueness on the worker over `available` / `scheduled` / `executing` /
  `retryable` (no `:suspended`: Oban's unique query fails with it on a
  database migrated before Oban 14, and the cron inserts through `new/2`),
  so a night while a manual run is queued or running does not run and a
  second `run_now/2` is `:prune_running`. `timeout/1` is 25 minutes (under
  Lifeline's default 60-minute rescue), `max_attempts: 3`.
  A run's order: journal rows → content → off-purpose reasons → guard
  events, each in chunks, each chunk its own transaction with
  `SET LOCAL statement_timeout` / `lock_timeout` and the chunk chosen in a
  `MATERIALIZED` CTE (as `uuid IN (subquery)` the planner may run a
  `LIMIT … SKIP LOCKED` subquery again and delete more than the limit).
  Rows: keyset by `(inserted_at, uuid)` with `FOR UPDATE SKIP LOCKED` —
  the only step that skips locked rows — and whether any are left is a
  probe (`inserted_at < boundary LIMIT 1`), never a short chunk. Content:
  keyset windows of `content_batch` rows in `[lower, content boundary)`,
  updating the ones that carry a content key and waiting for a locked row;
  `lower` is the later of the rows' boundary and `content_done_before`
  only when the row step ran and left nothing — with a tail left, the
  content of the rows that stay is cleared first, then the tail's — and
  `content_done_before` moves only once everything below the boundary is
  done (a stopped step keeps `content_resume`). Reasons and events:
  unordered chunks (no index leads with the events' `inserted_at`; the
  table is small), finished by a probe. Each counter has a time slice
  (rows 10 min, content 6 min, reasons 1 min, events 2 min) and a
  `max_rows` cap; what is left is `more_left`, continued by the next night
  or run. Before anything, `check_foreign_keys/1` reads `pg_constraint`
  for every key referencing the journal or the events (by schema-qualified
  name): each must be `ON DELETE SET NULL`, on one nullable column, with a
  valid index leading with it (no predicate, or `col IS NOT NULL`), else
  `{:foreign_key_blocks, table}` and nothing is deleted; the preview
  reports the same. Rows written during a run are newer than any boundary.
  Audit: `PhoenixKit.Activity.log("ai", …)` with `permanent: true` (core's
  Activity pruning must not remove the trace of a deletion), `mode:`
  `"manual"` / `"cron"`, the person of a manual run, and metadata of counts
  (`content_cleared`, `requests_deleted`, `guard_events_deleted`,
  `guard_reasons_cleared`), boundaries (`content_before`,
  `requests_before`, `guard_events_before`) and `more_left` — no row uuids,
  no content. `journal.pruned` for every manual run and every night that
  did something (an idle night is only in the stamp); `journal.prune_failed`
  with `error` (a Postgres error code or an exception module, never the
  database's message) and the counts already committed. A failed check is
  `{:cancel, reason}` (no retry, `failed` in the stamp), and a nightly one
  is logged to Activity once per 20 hours per class; a failed chunk is an
  error, retried by Oban, each attempt counting from zero. A job with
  unreadable arguments (a manual one) is stamped `failed` (`invalid_args`)
  and cancelled.
  UI: the "Journal retention" card on AI → Usage
  (`Web.JournalRetention`, markup `Web.Components.JournalRetentionCard`):
  per kind a number and a unit or "keep forever", with
  `Retention.warnings/4` under it; saving a shorter or first finite period
  (`Retention.shorter?/4`) goes through a preview and a confirmation; the
  nightly line (off / first cleanup of a kind not before a date / the last
  night within 36 hours with its counts and "more left" / failed / not run,
  check the crontab), the last manual run, a pending job read from
  `oban_jobs` (a stuck `executing` shows); "Clean up now" per kind (leave /
  by the saved period / a value for this run only) with a `start_async`
  preview, the confirmation acting on the boundaries in the page's assigns,
  never the event's parameters. The page follows core's settings topic and
  draws from the value in `{:setting_changed, key, value}` (core announces
  before its transaction commits). Totals on the Endpoints and Usage tabs
  say "for the retained period, since <date>" once rows may be gone (a
  finite rows period, or `rows_deleted_before` set); a request's details say
  when its content was removed. Without `ai.manage` the card is read-only.
  `PhoenixKitAI.GuardEventsPruneWorker` is a shim: `perform/1` only inserts
  a `JournalPruneWorker` job (its uniqueness and the once-a-night rule
  apply) and deletes nothing; `retention_days/0` is deprecated. It left
  `oban_crons/0`, but a host's crontab entry of it, or a job already
  queued, still works.
- Off-purpose use (`PhoenixKitAI.Guard`): the consumer flags, the guard
  never edits a prompt or a schema. `self_flag?/1` (the task's guard mode,
  else the declaration's `self_flag`) before building the prompt; the mode
  is set to `off` or `self_flag` on the Tasks page
  (`TaskLimits.set_guard_mode/3`, `ai.manage`; the classifier modes come
  with the classifier);
  `self_flag_instruction/1` is English text with the purpose (an admin's
  override when set), "refuse politely and flag", "judge only the user's
  own message" and "no quote in the reason"; `report_off_purpose/4` writes
  one `off_purpose` event per turn (`%{turn_ref: …}`) or call (the row's
  request uuid), reason ≤ 500 (kept only while `capture_request_content?/0`
  is true, like any text that can echo the user), a no-op (`:off`) while the task does not
  self-flag, and tells the watchers once a day per person and task
  (`off_purpose_signal`, no reason). Anomaly rules of a declaration
  (`sources`, `max_calls_per_hour` per person, `max_tokens_per_call`) are
  checked after each journal row (`check_anomalies/1`, not for refusals;
  a task without rules costs nothing; the hourly count is skipped once its
  rule was signalled that day) and signalled once a day per rule
  (`anomaly`); they never block.
- Blocks (`PhoenixKitAI.GuardBlocks`): set by a person — no automatic
  block. A block lands on the task's `block_group` (else its key);
  `ai.playground` and an assistant's chat share `free_text`. Checked in
  `authorize/5` first after the endpoint (not for a dry run, not for a call
  with an admission of `Guard.admit/4`, which checks it), refusing with
  `{:error, {:task_blocked, group}}` and a refusal row — the group, never
  the reason. Set: `ai.manage` or an Owner; only an Owner blocks an Owner.
  Lift: an Owner (their own too, with a record), else `ai.manage`, or
  `agent.manage` for a `free_text` block (checked by string), never one's
  own and never an Owner's. `blocked` / `unblocked` events, watchers (but
  the actor) and the person told, Activity by the event — no reason or
  note. Active blocks are cached per node like the limits (one query a
  minute; dropped on block and lift, here and through the guard topic).
  A private group (any of its tasks `private`) shows its reasons only to
  `ai.manage` and Owners (`Guard.reasons_visible?/2`, `GuardEvents.flags/3`;
  `GuardBlocks.active/2` gives the state without the reason or note,
  `active/3` with them for a viewer allowed to see them). Reasons and notes
  are cut to 500 code points (what the CHECK counts), never inside a
  grapheme.
- Recommendations (`PhoenixKitAI.Recommendations`, live data only — no list
  of "best models", no `recommended:` in declarations): `ranked/2` takes
  the catalogue the capability cache holds for the base URLs the endpoints
  use and groups the models by capability first: `verified` (`:fit` for
  every need), `possible` (nothing `:no`, something `:unknown`, named in the
  row's `unverified`) and `experimental` (an id with `preview`/`beta`/`exp`,
  a `:free` variant or a free price, an alias, or no price in OpenRouter's
  catalogue — at most one free row). The needs are the task's, its images /
  documents / image generation ones replaced by the filters (the task's own
  by default; `refilter/2` regroups without the journal). Models must
  answer in text unless image generation is needed; retired ones are
  dropped, deprecated marked. Inside a group the rows are ranked by
  `typical_tokens × catalogue prices` (else the journal's median tokens over
  30 days, else the input price alone — `estimate: :rough`). Anthropic,
  DeepSeek and Mistral list no prices: unpriced, after the priced rows, one
  place kept; never mapped to an OpenRouter model by name. `cheapest/2`
  is every fit model by price, whatever it looks like. The
  cache therefore keeps each model's `name`, `prompt_price`,
  `completion_price` and `text_output` (not in the DB snapshot: after a
  restart they are empty until the first refresh). `worked/2` is one
  aggregate over `phoenix_kit_ai_requests` by `metadata->>'task'`, without
  `metadata.refused` rows. The UI is `Web.Components.TaskModelPicker`
  (`picker/1` for a consumer's form field, `recommendations/1` for the
  panel alone, as on AI → Tasks); the panel is the live component
  `Web.Components.RecommendationsPanel` (its filters are its own state,
  kept over the page's re-renders); its create link needs
  `ai.manage_endpoints` in the `scope` attr and opens the new-endpoint form with
  `?name=&model=&integration_uuid=` prefilled — never saved by the link.
- Per person and per visitor, for a host that sells AI use: every row
  carries `user_uuid` or `subject_key`, its `cost` (nil when nothing prices
  it: `get_usage_stats/1`'s `uncounted_count`), `metadata.task`, `run` and
  `step`. `get_usage_stats/1` filters by any of them (`task:` too). Limits a
  host can lean on: the per-user caps (`Budget`), the task limits per user
  per day or month (`TaskLimits`), its own `:call_policy` for anything else
  (credit, plan), and `:usage_sinks` to book each cost. Calls let through
  and not yet in the journal are counted at their expected cost
  (`PhoenixKitAI.Reservations`: the typical cost of the model's recent calls
  of that kind, else its price for a typical call; released when the row is
  written — or at once where a call writes none: a cache hit with
  `log_cache_hit: false`, an input refused after the gate — when the caller
  ends, or after 15 minutes; a new path past `authorize/5` without a row calls
  `Reservations.release_current/0`), and calls are
  checked and reserved one at a time on a node under every lock they share:
  the person's (user, else subject, else endpoint), `:all` / the endpoint's
  while such a cap is set, the task's while it has a task-wide limit, the
  run's when tagged with one (`Reservations.lock_all/2`, sorted). Calls
  running at the same time cannot all pass on the same spend. The host's
  `:call_policy` runs under those locks, so with a site-wide cap a slow
  policy holds up every call of the node. A lock is polled every few
  milliseconds, never through `:global.trans/3`, whose back-off grows to
  8 s. Per node, like the
  limiter; a model with no history and no price reserves no money (its
  request still counts), and "no history" is kept a minute or until its first
  priced row on the node (`Reservations.learn/1`), so such a model's rows are
  not read on every call; a call can still cost more than expected.
  The Lab's live call is the `ai.playground` task too: `check_spend/2`
  before it starts and every 15 s, its rows tagged with the task; a page
  closed mid-call leaves the last stretch to `Realtime.Talk.on_orphan/2`.
- Every verb's result names its usage row: `"request_uuid"` in the chat and
  embedding responses, `:request_uuid` in the other verbs' maps; a cache
  hit names the row it wrote, not the first one.
- Anthropic (`api.anthropic.com`, its OpenAI-compatible layer): the
  endpoint's stored `temperature`/`top_p`/`top_k`/penalties/`seed` are
  not sent, a caller's own sampling values are (never `temperature` with
  `top_p`, and neither to a model from Claude Opus 4.7 on, decided from the
  model id — `Completion.anthropic_sampling?/1`; an id it cannot read
  counts as newer), and the OpenRouter-shaped reasoning options become `thinking`
  only in a form the model's catalogue lists
  (`capabilities.thinking.types.<type>.supported`): a token budget as
  `enabled` + `budget_tokens`; `reasoning_enabled: false` as `disabled`,
  else `between_tools`; otherwise (thinking on, an effort alone, or the
  catalogue not read yet) no `thinking` is sent and the model keeps its
  default. `adaptive` is never sent: the compatibility layer answers it
  with a 400 and ignores `reasoning_effort` (ported from
  BeamLabEU/phoenix_kit_ai#47, 8e8c65e).
- Amazon Bedrock (`amazon_bedrock`): chat with a model other than
  `openai.*` (the gpt-oss models of its OpenAI-compatible URL) goes to
  `POST <base URL host>/model/<model id>/converse` with the integration's
  Bedrock API key as a Bearer token (`Providers.BedrockConverse`). A Claude
  model (read from the id: `eu.anthropic.claude-opus-4-6-v1` →
  `claude-opus-4-6`) takes sampling by the Anthropic rules above, `top_k`
  in `additionalModelRequestFields`; `response_format`, `seed`, the
  penalties and the reasoning options are not sent (a model thinks by its
  own default; thinking blocks are not replayed). Images only as `data:`
  URLs, never in a `system` message. A transcript with a tool round but no
  `:tools` declares the called tools from the history (Converse refuses
  tool blocks without a `toolConfig`); an empty `parameters` gets the
  empty object schema. `tool_choice: "none"` leaves the call's tools out
  (Converse has no "none"). Forced `tool_choice` is a 400 on Claude Fable 5.1
  and 5.2, Mythos 5.1 and 5.2, Opus 5.5 and 5.6, Sonnet 5.5 and 5.6 and on a
  thinking Claude. Stop reasons
  `malformed_*` read as `"length"`, `refusal` / `guardrail_intervened` /
  `content_filtered` as `"content_filter"` (Bedrock's word in
  `native_finish_reason`). Errors keep Bedrock's status on the row; a 403
  about the key is `:invalid_api_key`, an invalid model id or an
  end-of-life 404 (or one that says the model is unknown)
  `:model_not_found`, any other 404 (access: use-case form, Legacy; a wrong
  base URL) `{:api_error, 404}`. **No cost reported**: only the endpoint's
  manual price prices the calls, and without one the money limits
  (`Budget`) count them as zero — set it before relying on a budget. The
  endpoint form's manual model-ID entry sits under the fetched list too,
  for an `eu.anthropic.*` id the list does not show.
- On OpenRouter a call with a hard `:tools`/`:json_schema` need sends
  `provider.require_parameters` — only when the model's parameter list is
  in the capability cache (not before the first catalogue read after a
  restart, not for a model the catalogue lacks) — and leaves out the
  parameters that list lacks (`metadata.stripped_params`, logged once per
  endpoint and parameter); `max_tokens`, `tools` and `response_format` are
  never left out. OpenRouter's "no provider for these parameters" answer
  is `{:no_provider_for_params, params}` (the endpoint's parameters only).
- A refused row is `status: "error"` with `metadata.refused`; the Usage tab
  marks it "Refused" and its status filter has a `refused` choice.
- Structured output (`schema:` / `json: true`) is parsed *inside* the
  cached closure, so a prose answer to a JSON request is logged with its
  usage but never stored as a success.
- A cache hit's usage row is the fresh row minus cost: same `user_uuid`,
  attribution, prompt link and snapshot. Reports that ignore
  `metadata.cached` still add up.
- A module's background translation top-up is `PhoenixKitAI.TranslationSweep`:
  the module keeps its own Oban worker (already-scheduled jobs name it) and
  implements the callbacks; the engine owns the chain (one waiting tick per
  worker), the gates, both caps (a candidate that does not fit whole is
  admitted for the languages that do), holding back a pair whose latest job
  was discarded in the last day, and the recorded outcome. A module whose
  `phoenix_kit_ai` dependency is optional implements the callbacks without
  declaring the behaviour.
- The sweep translates with `Translations.unattended_endpoint_uuid/0`, not
  the modal's `default_endpoint_uuid/0`: an explicit
  `ai_translation_endpoint_uuid` is binding (gone or disabled stops the tick
  as `:ai_unavailable` with the reason under `"endpoint"`, nothing is
  enqueued), and the "last used" endpoint is never consulted.
- A rate-limited translation job snoozes at most five times (30 s,
  doubling); after that a 429 is an ordinary retryable failure, so an
  exhausted quota ends in `ai.translation_failed` instead of holding its
  in-flight slot.
- `use PhoenixKitAI.Components.AITranslate.Embed, authorize: …` gates the
  translate modal: a 1-arity remote capture or `{m, f, args}` (called with
  the socket first), evaluated against the live socket for each of the six
  `ai_*` events before anything is dispatched; falsy halts with an error
  flash and enqueues nothing. Omitted, every event is dispatched (kept for
  existing hosts) — a host should always pass it, since the hook halts
  those events before any host `handle_event` could re-check.
- Host translatables (`config :phoenix_kit_ai, translatables:`) implement
  `PhoenixKitAI.Translatable` (`fetch/2`, `source_fields/2`,
  `put_translation/4`); a configured entry wins over a module's adapter
  for the same type without a duplicate warning.
- Review envelope (`PhoenixKitAI.Reviews`): an app `create/1`s a review
  (kind, subject, payload, the journal row); `decide/3` / `confirm/2` /
  `reject/2` move it from `pending` once — one conditional `UPDATE … WHERE
  status = 'pending'`, so a race has one winner and the rest get
  `{:already_decided, status}` — and run the app's handler for the kind
  (`config :phoenix_kit_ai, review_handlers: %{kind => module}`,
  `PhoenixKitAI.ReviewHandler`; a call's `on_decide:` fun wins) inside the
  same transaction: `{:error, _}`, a raise, throw or exit rolls the decision
  back. An answer that wrote nothing (`:not_found`, `{:already_decided, _}`,
  `:forbidden`, `:unknown_actor`) is returned as a value, so it leaves a
  caller's surrounding transaction alone; a handler's failure rolls that
  whole transaction back (Ecto's nested transactions are one). Strings and
  the `payload` / `metadata` maps lose NUL characters on the way in, and an
  edited payload reaches the handler string-keyed, as stored. `list/1` takes
  `order: :oldest_first`; AI → Reviews lists pending ones that way and
  reloads at most every half second on the topic. With `scope:` it needs
  `ai.review` or `ai.manage` (or an Owner, `Guard.may_review?/1`). AI → Reviews lists them for every `ai` holder and
  decides with `ai.review` / `ai.manage`, checked per event through
  `Access.review_scope/1`; it implements `phoenix_kit_scope_changed/1`.
  Broadcasts `{:review_created | :review_decided, uuid}` on
  `phoenix_kit:ai:reviews`; Activity `review.confirmed` / `review.rejected`
  (kind and subject, never the payload).
- Translations are pinned to their source: the worker hands
  `put_translation/4` a `:source_hash` (the job's `source_hash` arg, from
  `Translations.enqueue/1`'s `source_hash:`, else `Translations.source_hash/1`
  of the fields it sent) and, after a successful persist, records it in
  `ContentHashes` under `"ai.translation:<resource_type>"`, key
  `<uuid>[@<scope>]:<lang>` (a failed pin write is logged, never fails the
  job; a language holding `:` is `{:error, :invalid_lang}`). `stale_languages/4`
  and `translation_pins/3` read every pin of the resource by a prefix match
  (which scans the type's pins under a non-C collation) unless the call names
  `languages:`, read by exact keys — pass it in a loop over many resources. `Translations.stale?/5` (`true` / `false` / `:unknown` without a
  pin) and `stale_languages/4` compare it with the current source, so a
  re-crawl finds stale translations. Jobs without `source_hash` keep the
  args they always had.
- The translation glossary only reaches the model through a prompt that
  has a `{{Glossary}}` slot. The shared prompt carries one only on installs
  provisioned from 0.23.2 on — `Translations.ensure_default_prompt/0` never
  rewrites an existing, operator-editable prompt — so an older install
  adds the line to its prompt by hand; until then the setting is silently
  inert.
- Dictation (`PhoenixKitAI.Web.Components.Dictate`, a live component): core's
  `AudioRecorder` makes the clip and delivers it through `target={@myself}`, the
  component sends it to `transcribe/3` with `start_async` and gives the page
  `{:dictated, id, text}`, trimmed, never empty; `text: ""` is the failure
  `:no_speech`. Any attribute of its own (`endpoint`, which also takes a name,
  `label`, `busy`, `max_seconds`, `into`, `mode`, `show_error`) stays here and every
  other one is a `transcribe/3` option, so a new option needs no change here. The
  task is `ai.dictation` unless `task:` says otherwise. Its `:audio_input` need
  also applies on the `/audio/transcriptions` path, where a speech-to-text model
  is `:unknown`: it passes, but "only verified models" refuses it until the endpoint
  declares audio. A failure is shown in the component, not flashed (`put_flash/3`
  in a live component never reaches the page), and `{:dictation_failed, id,
  reason}` goes only to a page with `show_error={false}`: a message a LiveView has
  no clause for crashes it. `{:dictated, …}` needs a clause on any page that defines
  `handle_info/2`, `into` or not. The recorder module is read from the
  `:audio_recorder` env at render (a module that does not exist there raises); a
  raise in the task reaches `Task`'s crash report, as in any `start_async`, whatever
  our own log line leaves out. `into` is the `PhoenixKitAIDictate` hook.
- Outputs of the Lab's One-shot tab: `input["outputs"]`, any mix of
  `"text"`, `"image"` and `"audio"` (`Experiments.outputs/1`; one stays
  on), and the text's format in `input["mode"]` (`Experiments.text_format/1`):
  free `text`, `json`, scores per criterion (`judge`) or `custom`
  (`input["format"]`, any instruction, sent after the system prompt as
  "Answer format: …"). JSON and scores are text alone: the page switches
  pictures and speech off for them, and back to free text when one is
  switched on. With Image on each model makes or edits pictures
  (`generate_image/3`, or `edit_image/4` with images attached; the system
  prompt, a custom format and the message as one prompt; other media are
  `skipped`, and so is a model whose catalogue says `image_output: :no`);
  with Text on too, an OpenRouter endpoint takes the chat path
  (`transport: :chat`, which `generate_image/3` now takes as well) so the
  model can write about what it made (`generate_image/3`'s result carries
  `:text` only when words came). With Audio on the answer is spoken: a
  speaking model (`Experiments.speaking_model?/1`, an id naming "audio":
  openai/gpt-audio, gpt-audio-mini) answers in one call in its own voice
  (`speak/3` with `answer: true`: its system prompt is the run's, not
  "read aloud"; text only, an attachment is `skipped`); any other model's
  answer is read aloud afterwards by `input["voice_model"]` (default
  `openai/gpt-audio-mini`) on the same connection, step `"<n>:voice"`, its
  cost added to the result's. A speech failure keeps the written answer and
  records `output_json["audio_error"]`. Clips and pictures are kept in the
  AI Lab library (`output_json["audio"]`, `["images"]`). A run saved
  before outputs were a set reopens and reruns as it was: `mode: "image"`
  is Image, `mode: "audio"` without `outputs` still reads the message
  aloud. Transcript is a fourth answer, alone (`mode: "transcript"`,
  `outputs: ["text"]`, the shape older runs kept): each model writes down
  every audio attachment with `transcribe/3`, one call per file, the costs
  added up (several files: each under its name in `output`, and in
  `output_json["files"]`; one that failed shows its reason there and the
  others are kept; the model has 5 minutes per file, 25 at most); `language` and `transport` (`"chat"`,
  `"transcriptions"`, empty for automatic) ride in the input, and the
  message is the instructions. With it on, the model pickers offer only
  what `Experiments.hears/2` does not rule out. The Lab
  has no dictation button: the operating system's own dictation types into
  any box for free. Picking JSON or Scores with an empty box fills it with
  an example to edit (a schema; the eight photography criteria as `Name:
  description` lines). Where attachments are read and pictures stored is
  the app env `:experiment_files` (default `Experiments.Files`; tests name
  a stand-in).
- Experiments (`PhoenixKitAI.Experiments`, AI → Lab): one message
  with any mix of images, audio (a file or a voice note), video and
  documents (`PhoenixKitAI.Parts` builds the content parts), sent to up to
  twelve endpoint + model pairs at once, each answering in its own task.
  Modes: text, JSON (an optional schema; the answers line up as a table by
  key, `table_keys/1`) and scores by criteria (`judge/4`, images and text
  only). No conversion of media: a model whose catalogue says `:no` for a
  kind is `skipped` with "Doesn't take audio" and not called; a provider's
  refusal is that model's `error`; the run always finishes. Calls are the
  `ai.playground` task of the person, tagged `run: "experiment:<uuid>"`,
  `step: "<position>"`, `cache: false`. `rerun/3` makes a child
  (`parent_uuid`) with changes, and the page shows each model's earlier
  answer under the new one. History: `list/1` (`q:` over label, note and
  message; `starred:`, `user:`), `update_meta/2`, `delete/2` (the files stay
  in the library; `files: true` moves the ones no other item names, by
  `file_uuid` or `marked_from`, to Storage's trash) and `delete_older/3`
  (the Lab's "Clean up": a person's own unstarred items not changed for N
  days). A file sent again after that comes out of the trash
  (`Files.revive/1`, in `run/2` and `send_turn/3`): the composer still holds
  a deleted item's files. The page lists everyone's experiments for an Owner and
  for `ai.view_usage` (who sees every request's content anyway), else one's
  own. Each model runs in a task of its own, not linked to the run
  (`async_stream_nolink`): a crash, exit or timeout is that model's error and
  the experiment always finishes; `finish_abandoned/1` (called when the page
  mounts) finishes experiments a restart left "running". A result names its
  usage row only once the row exists (`request_log_mode: :async`). What a
  file is to a model comes from its content type (`Parts.kind/1`), the one
  its part is built from. **An experiment keeps its prompt, files and
  answers whatever `capture_request_content` says**: keeping them is what a
  person asks for by running one (and the only point of the history); the
  journal gate does not reach here. Decide before release whether a site with
  capture off should have the history off too.
  A saved prompt can start the message (`f[prompt_uuid]`): its content and
  system prompt replace the two boxes, each `{{Variable}}` of either gets a
  box (`v[...]`), the filled text is what is sent, and `input["template"]`
  keeps the prompt uuid, the unfilled text and the values, so a reopened
  experiment shows the template again; a run counts one use of the prompt.
- `Lab.source_select/1` keeps a value that is no longer listed as a selected
  "No longer available" option. Without it the browser submits the first
  option, and any event of the form would move the chat to that provider.
- Chats (`Experiments.start_chat/2`, `send_turn/3`, `kind: "chat"`, the
  Lab's Conversation tab, turn by turn): one model per chat on the page
  (the engine still takes up to four, and older chats with several go on
  with each keeping its own conversation; comparing is One-shot's job).
  The model and speaking-model pickers are `Lab.model_row/1` /
  `Lab.speech_fields/1`: the endpoint first, then optionally another model
  from its connection's catalogue (`Capabilities.catalogue/1`, a
  `<datalist>` per endpoint, typing still allowed); speaking models are the
  catalogue's ids naming audio, the voices OpenAI's fixed list
  (`Lab.openai_voices/0`, no provider lists them). The recorder's finish
  button reads "Attach" (core's `send_label`).
  A message can be typed or a recording ("Record a voice message", sent
  as audio to models that take it). A reply is any mix of Text, Image and
  Audio (`input["outputs"]`, `Experiments.chat_outputs/1`; a chat saved
  with `input["reply_as"] == "voice"` reads as text and audio). Image: the
  image verbs take one prompt, so the conversation so far is written into
  it as text (`conversation_prompt/2`: "Person: … / You: …", then the last
  message); the pictures attached to the last message are edited, and with
  none the newest pictures the model made in the chat are read back from the library and
  edited ("now make it yellow"); with Text on too an OpenRouter endpoint
  takes the chat path and writes as well. The pictures are kept in the AI
  Lab library as the reply's `"images"`. Audio with a speaking model
  (`speaking_model?/1`) is one `speak/3` call with `answer: true` and the
  conversation as its text (an attachment is `skipped`); with any other
  model the written answer is read aloud by `input["voice_model"]`
  (default `openai/gpt-audio-mini`, `input["voice"]`), the clip kept as
  the reply's `"audio"` and its cost added to the reply's (a speech-only
  reader, ElevenLabs, reads in its endpoint's default voice: the voices
  offered are OpenAI's); a reply that
  could not be spoken keeps its text and says why (`"audio_error"`). A
  reply without words (a picture alone) is left out of the thread sent
  to a text model. Both tabs head their models with `Lab.models_head/1`:
  "New endpoint" (the form in a new tab) and the columns' names; the pages
  subscribe to the endpoints topic and reload the list on any change.
  **Auto** (`input["reply"] == "auto"`, `Experiments.auto?/1`; the page's
  default for a new chat, per message like the outputs): the model answers
  in words and makes a picture only when the message asks for one. A model
  whose catalogue says `image_output: :yes` is asked on the chat path for
  words and maybe a picture (`{:no_image_in_response, text}` is a words-only
  reply; its cost is not on the reply, the error names no row); any other
  model gets a `make_picture` tool (`tools:` on `complete/3`; a model whose
  catalogue says `tools: :no` just writes) and, when it calls it, the
  picture model (`input["picture_model"]`, default
  `google/gemini-2.5-flash-image`, not offered on the page: to draw with
  another model, switch the chat to it; on the same connection, step
  `"<n>:<turn>:picture"`) draws it, or changes the attached / last picture
  with `change_last`. The reply keeps `"drawn_by"` and `"picture_prompt"`,
  its cost is both calls', and the model's side of the conversation sent
  next time carries "(I made a picture: …)", so it knows what it drew.
  **Choose** (`"fixed"`) is the forced Text / Image mix above. The page no
  longer asks for spoken replies (a chat saved with Audio on still gets
  them): each reply with words has a speaker button reading it with the
  browser's own voice (`PhoenixKitAISpeak`, `speechSynthesis`; free, nothing
  sent). The header's model is a picker in a one-model chat
  (`Experiments.switch_model/3`: the result's endpoint and model and the
  chat's targets, refused `:busy` while a message is answered; the
  conversation so far goes to the new model); a reply by another model than
  the current one names it in its footer. A reply's footer names what came
  back.
  The page is one card (`Web.LabChat`): header (title, saved as it is
  typed, the model, the total), the conversation, and the message box with
  the Text / Image / Audio switches always beside it. Each message stores
  what its reply was asked to be (`"outputs"`, and `"voice_model"` /
  `"voice"` when given) over the chat's own `input["outputs"]`
  (`Experiments.turn_outputs/2`; `execute_turn/2` answers with the last
  message's settings), and each reply's footer names them. Pictures
  (`Lab.picture/1`) open in `Lab.lightbox/1` (Escape or the backdrop
  closes it; "Open alone" and "Download"; only a local or https address is
  shown); while a model works its place is `Lab.answer_skeleton/1`, shaped
  by the outputs asked for, and a kept picture's `"width"`/`"height"`
  (read from its bytes) hold its place before it loads.
  `input["turns"]` holds the messages (text and attachments); each model's
  result holds its replies in `output_json["replies"]`, each naming the
  message it answers (`"turn"`, read with `reply_to/2`), so an
  interrupted message leaves no gap. A message is claimed with one
  conditional UPDATE (`status` done → running), so a second send while the
  last is answered is `{:error, :busy}`. Each reply is a `complete/3` call
  with the model's thread so far (system prompt, every message, its own
  replies), tagged `run: "experiment:<uuid>"`, `step: "<position>:<turns>"`.
  The history's search reads the whole input as text (`input::text`), so it
  finds a chat's messages too.
- Live calls (the Lab's Conversation tab, Live; `Web.LabLive` around
  `Web.LiveTalk`, `Realtime.Talk`): a voice call with xAI's voice agent
  (`grok-voice-latest` unless the page names another model), one model,
  on an endpoint whose provider declares realtime voice. `Talk` connects
  with `Xai.Realtime.connect_realtime/1` and sends `session.update`
  (instructions, voice, `turn_detection: server_vad`, `audio/pcm` at
  24 000 Hz both ways); the microphone goes in as
  `input_audio_buffer.append`; the agent's events become `{:talk, …}`
  messages to the page (`Talk.translate/1`: audio pieces, the reply's
  words as they come and when done, the person's words transcribed — `""` for
  speech without words, so the page drops its stretch of the microphone —,
  speech started, errors). The `xai` client reconnects by itself, to a session
  that never got `session.update`: a second `session.created` ends the call. The words are page content sent to the page's own
  process, the exception the `Dictate` message already is. Each call is a
  chat with `input["live"]` (`Experiments.start_live/2`): the person's words
  are messages (`record_heard/2`, `"spoken": true`), the agent's are its
  replies (`record_said/2`; one before anyone spoke is turn -1, a second
  answer to the same message is added to the first). The audio of both
  sides is kept in the AI Lab library: each message's clip in its
  `attachments`, each answer's in `"audio"` (`"more_audio"` after an
  interruption); the call is drawn in the chat card, and its cost adds up
  on the conversation (`add_live_cost/2`). xAI bills the call by the minute: the page writes a usage row
  (`request_type: "realtime"`, task `ai.playground`, `run: "experiment:<uuid>"`,
  step `live`, `call_seconds`, `price_per_minute`, `cost_source: "rate"`) for
  each 15 seconds while the call lasts and for the rest when it ends, priced
  at `:realtime_price_per_minute` (default `"0.08"`, xAI's at the time of
  writing). The spend caps and the task's limits (`check_spend/2` with
  `task: "ai.playground"`) are asked before the call starts and after each
  15 seconds; a reached cap refuses the call or ends it with the cap's
  message. Tried against xAI itself on 2026-12-20 (`api.x.ai`, `grok-voice-latest`):
  `session.updated`, speech started, the person's words transcribed, the
  agent's words and audio (the field names above) all as expected.
- Located answers: `detect_regions/4`, `check_statements/4`,
  `describe_image/3` with `regions:` and `extract_text/3` with
  `boxes: true` return `PhoenixKitAI.Box` structs. Boxes are asked for as
  `[ymin, xmin, ymax, xmax]` on 0–1000 and read in the format the
  *answering* model writes (`Box.format_for/2`) — never guessed from the
  numbers; an unusable box is dropped and counted (`dropped_regions`), not
  repaired. The new verbs are `describe_image/3` with their own prompt and
  schema (same gate, task needs, cache, row), so a new located verb is a
  prompt + schema in `Images.Regions`, not a new call path.
  `vision_batch/3` runs any of them over many items with a status per item
  (`:ok` / `:error` / `:unparsed` / `:skipped`) and stops on `budget:` or
  on a refusal every later item would hit (`VisionBatch`'s fatal list).
  Every vision result carries `:cost` — the row's (`log_usage/1` hands it
  back in async mode too), zero on a cache hit (`hit_value/3`). An unparsed
  vision answer's row carries `metadata.unparsed: true` (a chat call's does
  not), and its cost reaches `vision_batch/3`'s budget through the process
  dictionary (`take_unparsed_cost/0`, same process). The new schemas carry
  no `minimum` / `maximum`: Anthropic's strict mode refuses them. The verbs, formats,
  measured model behaviour and what stays in a host app:
  `dev_docs/guides/image-processing.md` ("Locating and comparing").
- A verb that reads a vision answer by key says so with the internal
  `json_object:` option (`true`, or a key naming a list), set by `extract_text/3`,
  `detect_regions/4` and `regions:`; an answer of another shape is
  `{:no_json_in_response, _}`, never a raise after a paid call. `finish_reason`
  `"content_filter"` (`Completion.filtered?/1`, a 200) is `{:content_policy, _}`
  and a text answer with no text `:empty_response`, each billed and logged through
  `:on_no_json`. A new such error joins `Images.billed_answer?/1`, or the call
  gets a second, zero-cost row.
- Vision answers cut off at the output limit (`Completion.truncated?/1`:
  `finish_reason` `"length"` / `"max_tokens"`): a JSON request — vision or
  chat — is `{:error, {:output_truncated, text}}` (billed; a vision row is
  marked `unparsed` + `truncated`), a text answer carries `truncated: true`.
  `fallback_models:` on `describe_image/3` / `extract_text/3` (and the
  verbs built on them) re-runs the whole verb with the next `model:` only
  for `fallback_reason?/1` errors — never a refusal, a key or balance error
  or an input error — and lists failed attempts in `:fallbacks` (tags only,
  no provider text); it is not part of the cache key. Vision calls pass
  `safety_errors: true` to `Completion.chat_completion/3`, so a 400/403/422
  safety refusal is `{:content_policy, _}` there as in the image adapters;
  plain chat keeps `{:api_error, status}` (its retry rules depend on it).
  A model id the provider does not serve (OpenRouter's 400 "not a valid
  model ID", a 404 "model … not found / does not exist") is
  `:model_not_found` for every call (`ProviderError.class/2`). A fallback that
  is itself refused (`:model_not_found`, `{:model_unfit, _}`,
  `{:model_unverified, _}`) moves on to the next, and with none left the
  verb returns the first model's error, so one retired fallback cannot stop
  a batch.
  `vision_batch(group: n)` (describe only) packs plain items into one call
  with a per-item answer schema and an equal cost share. A group refused on
  its input (`input_error?/1`, before any provider call) runs its items alone,
  so one bad image fails one item; a model's item number of 0 means it counts
  from 0, unless a number reaches the group's size, and then the 0 is an extra
  entry (`Regions.counts_from_zero?/2`, which `check_statements/4` reads `n` by).
  `check_statements/4`: `:contradicted` without an image is reported
  `:insufficient` (`downgraded:`); `confirm:` re-asks the contradicted
  statements and keeps only agreed ones.
- Image processing is provider-neutral by construction: callers name an
  endpoint and operations, adapters own the HTTP shape, and options are
  fitted to the model's published capabilities before anything is sent —
  `dev_docs/guides/image-processing.md`.

## Content-Security-Policy

The module works under a host policy that allows inline code by nonce only
(`script-src 'self' 'nonce-…'; style-src 'self' 'nonce-…'`); core's guide is
`guides/content-security-policy.md`. It renders no inline `<script>` /
`<style>` and no inline event handler, and its bundle creates neither.

- No inline event handlers (`onclick=`, `onerror=` …), in markup or in HTML a
  hook builds: no nonce covers an attribute. Use a `phx-` binding or a hook in
  `priv/static/assets/phoenix_kit_ai.js`. The bundle reaches the browser
  through the host's `:phoenix_kit_js_sources` compiler.
- Keep executable scripts in the hook bundle. A new inline `<style>` carries
  the page's nonce: `nonce={PhoenixKitWeb.CSP.nonce(:style)}`, called directly
  (the core floor has it; `nil` when the host sets no nonce). The module has
  no caller yet. Never put a nonce into a cached body or an e-mail.
- A `<style>` the bundle creates is stamped before insertion:
  `window.PhoenixKitInternals && window.PhoenixKitInternals.adoptStyle && window.PhoenixKitInternals.adoptStyle(el)`.
- The Playground needs more than script and style sources from a host that
  starts from `default-src 'self'`: `img-src data:` for the edited-image
  preview (and the provider's origin when it answers with a URL),
  `img-src blob:` for the upload thumbnails (LiveView's `<.live_img_preview>`
  uses an object URL), `media-src data:` for playing a speech-to-text clip
  back. Without them only that preview fails.
- `test/csp_inline_tags_test.exs` guards the inline tags, the handlers and the
  bundle. Inline `style="…"` attributes are not covered, and the module has
  none.

## Versioning & releases

SemVer. The version is single-sourced in `mix.exs` (`@version`); `version/0`
reads it at compile time and the behaviour test asserts against
`Mix.Project.config()[:version]`, so nothing else needs bumping.

Release procedure (the steps the maintainer runs):

1. Bump `@version` in `mix.exs`; add a `CHANGELOG.md` entry headed `## x.y.z - YYYY-MM-DD`.
2. `mix precommit` clean.
3. Commit (`"Bump version to x.y.z"`) and push; verify the push landed.
4. `mix hex.publish`.
5. Tag, matching the form of the newest existing tag (`git tag --sort=-creatordate | head -1` shows it), and push the tag.
6. GitHub release via `gh release create` if the repo does those (`gh release list` shows whether it does).

Tags are immutable pointers: never tag before the commit is pushed and the
publish has succeeded.

## Pull requests & commits

- Commit messages start with an action verb (`Add`, `Update`, `Fix`, `Remove`, `Merge`). 
- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

`dev_docs/pull_requests/README.md` describes the layout in this repo. A PR
folder with no `FOLLOW_UP.md` means "not triaged yet"; a stub file is what
"triaged, no findings" looks like.

## TODOs

- `transcribe/3` follow-ups: `fallback_models:` as on the vision verbs; a
  per-second price for speech-to-text models that report no cost (whisper
  rows have a nil cost, like TTS before `TtsPricing`); timestamps and
  segments (`verbose_json`). Trigger: the first consumer that needs one.
- Not built, each a self-contained PR when a host needs it: a pluggable
  persistent cache backend behind `RequestCache` (ETS stays L1) with
  single-flight on a miss; budget reservations shared between nodes (today
  each node counts its own calls in flight); task limits per `subject_key`
  (the spend caps have it); per-source /
  per-user *rate* limits (per-key concurrency exists: `PhoenixKitAI.Limiter`;
  spend caps are too coarse against a scrape); retries and the limiter for the
  image adapters (`Providers.HTTP` — today they cover chat, embeddings and TTS only); one `%Result{}` struct
  across verbs instead of provider-shaped maps; streaming chat/TTS with
  cancellation and an async (Oban) mode for slow verbs; provider-neutral
  tool calling; pre- and post-dispatch policy hooks for tenancy and
  redaction; usage rows (and a spend cap) for the realtime text-to-speech
  session (`Realtime.Session`; the live call has both).
- Image layer follow-ups, in rough order of value:
  async execution (an Oban worker with progress and cancellation for
  batch jobs); retries with backoff and idempotent replay on top of the
  `idempotency_key` already recorded; per-tenant cost ceilings and a
  `dry_run` price estimate; input roles (`subject` / `reference` / `mask`)
  instead of positional inputs once a second provider takes masks;
  media normalisation (EXIF rotation, colour profiles) before dispatch.
  Trigger: the first consumer that batches, or a second mask-capable
  provider.
- `PhoenixKitAI.Completion` is both the bottom of the stack (`url/2`,
  `handle_error_status/3`, `decode_image_url/1`) and the top (the image
  verbs delegating to adapters). Split the shared helpers into
  `PhoenixKitAI.Providers.Shared` and leave `Completion` the chat /
  embeddings / TTS client. Trigger: the next provider adapter, or the next
  time a compile-time cycle bites. `Providers.BedrockConverse` was that
  next adapter and leans on `Completion.normalize_message/1`,
  `decode_image_url/1`, `anthropic_sampling?/1` and `url/2` while
  `Completion` calls it back; the split was left for its own change.
- `PhoenixKitAI.Images.ImageModels` caches in `:persistent_term`; an ETS
  table with single-flight refresh would avoid the global GC on refills
  and unbounded key growth across endpoints. Trigger: more than a handful
  of image endpoints per install.
- The SSRF policy in `Providers.HTTP` resolves hostnames at check time;
  DNS rebinding between check and connect is out of its reach. Trigger:
  an install that cannot firewall egress.
- No automated `mix test` run (`precommit` stops at dialyzer; no CI
  workflow) — PR #21's open item, waiting on a policy call.

- Review sweep of 2026-11-05, recorded and not changed (each PR's
  `FOLLOW_UP.md`): `latency_ms` includes the limiter's wait and retry backoff
  (#54); a run killed mid-way leaves no audit entry for the chunks it committed
  (#57); a picked connection that becomes usable starts no model fetch (#55);
  Mistral's top-level error shape and xAI's out-of-money body (#53), which
  `ProviderError` adds only once documented. Anthropic's credit-balance 400
  is the one exception (#66): not on its error pages, the wording quoted in
  anthropics/anthropic-sdk-typescript#618 and
  anthropics/anthropic-sdk-python#1646, matched only on a 400 and at the
  start of the message.
- `metadata.error_reason` is stored via `inspect/1` in `log_failed_request/7`
  and `log_failed_embedding_request/5`. A raw `reason` value would filter better
  through JSONB, but no consumer filters on it yet. Trigger: the first consumer
  that needs to query it — and then update the assertion pinning
  `"{:connection_error, :nxdomain}"` in
  `test/phoenix_kit_ai/completion_coverage_test.exs`.
- `TtsPricing`'s per-provider rate table is hand-maintained; no TTS provider
  reports cost in its response. Trigger: any provider price change, or a cost
  figure that has to be billing-accurate rather than indicative.
