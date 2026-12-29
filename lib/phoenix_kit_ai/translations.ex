defmodule PhoenixKitAI.Translations do
  @moduledoc """
  Orchestration for AI-driven translation — the shared layer every
  feature module enqueues against instead of re-implementing its own
  context + worker.

  Pairs with:

  - `PhoenixKitAI.Translation` — the engine (the AI call + parse).
  - `PhoenixKitAI.Translatable` — the per-module adapter behaviour.
  - `PhoenixKitAI.TranslateWorker` — the generic Oban worker this
    module enqueues.

  ## What a consumer does

  1. Implement a `Translatable` adapter and register it by exporting
     `ai_translatables/0` from its kit module (a plain function, not a
     `PhoenixKit.Module` callback).
  2. From a form LV: `subscribe/1`, then on a button click call
     `enqueue/1` (or `enqueue_all_missing/2`), and react to the
     `{:ai_translation, event, payload}` messages.

  Everything else — the AI call, parsing, persistence (via the adapter),
  retry policy, broadcasts, and the unified audit log — is shared.

  ## Status messages

  The worker broadcasts `{:ai_translation, event, payload}` where `event`
  is `:translation_started | :translation_completed | :translation_failed`.
  `payload` always has `:resource_type`, `:resource_uuid`, `:source_lang`,
  `:target_lang`. `:translation_completed` adds `:fields` (the translated
  `%{field => text}` map, possibly empty); `:translation_failed` adds
  `:reason`, a `{category, detail}` pair of short static strings (`detail`
  may be `nil`) — never the raw failure term, which can wrap the translated
  text or a whole provider response.

  ## Pinned to the source they were made from

  Every translation the worker persists is pinned to the source it was made
  from: a hash of the source fields it sent (`source_hash/1`), or the hash
  the host passed to `enqueue/1` as `source_hash:` — the natural key of a
  host that holds one, a crawler's hash of the page text. The adapter gets it
  as `put_translation/4`'s `:source_hash` option (to store with the row, if it
  likes), and this module keeps it in `PhoenixKitAI.ContentHashes` under the
  namespace `"ai.translation:<resource_type>"`. After a re-crawl,
  `stale?/5` asks whether one language's translation was made from other
  source text, `stale_languages/4` lists every such language, so a stale
  Russian page is found rather than kept:

      current = PhoenixKitAI.Translations.source_hash(adapter.source_fields(page, "en"))

      for lang <- PhoenixKitAI.Translations.stale_languages("page", page.uuid, current),
          do: PhoenixKitAI.Translations.enqueue(%{params | target_lang: lang, source_hash: current})

  A translation made before pins existed, or written outside the worker
  without `pin_translation/5`, has no pin: `stale?/5` answers `:unknown`.
  Pins follow `resource_scope:` (`scope:`), so each scope has its own.
  """

  import Ecto.Query

  require Logger
  alias PhoenixKit.PubSub.Manager, as: PubSubManager
  alias PhoenixKit.Settings
  alias PhoenixKitAI.ContentHash
  alias PhoenixKitAI.ContentHashes
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.ObanQuery
  alias PhoenixKitAI.Request
  alias PhoenixKitAI.TranslateWorker

  # Job states that mean "already covered" for de-dup. Deliberately excludes
  # `:suspended` — it's missing from the `oban_job_state` enum on some hosts
  # and referencing it in a query raises `22P02` (see TranslateWorker docs).
  @incomplete_states ~w(available scheduled executing retryable)

  @endpoint_setting_key "ai_translation_endpoint_uuid"
  @prompt_setting_key "ai_translation_prompt_uuid"
  @glossary_setting_key "ai_translation_glossary"
  # `PhoenixKitAI` derives a prompt's slug from its name on create
  # (`Slug.slugify/1`, overriding any passed `:slug`) and keeps it on a rename,
  # so the slug here MUST equal `slugify(@prompt_name)` or the idempotency
  # lookup never matches and every `ensure_default_prompt/0` re-attempts the
  # create. An admin who renames the shared prompt keeps it found.
  @prompt_name "PhoenixKit Translate Content"
  @prompt_slug "phoenixkit-translate-content"
  @topic "phoenix_kit:ai_translation"

  # Keep these calls guarded so an unavailable or partially-started AI runtime
  # degrades to "translation unavailable" instead of crashing host UI code.
  @compile {:no_warn_undefined,
            [
              {PhoenixKitAI, :enabled?, 0},
              {PhoenixKitAI, :list_endpoints, 1},
              {PhoenixKitAI, :get_endpoint, 1},
              {PhoenixKitAI, :list_prompts, 1},
              {PhoenixKitAI, :get_prompt_by_slug, 1},
              {PhoenixKitAI, :create_prompt, 1},
              {PhoenixKitAI, :create_prompt, 2}
            ]}

  # ── Availability + configuration ─────────────────────────────────

  @doc """
  Is AI translation usable right now? `PhoenixKitAI` loaded + enabled +
  at least one enabled endpoint configured. Hosts gate the UI on this.
  """
  @spec available?() :: boolean()
  def available? do
    function_exported?(PhoenixKitAI, :ask_with_prompt, 4) and
      safe_ai(fn -> PhoenixKitAI.enabled?() end, false) and
      list_endpoints() != []
  end

  @doc """
  Configured AI endpoints as `[{uuid, name}]`, those that cannot chat left
  out (a speech-only provider, an embedding model): a translation asked of
  one fails every time. Empty when unavailable.
  """
  @spec list_endpoints() :: [{String.t(), String.t()}]
  def list_endpoints do
    safe_ai(fn -> if PhoenixKitAI.enabled?(), do: endpoint_options(), else: [] end, [])
  end

  # Every page: filtered after paging, a first page of embedding endpoints
  # would leave nothing and turn translation off for the whole install.
  defp endpoint_options do
    {endpoints, total} = PhoenixKitAI.list_endpoints(enabled: true, page_size: 200)

    for e <- all_endpoints(2, total, endpoints),
        Endpoint.kind(e) not in [:tts, :embedding],
        do: {e.uuid, e.name}
  end

  defp all_endpoints(page, total, acc) do
    {endpoints, _} = PhoenixKitAI.list_endpoints(enabled: true, page: page, page_size: 200)
    acc = acc ++ endpoints

    if endpoints == [] or length(acc) >= total,
      do: acc,
      else: all_endpoints(page + 1, total, acc)
  end

  @doc "Configured AI prompts as `[{uuid, name}]`. Empty when unavailable."
  @spec list_prompts() :: [{String.t(), String.t()}]
  def list_prompts do
    safe_ai(fn -> if PhoenixKitAI.enabled?(), do: prompt_options(), else: [] end, [])
  end

  defp prompt_options do
    case PhoenixKitAI.list_prompts(enabled: true) do
      {prompts, _} -> Enum.map(prompts, &{&1.uuid, &1.name})
      prompts when is_list(prompts) -> Enum.map(prompts, &{&1.uuid, &1.name})
    end
  end

  @doc """
  Default endpoint UUID for the translation modal's pre-selection.

  Resolution order:
  1. The explicit `#{@endpoint_setting_key}` setting (an admin override), if set.
  2. The endpoint of the most recent **successful chat request** in the AI
     history (`phoenix_kit_ai_requests`) whose endpoint is still enabled — i.e.
     "whatever you used last", respected even if it's a reasoning model.
  3. With no history, a smart pick: the first enabled **non-reasoning chat**
     endpoint (a standard model is recommended for translation — reasoning
     models break the `---FIELD---` structured-response parser).
  4. The first enabled endpoint, else nil.
  """
  @spec default_endpoint_uuid() :: String.t() | nil
  def default_endpoint_uuid do
    blank_to_nil(Settings.get_setting(@endpoint_setting_key)) ||
      last_used_endpoint_uuid() ||
      preferred_endpoint_uuid() ||
      first_endpoint_uuid()
  end

  @doc """
  The endpoint an unattended run (the translation sweep) translates with,
  or why there is none.

  Unlike `default_endpoint_uuid/0`, which preselects a modal an operator
  then confirms, nobody looks at this choice before it spends money, so:

  - the "most recently used" step is left out — one Playground try of an
    expensive model must not make it the endpoint for all background
    translation;
  - an explicit `#{@endpoint_setting_key}` setting is binding: when the
    endpoint it names is gone or disabled the answer is
    `{:error, :not_found | :disabled}`, never a quiet switch to another
    endpoint;
  - with the setting unset, the first enabled non-reasoning chat endpoint
    is used, else the first enabled endpoint, else `{:error, :not_configured}`.
  """
  @spec unattended_endpoint_uuid() ::
          {:ok, String.t()} | {:error, :not_configured | :not_found | :disabled}
  def unattended_endpoint_uuid do
    case blank_to_nil(Settings.get_setting(@endpoint_setting_key)) do
      nil -> first_usable_endpoint()
      uuid -> configured_endpoint(uuid)
    end
  end

  defp first_usable_endpoint do
    case preferred_endpoint_uuid() || first_endpoint_uuid() do
      nil -> {:error, :not_configured}
      uuid -> {:ok, uuid}
    end
  end

  defp configured_endpoint(uuid) do
    case safe_ai(fn -> PhoenixKitAI.get_endpoint(uuid) end, nil) do
      %Endpoint{enabled: true} -> {:ok, uuid}
      %Endpoint{} -> {:error, :disabled}
      _ -> {:error, :not_found}
    end
  end

  defp first_endpoint_uuid do
    case list_endpoints() do
      [{uuid, _name} | _] -> uuid
      [] -> nil
    end
  end

  # Endpoint of the most recent successful chat request whose endpoint is still
  # enabled. Fails open (nil) on ANY query error — e.g. a missing/old
  # `phoenix_kit_ai_requests` table raises `Postgrex.Error`, which `safe_ai`
  # does NOT rescue — so the rescue lives here and mirrors `job_in_flight?`.
  defp last_used_endpoint_uuid do
    repo = PhoenixKit.RepoHelper.repo()

    from(r in Request,
      join: e in assoc(r, :endpoint),
      where: r.status == "success" and r.request_type == "chat" and e.enabled == true,
      order_by: [desc: r.inserted_at],
      limit: 1,
      select: r.endpoint_uuid
    )
    |> repo.one()
  rescue
    _ -> nil
  end

  # First enabled chat endpoint that is NOT a reasoning ("thinking") model.
  defp preferred_endpoint_uuid do
    safe_ai(fn -> if PhoenixKitAI.enabled?(), do: first_standard_chat_uuid(), else: nil end, nil)
  end

  defp first_standard_chat_uuid do
    {endpoints, _} = PhoenixKitAI.list_endpoints(enabled: true)

    with %{uuid: uuid} <- Enum.find(endpoints, &standard_chat_endpoint?/1), do: uuid
  end

  # A standard (non-reasoning) chat endpoint. Reasoning ("thinking") models break
  # the `---FIELD---` structured-response parser, so they're skipped here.
  defp standard_chat_endpoint?(endpoint),
    do: Endpoint.kind(endpoint) == :chat and not reasoning_model?(endpoint)

  defp reasoning_model?(%{reasoning_enabled: true}), do: true
  defp reasoning_model?(_), do: false

  @doc "Default prompt UUID: the `#{@prompt_setting_key}` setting, else the shared `#{@prompt_slug}` prompt, else nil."
  @spec default_prompt_uuid() :: String.t() | nil
  def default_prompt_uuid do
    case blank_to_nil(Settings.get_setting(@prompt_setting_key)) do
      nil -> shared_prompt_uuid()
      uuid -> uuid
    end
  end

  defp shared_prompt_uuid do
    safe_ai(
      fn ->
        case PhoenixKitAI.get_prompt_by_slug(@prompt_slug) do
          nil -> nil
          prompt -> prompt.uuid
        end
      end,
      nil
    )
  end

  @doc """
  The terminology glossary to hand the model for `target_lang`, or `nil`.

  Resolution, per-language setting first:

  1. `#{@glossary_setting_key}_<target_lang>` — e.g.
     `#{@glossary_setting_key}_de-DE`. Wins outright when non-blank.
  2. `#{@glossary_setting_key}` — one glossary shared by every target
     language. A table with a column per language belongs here.

  Override, NOT concatenation: an operator who sets the per-language key
  sees exactly that text reach the model, with nothing appended from the
  global key behind their back.

  This is plain text, not a structured term list. Whatever an operator
  stores is passed through verbatim into the prompt's `{{Glossary}}` slot
  — a Markdown table, a bullet list or prose all work, because the
  consumer is a language model, not a parser. The value is NOT validated
  or size-capped here:
  it is operator-authored configuration, and it is spent as prompt
  tokens on every translation call, so its length is the operator's
  cost decision to make.

  Returns `nil` (never `""`) when neither key holds anything, so callers
  can pattern-match on absence.
  """
  @spec glossary(String.t() | nil) :: String.t() | nil
  def glossary(target_lang \\ nil) do
    language_glossary(target_lang) || blank_to_nil(Settings.get_setting(@glossary_setting_key))
  end

  @doc """
  The settings key holding the glossary for `target_lang`, or the shared
  one when `nil`. Exposed so host UI and tests address the same key this
  module reads instead of rebuilding the string.
  """
  @spec glossary_setting_key(String.t() | nil) :: String.t()
  def glossary_setting_key(target_lang \\ nil)

  def glossary_setting_key(nil), do: @glossary_setting_key

  def glossary_setting_key(target_lang) when is_binary(target_lang),
    do: "#{@glossary_setting_key}_#{target_lang}"

  defp language_glossary(nil), do: nil

  defp language_glossary(target_lang) when is_binary(target_lang) do
    blank_to_nil(Settings.get_setting(glossary_setting_key(target_lang)))
  end

  @doc "Is the shared default translation prompt already provisioned?"
  @spec default_prompt_exists?() :: boolean()
  def default_prompt_exists? do
    safe_ai(fn -> PhoenixKitAI.get_prompt_by_slug(@prompt_slug) != nil end, false)
  end

  @doc """
  Idempotently provision the shared translation prompt. Returns
  `{:ok, prompt}` (existing or freshly created) or `{:error, reason}`.
  `{:error, :ai_not_installed}` when the plugin is unavailable.
  """
  @spec ensure_default_prompt() :: {:ok, struct()} | {:error, term()}
  def ensure_default_prompt do
    if function_exported?(PhoenixKitAI, :ask_with_prompt, 4) do
      safe_ai(fn -> do_ensure_prompt() end, {:error, :ai_not_installed})
    else
      {:error, :ai_not_installed}
    end
  end

  defp do_ensure_prompt do
    case PhoenixKitAI.get_prompt_by_slug(@prompt_slug) do
      nil -> create_or_reread_prompt()
      prompt -> {:ok, prompt}
    end
  end

  defp create_or_reread_prompt do
    case PhoenixKitAI.create_prompt(default_prompt_attrs()) do
      {:ok, prompt} -> {:ok, prompt}
      # Lost a create race (or the slug/name was taken concurrently) — re-read by
      # slug. Since @prompt_slug == slugify(@prompt_name), the row the racing
      # caller inserted is now findable.
      {:error, %Ecto.Changeset{}} -> reread_prompt_by_slug()
    end
  end

  defp reread_prompt_by_slug do
    case PhoenixKitAI.get_prompt_by_slug(@prompt_slug) do
      nil -> {:error, :prompt_unavailable}
      prompt -> {:ok, prompt}
    end
  end

  # `{{Glossary}}` renders the operator-configured terminology block, or
  # nothing at all when none is configured (`Translation.build_variables/4`
  # binds the heading together with the body for exactly that reason). It
  # is provisioned here only for installs created from this point on:
  # `do_ensure_prompt/0` above creates the shared prompt and never rewrites
  # an existing one, deliberately — this prompt is editable in the prompts
  # admin UI, and silently overwriting an operator's edit to introduce a
  # slot would be worse than leaving it out. An existing install adds the
  # `{{Glossary}}` line to its own prompt when it wants the feature; until
  # then the bound variable is simply unused.
  #
  # SourceFields includes exactly the fields the adapter supplies, including
  # custom names. Fixed per-field slots left absent fields unbound, provoking
  # placeholder commentary, and omitted custom fields from the model's input.
  defp default_prompt_attrs do
    %{
      slug: @prompt_slug,
      name: @prompt_name,
      description: "Shared PhoenixKit prompt for translating resource fields between languages.",
      content: default_prompt_content()
    }
  end

  @doc false
  # Exposed (doc-false) so a test can pin the template's slots — the
  # `{{Glossary}}` one in particular — without a live database. The wiring
  # between "the engine binds this variable" and "the shipped prompt has a
  # slot for it" is otherwise untested: both halves can look right while
  # the feature reaches no model at all.
  @spec default_prompt_content() :: String.t()
  def default_prompt_content do
    """
    You are translating fields of a content resource from {{SourceLanguage}} to {{TargetLanguage}}.

    RULES:
    - Preserve formatting exactly (line breaks, spacing, Markdown if present).
    - Do NOT translate text inside code blocks, inline code, or URLs.
    - Translate naturally and idiomatically — match the tone of the source.
    - Keep any HTML tags and special syntax unchanged.
    - Preserve literal template placeholders inside field values.
    - Keep Markdown headings inside their field; never turn them into extra field markers.
    - Output ONLY the structured markers below — no commentary, no preface, no closing remarks.

    {{Glossary}}

    OUTPUT FORMAT — for each field in the SOURCE section below,
    repeat its marker exactly once, followed by the translation:

        ---<FIELD_MARKER>---
        [translated value]

    Example:

        ---NAME---
        <translated name>

        ---DESCRIPTION---
        <translated description>

    === SOURCE ===

    {{SourceFields}}
    """
  end

  # ── PubSub ───────────────────────────────────────────────────────

  @doc "The global AI-translation status topic."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Per-resource AI-translation status topic."
  @spec topic(String.t(), String.t()) :: String.t()
  def topic(resource_type, resource_uuid)
      when is_binary(resource_type) and is_binary(resource_uuid),
      do: "#{@topic}:#{resource_type}:#{resource_uuid}"

  @doc "Subscribe to the global translation topic."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: PubSubManager.subscribe(@topic)

  @doc "Subscribe to a single resource's translation topic."
  @spec subscribe(String.t(), String.t()) :: :ok | {:error, term()}
  def subscribe(resource_type, resource_uuid),
    do: PubSubManager.subscribe(topic(resource_type, resource_uuid))

  @doc false
  # Called by `TranslateWorker` to fan an event out. The FULL payload (incl.
  # the translated `fields`) goes ONLY to the per-resource topic — that's the
  # one the form LV subscribes to and patches its changeset from. The global
  # topic + any adapter-supplied topics get a content-free SUMMARY (everything
  # but `:fields`), so translated resource text is never fanned out to broad
  # topics a monitor/dashboard might subscribe to (payload-minimal rule).
  def broadcast(event, payload, extra_topics \\ []) do
    summary = {:ai_translation, event, Map.drop(payload, [:fields])}

    case payload do
      %{resource_type: t, resource_uuid: u} when is_binary(t) and is_binary(u) ->
        PubSubManager.broadcast(topic(t, u), {:ai_translation, event, payload})

      _ ->
        :ok
    end

    PubSubManager.broadcast(@topic, summary)
    Enum.each(extra_topics, &PubSubManager.broadcast(&1, summary))
    :ok
  end

  # ── Missing-language helper ──────────────────────────────────────

  @doc """
  Given the enabled base language codes, the primary code, and the langs
  that already have a translation, return the still-missing base codes
  (primary excluded — it's the source, never a target).
  """
  @spec missing_languages([String.t()], String.t(), [String.t()]) :: [String.t()]
  def missing_languages(enabled_codes, primary_code, existing_langs)
      when is_list(enabled_codes) and is_list(existing_langs) do
    existing = MapSet.new(existing_langs)

    Enum.filter(enabled_codes, fn code ->
      code != primary_code and not MapSet.member?(existing, code)
    end)
  end

  # ── Enqueue ──────────────────────────────────────────────────────

  @type enqueue_params :: %{
          required(:resource_type) => String.t(),
          required(:resource_uuid) => String.t(),
          required(:endpoint_uuid) => String.t(),
          required(:prompt_uuid) => String.t(),
          required(:source_lang) => String.t(),
          required(:target_lang) => String.t(),
          optional(:actor_uuid) => String.t() | nil,
          optional(:resource_scope) => String.t() | nil,
          optional(:source_hash) => String.t() | nil
        }

  @doc """
  Enqueue one translation job for a single `(resource, target_lang)`.

  `source_hash` (optional) pins the translation to the host's own hash of the
  source (1–100 bytes of UTF-8 text without NUL). Without it the
  worker pins a hash of the fields it sent.

  Returns `{:ok, %{conflict?: boolean}}` (`conflict?: true` when an
  identical job is already in flight) or `{:error, reason}` on a malformed
  input map.
  """
  @spec enqueue(map()) :: {:ok, %{conflict?: boolean()}} | {:error, term()}
  def enqueue(%{} = params) do
    with :ok <- validate(params, full_required()) do
      enqueue_once(params)
    end
  end

  def enqueue(_other), do: {:error, {:invalid, :not_a_map}}

  # Check and insert as ONE step per (resource, scope, target language).
  #
  # They used to be two: "is a job in flight?" and then the insert, with
  # nothing between them. A double click, or the same page open in two tabs,
  # ran both checks before either insert and queued the translation twice —
  # two model calls billed for one result, and the second overwriting the
  # first.
  #
  # A transaction-level advisory lock on the job's identity closes the gap:
  # the second caller waits for the first to commit, then sees its job and
  # answers `conflict?: true`. The lock is released with the transaction, so
  # there is nothing to clean up, and callers for OTHER resources or languages
  # hash to other keys and do not wait. `Oban.insert/1` joins the transaction
  # because it runs through the same repo in the same process.
  #
  # Still fails open: if anything under the lock raises, the check and the
  # insert are tried once more without it — a rare duplicate is better than a
  # translation that silently never runs.
  defp enqueue_once(params) do
    repo = PhoenixKit.RepoHelper.repo()

    # Inside a caller's transaction (a host queuing many jobs in one, or the
    # Ecto sandbox in a test) this takes no lock and opens no transaction of its own: a lock taken
    # there would be held until the caller commits, and a failed statement
    # or a rollback here would poison the caller's whole transaction. Such a
    # caller is one process working through a list, not two people clicking.
    if repo.in_transaction?() do
      check_then_insert(params)
    else
      enqueue_locked(repo, params)
    end
  end

  defp enqueue_locked(repo, params) do
    repo.transaction(fn ->
      lock_identity!(repo, params)

      case check_then_insert(params) do
        {:ok, outcome} -> outcome
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  rescue
    error ->
      Logger.warning(
        "[PhoenixKitAI.Translations] enqueue failed under its lock, retrying without it: " <>
          Exception.message(error)
      )

      check_then_insert(params)
  end

  defp check_then_insert(params) do
    if job_in_flight?(params), do: {:ok, %{conflict?: true}}, else: insert_job(params)
  end

  defp lock_identity!(repo, params) do
    identity =
      Enum.join(
        [
          "phoenix_kit_ai:translate",
          value_for(params, :resource_type),
          value_for(params, :resource_uuid),
          normalize_scope(value_for(params, :resource_scope)) || "",
          value_for(params, :target_lang)
        ],
        "|"
      )

    repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [identity])
  end

  defp insert_job(params) do
    case params |> to_args() |> TranslateWorker.new() |> Oban.insert() do
      {:ok, _job} -> {:ok, %{conflict?: false}}
      {:error, reason} -> {:error, reason}
    end
  end

  # App-level uniqueness: is there already a non-terminal TranslateWorker job
  # for this (resource_type, resource_uuid, resource_scope, target_lang)? Fails
  # open (returns false → proceed with insert) on any query error.
  #
  # `resource_scope` is part of the identity so two slices of the same resource
  # (e.g. version 1 and version 2) get independent jobs. A `nil` scope matches
  # `->>` returning NULL, which covers BOTH a JSON null and an absent key — so
  # an unscoped/legacy job and a `nil`-scope job dedup against each other.
  defp job_in_flight?(params) do
    repo = PhoenixKit.RepoHelper.repo()
    type = value_for(params, :resource_type)
    uuid = value_for(params, :resource_uuid)
    target = value_for(params, :target_lang)
    scope = normalize_scope(value_for(params, :resource_scope))

    query =
      from(j in "oban_jobs",
        where: j.worker == "PhoenixKitAI.TranslateWorker",
        where: j.state in ^@incomplete_states,
        where: fragment("?->>'resource_type' = ?", j.args, ^type),
        where: fragment("?->>'resource_uuid' = ?", j.args, ^uuid),
        where: fragment("?->>'target_lang' = ?", j.args, ^target)
      )
      |> scope_where(scope)

    repo.exists?(ObanQuery.scoped(query))
  rescue
    _ -> false
  end

  defp scope_where(query, nil),
    do: where(query, [j], fragment("?->>'resource_scope' IS NULL", j.args))

  defp scope_where(query, scope),
    do: where(query, [j], fragment("?->>'resource_scope' = ?", j.args, ^scope))

  @doc """
  Enqueue one job per missing target language. `base_params` is
  `enqueue_params` minus `:target_lang`. Returns
  `{:ok, %{enqueued, conflicts, errors, in_flight, enqueued_langs}}` —
  `in_flight` is the langs a host should mark spinning (newly enqueued +
  conflicts; never the errored ones, since no broadcast will arrive to clear
  them); `enqueued_langs` the ones this call started (a conflict is someone
  else's job, whose result is not this caller's to apply).
  """
  @spec enqueue_all_missing(map(), [String.t()]) ::
          {:ok,
           %{
             enqueued: non_neg_integer(),
             conflicts: non_neg_integer(),
             errors: [{String.t(), term()}],
             in_flight: [String.t()],
             enqueued_langs: [String.t()]
           }}
          | {:error, term()}
  def enqueue_all_missing(%{} = base_params, missing_langs) when is_list(missing_langs) do
    case validate(Map.drop(base_params, [:target_lang]), partial_required()) do
      :ok ->
        results =
          Enum.map(missing_langs, fn lang ->
            {lang, base_params |> Map.put(:target_lang, lang) |> enqueue()}
          end)

        enqueued = for {lang, {:ok, %{conflict?: false}}} <- results, do: lang
        conflicts = for {lang, {:ok, %{conflict?: true}}} <- results, do: lang
        errors = for {lang, {:error, reason}} <- results, do: {lang, reason}

        {:ok,
         %{
           enqueued: length(enqueued),
           conflicts: length(conflicts),
           errors: errors,
           in_flight: enqueued ++ conflicts,
           enqueued_langs: enqueued
         }}

      {:error, _} = err ->
        err
    end
  end

  def enqueue_all_missing(_base, _langs), do: {:error, {:invalid, :bad_arguments}}

  defp full_required,
    do: [:resource_type, :resource_uuid, :endpoint_uuid, :prompt_uuid, :source_lang, :target_lang]

  defp partial_required,
    do: [:resource_type, :resource_uuid, :endpoint_uuid, :prompt_uuid, :source_lang]

  defp validate(params, required) do
    missing = for key <- required, blank?(value_for(params, key)), do: key

    bad_uuids =
      for key <- [:resource_uuid, :endpoint_uuid, :prompt_uuid],
          value = value_for(params, key),
          is_binary(value),
          not blank?(value),
          Ecto.UUID.cast(value) == :error,
          do: key

    cond do
      missing != [] ->
        {:error, {:invalid, missing}}

      bad_uuids != [] ->
        {:error, {:invalid_uuids, bad_uuids}}

      not valid_source_hash?(value_for(params, :source_hash)) ->
        {:error, {:invalid, [:source_hash]}}

      true ->
        :ok
    end
  end

  defp valid_source_hash?(nil), do: true
  defp valid_source_hash?(hash), do: ContentHashes.valid_hash?(hash)

  defp value_for(params, key) when is_atom(key) do
    case Map.fetch(params, key) do
      {:ok, value} -> value
      :error -> Map.get(params, Atom.to_string(key))
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(_), do: nil

  defp to_args(params) do
    %{
      "resource_type" => value_for(params, :resource_type),
      "resource_uuid" => value_for(params, :resource_uuid),
      "endpoint_uuid" => value_for(params, :endpoint_uuid),
      "prompt_uuid" => value_for(params, :prompt_uuid),
      "source_lang" => value_for(params, :source_lang),
      "target_lang" => value_for(params, :target_lang),
      "actor_uuid" => value_for(params, :actor_uuid),
      "resource_scope" => normalize_scope(value_for(params, :resource_scope))
    }
    |> put_source_hash(value_for(params, :source_hash))
  end

  # Only when given, so a job without one has the args it always had.
  defp put_source_hash(args, nil), do: args
  defp put_source_hash(args, hash), do: Map.put(args, "source_hash", hash)

  # `resource_scope` partitions a resource's translation jobs (e.g. by version).
  # It must be a canonical, JSON-safe scalar so the dedup query (`->>` text
  # compare) is stable — `2` vs `"2"` would otherwise create duplicate or
  # missed-conflict jobs. Coerce to a trimmed string; blank/absent → nil, which
  # means "default slice" (identical to an unscoped/legacy job).
  defp normalize_scope(nil), do: nil
  defp normalize_scope(value) when is_binary(value), do: blank_to_nil(value)
  defp normalize_scope(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_scope(_), do: nil

  # Runtime-boundary fuse: a stopped or misconfigured AI runtime must not crash
  # callers that only need to decide whether translation is available.
  defp safe_ai(fun, default) do
    fun.()
  rescue
    UndefinedFunctionError -> default
    FunctionClauseError -> default
    ArgumentError -> default
  catch
    :exit, _ -> default
    :throw, _ -> default
  end

  # ── Pins: which source a translation was made from ───────────────

  @pin_namespace "ai.translation:"

  @doc """
  The hash of a translation's source: `fields` (`%{field => text}`, as
  `source_fields/2` returns them — hashed field by field, normalised), a
  text, or `{:hash, hash}` for a hash the host holds already. See
  `PhoenixKitAI.ContentHashes.hash/2`.
  """
  @spec source_hash(ContentHashes.content()) :: String.t()
  def source_hash(source), do: ContentHashes.hash(source)

  @doc """
  Pins the translation of `resource_type` / `resource_uuid` into `lang` to the
  source it was made from (`source`: fields, a text or `{:hash, hash}`).
  The worker calls it after every persisted translation; a host that writes
  translations itself calls it the same way. Options: `scope:` (the
  `resource_scope`), `source_lang:` (kept with the pin), `now:`.
  """
  @spec pin_translation(String.t(), String.t(), String.t(), ContentHashes.content(), keyword()) ::
          {:ok, ContentHash.t()} | {:error, term()}
  def pin_translation(resource_type, resource_uuid, lang, source, opts \\ [])

  # `:` ends the key's resource part (`uuid[@scope]:lang`): a language
  # holding one would read as another scope's pin.
  def pin_translation(_resource_type, _resource_uuid, lang, _source, _opts)
      when not is_binary(lang) or lang == "",
      do: {:error, :invalid_lang}

  def pin_translation(resource_type, resource_uuid, lang, source, opts) do
    if String.contains?(lang, ":"),
      do: {:error, :invalid_lang},
      else: do_pin_translation(resource_type, resource_uuid, lang, source, opts)
  end

  defp do_pin_translation(resource_type, resource_uuid, lang, source, opts) do
    metadata =
      %{"target_lang" => lang, "resource_uuid" => resource_uuid}
      |> maybe_put("source_lang", opts[:source_lang])
      |> maybe_put("resource_scope", normalize_scope(opts[:scope]))

    case ContentHashes.record(
           pin_namespace(resource_type),
           pin_key(resource_uuid, opts[:scope], lang),
           {:hash, source_hash(source)},
           Keyword.merge([metadata: metadata], Keyword.take(opts, [:now]))
         ) do
      {:ok, _status, pin} -> {:ok, pin}
      {:error, _} = error -> error
    end
  end

  @doc """
  The pin of one language's translation: `%{source_hash, translated_at,
  source_lang}`, or nil when there is none. Options: `scope:`.
  """
  @spec translation_pin(String.t(), String.t(), String.t(), keyword()) :: map() | nil
  def translation_pin(resource_type, resource_uuid, lang, opts \\ []) do
    case ContentHashes.get(
           pin_namespace(resource_type),
           pin_key(resource_uuid, opts[:scope], lang)
         ) do
      %ContentHash{} = pin -> pin_info(pin)
      nil -> nil
    end
  end

  @doc """
  Whether the translation into `lang` was made from another source than
  `current` (fields, a text or `{:hash, hash}`): `true` or `false`, or
  `:unknown` when it has no pin. Options: `scope:`.
  """
  @spec stale?(String.t(), String.t(), String.t(), ContentHashes.content(), keyword()) ::
          boolean() | :unknown
  def stale?(resource_type, resource_uuid, lang, current, opts \\ []) do
    case translation_pin(resource_type, resource_uuid, lang, opts) do
      nil -> :unknown
      %{source_hash: hash} -> hash != source_hash(current)
    end
  end

  @doc """
  The languages whose pinned translation of the resource was made from another
  source than `current`, sorted. Languages without a pin are not listed (their
  translation's source is unknown; `missing_languages/3` finds absent ones).
  Options: `scope:`, `languages:` (the codes to look at — read by their exact
  keys; without it every pin of the resource is read through a prefix match,
  which on a large resource type scans that type's pins: pass it in a loop
  over many resources).
  """
  @spec stale_languages(String.t(), String.t(), ContentHashes.content(), keyword()) :: [
          String.t()
        ]
  def stale_languages(resource_type, resource_uuid, current, opts \\ []) do
    current = source_hash(current)

    resource_type
    |> pins(resource_uuid, opts[:scope], opts[:languages])
    |> Enum.reject(&(&1.content_hash == current))
    |> Enum.map(&pin_lang/1)
    |> Enum.sort()
  end

  @doc """
  Every pin of the resource, `%{lang => %{source_hash, translated_at,
  source_lang}}`. Options: `scope:`, `languages:` (as in `stale_languages/4`).
  """
  @spec translation_pins(String.t(), String.t(), keyword()) :: %{String.t() => map()}
  def translation_pins(resource_type, resource_uuid, opts \\ []) do
    resource_type
    |> pins(resource_uuid, opts[:scope], opts[:languages])
    |> Map.new(&{pin_lang(&1), pin_info(&1)})
  end

  @doc false
  # The worker's step after a persisted translation: never fails the job.
  @spec pin_after_persist(map(), String.t()) :: :ok
  def pin_after_persist(ctx, source_hash) do
    case pin_translation(ctx.type, ctx.uuid, ctx.target, {:hash, source_hash},
           scope: ctx.scope,
           source_lang: ctx.source
         ) do
      {:ok, _pin} ->
        :ok

      {:error, _reason} ->
        Logger.warning(
          "[PhoenixKitAI.Translations] translation of #{ctx.type} #{ctx.uuid} → #{ctx.target} " <>
            "persisted, but its source pin was not written"
        )

        :ok
    end
  rescue
    error ->
      Logger.warning(
        "[PhoenixKitAI.Translations] source pin of #{ctx.type} #{ctx.uuid} → #{ctx.target} " <>
          "failed: #{inspect(error.__struct__)}"
      )

      :ok
  end

  # Named languages: their exact keys, which the unique index answers.
  defp pins(resource_type, resource_uuid, scope, languages) when is_list(languages) do
    namespace = pin_namespace(resource_type)

    keys =
      for lang <- languages,
          is_binary(lang),
          lang != "",
          not String.contains?(lang, ":"),
          do: pin_key(resource_uuid, scope, lang)

    from(c in ContentHash, where: c.namespace == ^namespace and c.source_key in ^keys)
    |> PhoenixKit.RepoHelper.repo().all()
  end

  # Every language: a prefix match, which a non-C collation cannot answer
  # from the index past `namespace`, so it reads the type's pins.
  defp pins(resource_type, resource_uuid, scope, _languages) do
    prefix = pin_key_prefix(resource_uuid, scope)
    namespace = pin_namespace(resource_type)

    from(c in ContentHash,
      where: c.namespace == ^namespace and like(c.source_key, ^(like_escape(prefix) <> "%"))
    )
    |> PhoenixKit.RepoHelper.repo().all()
    # The prefix is `uuid:` or `uuid@scope:`; a longer scope sharing the
    # start is not this one.
    |> Enum.filter(&(not String.contains?(String.replace_prefix(&1.source_key, prefix, ""), ":")))
  end

  defp pin_namespace(resource_type), do: @pin_namespace <> to_string(resource_type)

  defp pin_key(resource_uuid, scope, lang),
    do: pin_key_prefix(resource_uuid, scope) <> to_string(lang)

  defp pin_key_prefix(resource_uuid, scope) do
    case normalize_scope(scope) do
      nil -> "#{resource_uuid}:"
      scope -> "#{resource_uuid}@#{scope}:"
    end
  end

  defp pin_lang(%ContentHash{metadata: %{"target_lang" => lang}}) when is_binary(lang), do: lang

  defp pin_lang(%ContentHash{source_key: key}),
    do: key |> String.split(":") |> List.last()

  defp pin_info(%ContentHash{} = pin) do
    %{
      source_hash: pin.content_hash,
      translated_at: pin.checked_at,
      source_lang: (pin.metadata || %{})["source_lang"]
    }
  end

  defp like_escape(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
