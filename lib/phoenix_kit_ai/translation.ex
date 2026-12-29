defmodule PhoenixKitAI.Translation do
  @moduledoc """
  Generic AI translation helper. Translates a `%{field_name => text}`
  map from `source_lang` to `target_lang` using PhoenixKitAI's endpoint
  and prompt system, and parses the structured response back into the
  same shape.

  Designed to be the single orchestration layer shared by every
  feature module that wants AI translation — `phoenix_kit_publishing`,
  `phoenix_kit_projects`, future consumers. Each module wraps this
  helper in its own Oban worker (or controller action) and owns the
  per-module storage write, broadcasts, caching, and per-resource
  activity log entry.

  ## What lives here

  - Prompt rendering with `{{SourceLanguage}}` / `{{TargetLanguage}}`
    / arbitrary field-name variables, plus the computed `{{SourceFields}}`
    block (one `---MARKER---` section per field actually passed — see
    `build_variables/3`). A prompt template can use either mechanism:
    the old per-field slots keep working unchanged, `{{SourceFields}}`
    is additive.
  - The `PhoenixKitAI.ask_with_prompt/4` call, wrapped so provider
    errors and unexpected response shapes normalize to tagged errors.
  - A structured-response parser for the `---FIELD_NAME---` shape
    that publishing's prompt template ships with. Generalised — any
    list of field names is accepted, ordering follows the input.
  - Error normalisation: every failure path returns
    `{:error, atom_or_tuple}` so callers can pattern-match without
    knowing whether the failure came from the plugin, the parser, or
    a network blip.
  - A single core activity-log entry (`core.ai_translation.requested`)
    on every dispatched request — gives Max a unified audit trail of
    AI token spend regardless of which feature module triggered it.
    Modules still log their own per-resource action (e.g.
    `publishing.translation.added`, `projects.translation.added`).

  ## What does NOT live here

  - Storage of the translation result — each consumer owns its own
    write path (publishing's `publishing_content` rows, projects'
    `Project.translations` JSONB, etc.).
  - Broadcasts — each consumer has its own PubSub topic shape.
  - Per-language status (in-flight, completed, errored) — that's the
    consumer's worker and the host UI.
  - Retry policy / queue choice — each consumer's Oban worker picks
    its own queue, max-attempts, and uniqueness constraints. This
    module is a synchronous function-call shape; consumers wrap it.

  ## Usage

      Translation.translate_fields(
        endpoint_uuid,
        prompt_uuid,
        "en",
        "es",
        %{"title" => "Hello", "body" => "World"}
      )
      # => {:ok, %{"title" => "Hola", "body" => "Mundo"}}
      # |  {:error, :ai_not_installed}
      # |  {:error, :no_endpoint}
      # |  {:error, :missing_prompt}
      # |  {:error, {:ai_error, reason}}
      # |  {:error, {:parse_error, reason}}
  """

  # Keep the availability check unit-testable in environments that compile this
  # module before the top-level PhoenixKitAI facade is loaded.
  @compile {:no_warn_undefined, [{PhoenixKitAI, :ask_with_prompt, 4}]}

  require Logger

  alias PhoenixKitAI.Prompt
  alias PhoenixKitAI.Web.MessageShape

  @core_activity_action "core.ai_translation.requested"

  @type field_map :: %{required(String.t()) => String.t()}
  @type translation_result ::
          {:ok, field_map()}
          | {:error,
             :ai_not_installed
             | :no_endpoint
             | :missing_prompt
             | {:ai_error, term()}
             | {:parse_error, term()}}

  @doc """
  Translate `fields` from `source_lang` to `target_lang`.

  - `endpoint_uuid` — UUID of a configured `PhoenixKitAI` endpoint.
    Required even when the plugin is installed; the plugin's prompt
    machinery binds to a specific endpoint at call time.
  - `prompt_uuid` — UUID of a `PhoenixKitAI.Prompt` whose template
    references `{{SourceLanguage}}`, `{{TargetLanguage}}`, and one
    `{{<FieldName>}}` placeholder per key in `fields`.
  - `source_lang` / `target_lang` — language codes (base or dialect;
    the helper passes them through unchanged).
  - `fields` — `%{field_name => text}` map. Field names become the
    structured-response markers (`---<FIELD_NAME>---`, uppercased).

  ## Options

  - `:actor_uuid` — included in the `core.ai_translation.requested`
    activity log entry, and sent as the call's `:user_uuid` (unless one is
    given), so the person's per-user caps, task limits and blocks apply.
    When omitted the log is still written with `actor_uuid: nil` and the
    call has no user.
  - `:resource_type` / `:resource_uuid` — let the audit log point at
    the row being translated.
  - `:source` — string identifier for the calling module (e.g.
    `"Publishing.TranslatePostWorker"`); included in the
    `PhoenixKitAI` request log so usage reports break down by caller.
  - `:attribution` — opaque map recorded into the request's metadata.
  - `:cache` — passed to the completion as-is (see `PhoenixKitAI.RequestCache`).
    A caller retrying a failed parse passes `cache: :refresh`, or the retry
    replays the cached answer that failed.
  - `:glossary` — terminology the model must follow, bound to the
    prompt's `{{Glossary}}` slot. Omit it to use the configured glossary
    for `target_lang` (`PhoenixKitAI.Translations.glossary/1`); pass a
    binary to override it for this call only; pass `nil` to translate
    with no glossary at all. A prompt template without a `{{Glossary}}`
    slot ignores this entirely.
  """
  @spec translate_fields(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          field_map(),
          keyword()
        ) :: translation_result()
  def translate_fields(endpoint_uuid, prompt_uuid, source_lang, target_lang, fields, opts \\ [])
      when is_map(fields) and is_binary(source_lang) and is_binary(target_lang) do
    # Order matters: validate inputs first so callers can unit-test the
    # argument-validation contract before checking runtime AI availability. The
    # availability check is a system-state question, not an input-shape question.
    with :ok <- validate_uuid(endpoint_uuid, :no_endpoint),
         :ok <- validate_uuid(prompt_uuid, :missing_prompt),
         :ok <- validate_non_empty(fields),
         :ok <- validate_unique_markers(Map.keys(fields)),
         :ok <- ensure_available() do
      do_translate(endpoint_uuid, prompt_uuid, source_lang, target_lang, fields, opts)
    end
  end

  # Short-circuit before dispatching to the AI plugin — an empty
  # `fields` map would render a prompt with no field variables, spend
  # real tokens on a `PhoenixKitAI.ask_with_prompt/4` call, and then
  # fail downstream in `parse_response/2` with `:no_markers`. Cheap to
  # reject up front. The error sentinel mirrors `parse_response/2`'s
  # shape so callers don't have to branch on a new error class.
  defp validate_non_empty(fields) when map_size(fields) == 0,
    do: {:error, {:parse_error, :no_markers}}

  defp validate_non_empty(_fields), do: :ok

  defp validate_uuid(value, error) when is_binary(value) do
    if String.trim(value) == "", do: {:error, error}, else: :ok
  end

  defp validate_uuid(_value, error), do: {:error, error}

  # Two field names like `"foo-bar"` and `"foo_bar"` both normalise to
  # the marker `FOO_BAR`. Reject duplicates at entry — silently
  # overwriting one field with another's translation is worse than
  # crashing with a clear error.
  defp validate_unique_markers(field_names) do
    normalised = Enum.map(field_names, &marker/1)

    if length(Enum.uniq(normalised)) == length(normalised) do
      :ok
    else
      duplicates =
        normalised
        |> Enum.frequencies()
        |> Enum.filter(fn {_, n} -> n > 1 end)
        |> Enum.map(fn {marker, _} -> marker end)

      {:error, {:parse_error, {:duplicate_markers, duplicates}}}
    end
  end

  # The person who asked for the translation is the call's user, so their
  # per-user caps, task limits and blocks apply as on any other call (a
  # sweep runs with no actor and stays anonymous).
  defp put_user(opts, actor) when is_binary(actor) and actor != "",
    do: Keyword.put_new(opts, :user_uuid, actor)

  defp put_user(opts, _actor), do: opts

  defp ensure_available do
    if function_exported?(PhoenixKitAI, :ask_with_prompt, 4),
      do: :ok,
      else: {:error, :ai_not_installed}
  end

  defp do_translate(endpoint_uuid, prompt_uuid, source_lang, target_lang, fields, opts) do
    variables =
      build_variables(fields, source_lang, target_lang, resolve_glossary(target_lang, opts))

    ai_opts =
      opts
      |> Keyword.take([
        :source,
        :attribution,
        :cache,
        :task,
        :user_uuid,
        :retry_on,
        :retry_on_attempts
      ])
      |> Keyword.put_new(:source, "PhoenixKitAI.Translation")
      |> Keyword.put_new(:task, "ai.translation")
      |> put_user(opts[:actor_uuid])
      # An empty answer (an upstream that failed with a 200, a model that
      # only reasoned) is asked again, of another provider where one
      # routes, rather than discarding the job as a parse error.
      |> Keyword.put_new(:retry_on, [:empty])

    log_request(source_lang, target_lang, Map.keys(fields), opts)

    # Wrap the plugin call so raised exceptions, GenServer.call exits, throws,
    # and any off-contract return all come out as `{:error, {:ai_error, _}}` —
    # matching the documented contract. The plugin uses `GenServer.call/3`
    # internally for streaming endpoints; that exits the caller process by
    # default on timeout, which `rescue` alone wouldn't catch. A return that's
    # neither `{:ok, _}` nor `{:error, _}` (off-spec plugin) raises
    # `CaseClauseError` here and is caught by the `rescue` below.
    try do
      case PhoenixKitAI.ask_with_prompt(endpoint_uuid, prompt_uuid, variables, ai_opts) do
        {:ok, response} ->
          handle_ai_response(response, fields)

        {:error, reason} ->
          {:error, {:ai_error, reason}}
      end
    rescue
      # Its kind only, never `Exception.message/1`: the reason is stored in
      # `oban_jobs.errors`, and a CaseClauseError's message is the whole term.
      e -> {:error, {:ai_error, {:exception, MessageShape.describe(e)}}}
    catch
      :exit, reason -> {:error, {:ai_error, {:exit, MessageShape.describe_exit(reason)}}}
      :throw, value -> {:error, {:ai_error, {:throw, MessageShape.describe(value)}}}
    end
  end

  # `:glossary` is three-valued, and the distinction matters. Absent means
  # "ask the settings" — the normal path, so every existing caller gains
  # glossary support without changing a line. An explicit `nil` (or blank)
  # means "no glossary on THIS call" and must NOT fall back to the
  # settings, otherwise a caller deliberately translating without
  # terminology constraints (a re-run to compare against, a test) silently
  # gets them anyway. A binary overrides the settings outright — that is
  # how a caller with a narrower glossary than the global one (a single
  # product category, say) supplies it.
  #
  # The settings read is wrapped: a glossary is an enhancement, and a
  # Settings failure must degrade to "no glossary" rather than fail a
  # translation that would otherwise have succeeded.
  # `resolver` is injectable for the same reason `build_variables/4` and
  # `handle_ai_response/2` are public-for-testing: the three-valued
  # contract above is the whole feature, and asserting it through a real
  # settings lookup would need a database and could not distinguish
  # "returned nil" from "was never called" — which is exactly the
  # distinction the explicit-`nil` branch has to guarantee.
  @doc false
  @spec resolve_glossary(String.t(), keyword(), (String.t() -> String.t() | nil)) ::
          String.t() | nil
  def resolve_glossary(target_lang, opts, resolver \\ &PhoenixKitAI.Translations.glossary/1) do
    if Keyword.has_key?(opts, :glossary) do
      Keyword.get(opts, :glossary)
    else
      settings_glossary(target_lang, resolver)
    end
  end

  # A glossary is an enhancement: a Settings failure must not fail a
  # translation that would otherwise have succeeded, so this stays a broad
  # catch rather than the narrow type list `Translations.safe_ai/2` uses.
  # It does NOT stay silent, though — a permanently failing lookup would
  # otherwise disable the glossary for every translation with nothing
  # anywhere to say so, and this is precisely where a bug inside
  # `Translations.glossary/1` (a wrong arity, say) would be swallowed.
  defp settings_glossary(target_lang, resolver) do
    resolver.(target_lang)
  rescue
    exception ->
      Logger.warning(
        "AI translation glossary lookup failed for #{inspect(target_lang)}, " <>
          "continuing without a glossary: #{Exception.message(exception)}"
      )

      nil
  catch
    :exit, reason ->
      Logger.warning(
        "AI translation glossary lookup exited for #{inspect(target_lang)}, " <>
          "continuing without a glossary: #{inspect(reason)}"
      )

      nil
  end

  @doc false
  # Public-for-testing entry point (same rationale as `handle_ai_response/2`
  # below) for the prompt-variable map `do_translate/6` renders with.
  #
  # §9.1 fix (see §2 of the translation-control design doc for the defect
  # this addresses): alongside the per-field variables and the language
  # slots, this now also binds `{{SourceFields}}` to a single computed
  # block built from the fields actually passed — `source_fields_section/1`
  # below. A prompt template built around `{{SourceFields}}` never has a
  # slot for a field the caller didn't supply, so there is no way for an
  # unbound `{{fieldname}}` to survive rendering and get mistaken by the
  # model for a literal instruction (the `{{title}}`-as-placeholder defect).
  #
  # This is additive, not a replacement: field names are still merged in
  # verbatim (unlike markers, which are upcased) so an existing prompt
  # written against the old one-slot-per-field contract (`{{title}}`,
  # `{{Title}}`, …) keeps rendering exactly as before.
  @spec build_variables(field_map(), String.t(), String.t(), String.t() | nil) :: field_map()
  def build_variables(fields, source_lang, target_lang, glossary \\ nil) when is_map(fields) do
    Map.merge(fields, %{
      "SourceLanguage" => source_lang,
      "TargetLanguage" => target_lang,
      "SourceFields" => source_fields_section(fields),
      "Glossary" => glossary_section(glossary)
    })
  end

  # `{{Glossary}}` binds to the WHOLE block, heading included, not just the
  # operator's text. A template carrying a hardcoded "TERMINOLOGY:" header
  # above a `{{Glossary}}` slot would, with no glossary configured, render
  # a header introducing nothing — an instruction the model still has to
  # interpret, and the same class of defect as the unbound-placeholder one
  # (§9.1): prompt text that looks like content but means nothing. Binding
  # the header together with the body makes "no glossary" render as exactly
  # nothing.
  #
  # Note for future consumers: `Glossary` joins `SourceLanguage`,
  # `TargetLanguage` and `SourceFields` as a RESERVED variable name. The
  # merge below is `Map.merge(fields, %{...})`, so a resource field named
  # exactly `"Glossary"` would be silently overwritten. No adapter's
  # `source_fields/2` uses that name today (their vocabularies are closed:
  # name/title/description/summary/seo_*/body/content/label/value), and this
  # is the same trade-off the three existing reserved names already carry —
  # but the list is now one longer.
  #
  # `Glossary` is bound on EVERY call, including when it is empty. A
  # variable a template never references costs nothing (rendering
  # substitutes what it finds), so a prompt without the slot is unaffected,
  # while a prompt that has it never leaves it unbound — which is what the
  # §9.2 unbound-placeholder guard would otherwise report on every single
  # translation.
  defp glossary_section(nil), do: ""

  defp glossary_section(glossary) when is_binary(glossary) do
    case String.trim(glossary) do
      "" ->
        ""

      trimmed ->
        """
        TERMINOLOGY — the renderings below are mandatory. Where a term in the
        source appears in this glossary, use the glossary's target-language
        rendering exactly, even if another translation would also be correct.
        Where it does not, translate normally.

        #{trimmed}
        """
        |> String.trim_trailing()
    end
  end

  defp glossary_section(_other), do: ""

  # Builds the `{{SourceFields}}` block: one `---MARKER---` section per
  # field actually passed. Sorted by field name — map iteration order is
  # not insertion order, and a stable order keeps the rendered prompt
  # (and this function's output) deterministic and diffable.
  #
  # Deliberately reuses `marker/1` — the same marker vocabulary
  # `parse_response/2` expects back in the response — so a prompt author
  # templating `{{SourceFields}}` is working with one marker format
  # end-to-end, not learning a second shape for "what goes in" versus
  # "what comes out".
  defp source_fields_section(fields) do
    fields
    |> Enum.sort_by(fn {name, _text} -> name end)
    |> Enum.map_join("\n\n", fn {name, text} -> "---#{marker(name)}---\n#{text}" end)
  end

  # `PhoenixKitAI.ask_with_prompt/4` returns the full OpenAI-shaped
  # response map (`%{"choices" => [%{"message" => %{"content" => "..."}}]}`),
  # not a raw string. We extract the assistant's content inline rather
  # than via `PhoenixKitAI.Completion.extract_content/1` so the helper
  # does not depend on provider-specific internals. The shape is OpenAI-standard
  # so the inline match is stable.
  #
  # KEEP IN SYNC with `PhoenixKitAI.Completion.extract_content/1`: this
  # is a deliberate second source of truth for "pull the assistant text
  # out of a completion." If that helper grows to normalise additional
  # provider/response shapes, mirror the relevant ones here or this
  # clause will reject them as `:unexpected_response`.
  #
  # Older plugin versions (or test stubs) may still return a plain
  # binary; the second clause keeps that path working.

  @doc false
  # Public-for-testing entry point so the OpenAI-shape extraction can
  # be unit-tested without spinning up the live `PhoenixKitAI`
  # plugin. Production callers go through `do_translate/6`.
  def handle_ai_response(
        %{"choices" => [%{"message" => %{"content" => content}} | _]} = response,
        fields
      )
      when is_binary(content) do
    cond do
      # Cut off at the output limit: the last field's value is a fragment
      # ("Bonj") that would parse, be saved and pinned as current.
      PhoenixKitAI.Completion.truncated?(response) ->
        {:error, {:ai_error, {:output_truncated, nil}}}

      PhoenixKitAI.Completion.filtered?(response) ->
        {:error, {:ai_error, :content_policy}}

      true ->
        content
        |> parse_response(Map.keys(fields), sources: fields)
        |> reject_placeholder_echo(fields)
    end
  end

  # Content as a list of parts (Mistral's Magistral): read as its text.
  def handle_ai_response(
        %{"choices" => [%{"message" => %{"content" => parts} = message} = choice | rest]} =
          response,
        fields
      )
      when is_list(parts) do
    case PhoenixKitAI.Completion.content_text(parts) do
      nil ->
        {:error, {:ai_error, {:unexpected_response, response_shape(response)}}}

      text ->
        message = Map.put(message, "content", text)
        choices = [Map.put(choice, "message", message) | rest]
        handle_ai_response(Map.put(response, "choices", choices), fields)
    end
  end

  # No text at all (`"content": null`): said by its finish reason when it
  # has one, as the clause above says a cut-off or filtered text.
  def handle_ai_response(%{"choices" => [%{"message" => %{"content" => nil}} | _]} = response, _f) do
    cond do
      PhoenixKitAI.Completion.truncated?(response) ->
        {:error, {:ai_error, {:output_truncated, nil}}}

      PhoenixKitAI.Completion.filtered?(response) ->
        {:error, {:ai_error, :content_policy}}

      true ->
        {:error, {:ai_error, {:unexpected_response, response_shape(response)}}}
    end
  end

  def handle_ai_response(response, fields) when is_binary(response) do
    response
    |> parse_response(Map.keys(fields), sources: fields)
    |> reject_placeholder_echo(fields)
  end

  # §9.6 fix: some providers (observed via OpenRouter, 2026-08-31 run) return
  # a provider-side error — timeouts included — INSIDE a 200 response body
  # instead of as a non-2xx status, e.g. `%{"error" => %{"code" => 504, ...}}`.
  # That shape used to fall through to the catch-all below and get reported
  # as `{:unexpected_response, _}`, which `TranslateWorker.retryable?/1`
  # doesn't recognise — a by-nature-retryable transient error (504) was
  # discarded on the first attempt instead of retried. Normalising it to the
  # same `{:api_error, code}` shape the transport-error path already produces
  # (`Completion.handle_error_status/2`) means the existing classification
  # in `retryable?/1` handles it with no new rule needed.
  #
  # `Completion.chat_completion/3` now classifies this shape itself, before
  # the request is logged or cached, so the built-in path never reaches this
  # clause; it stays for a response handed back by any other route.
  def handle_ai_response(%{"error" => %{"code" => code}}, _fields) do
    {:error, {:ai_error, {:api_error, code}}}
  end

  # Only the response's shape, never the response: the reason ends up in
  # `oban_jobs.errors`, and the response carries the answer and any
  # reasoning text, which the journal's content setting may forbid storing.
  def handle_ai_response(other, _fields) do
    {:error, {:ai_error, {:unexpected_response, response_shape(other)}}}
  end

  defp response_shape(%{} = map), do: map |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
  defp response_shape(other) when is_binary(other), do: :binary
  defp response_shape(other) when is_atom(other), do: other
  defp response_shape(_other), do: :other

  # A `{{name}}` placeholder in a translated value that its source value does
  # not contain came from the prompt, not from the content: the model is
  # talking about a slot it saw left unbound ("(Note: The "Label" field was
  # skipped as it contained a placeholder value `{{label}}`…)", observed
  # trailing a set title on deepseek-chat). Such a note trails the last
  # field's value with no marker in between, so the parser cannot cut it
  # off; the value is refused instead. Only placeholders are recognisable
  # this way — a note that quotes none still passes, which is why the
  # prompt side (never render an unbound slot) is the actual fix.
  defp reject_placeholder_echo({:ok, parsed}, fields) do
    echoed =
      for {name, value} <- Enum.sort(parsed),
          echoes_placeholder?(value, Map.get(fields, name)),
          do: name

    case echoed do
      [] -> {:ok, parsed}
      names -> {:error, {:parse_error, {:placeholder_echo, names}}}
    end
  end

  defp reject_placeholder_echo(error, _fields), do: error

  defp echoes_placeholder?(value, source) do
    not_in_source = Prompt.unbound_placeholders(value) -- Prompt.unbound_placeholders(source)
    not_in_source != []
  end

  @doc """
  Parses a structured `---FIELD_NAME---` response into a field map.

  Public for testing — consumers normally hit `translate_fields/6`,
  which calls this internally. Useful when a caller already has the
  raw AI response (e.g. a previously cached completion) and just
  needs to extract field values.

  Field names are matched case-insensitively against the markers but
  the returned map preserves the input casing of `fields` so callers
  can round-trip with their original field-name strings.

  **All requested fields must be present** in the response. When the
  model returns a partial response (e.g. it forgot the `---SLUG---`
  marker), this function returns
  `{:error, {:parse_error, {:missing_fields, [...]}}}` so the caller
  can decide whether to retry, fall back to the source value, or
  surface an error to the user — rather than silently persisting a
  half-translated row.

  **Every marker line must be a requested field's, once.** Any other line
  shaped like a marker — `---MINIATURE_DETAILS---`, `---SIZE AND USABLE
  SPACE---`, `---Größe---`, or a requested marker repeated — returns
  `{:error, {:parse_error, {:unexpected_markers, [...]}}}` with the names
  as emitted. Models turn a value's Markdown headings into such lines;
  cutting the field at the first one returned a fraction of it, and a
  shape the boundary did not recognise stayed inside the value. The one
  tolerated extra section is an echo of an unbound slot (`---TITLE---`
  followed by nothing but `{{title}}`), which carries no requested content.

  Content can hold marker-shaped lines of its own (`----- Original Message
  -----`, `--- OR ---`). Pass the source values as `sources:` (a field map
  or a list of strings) and the response may carry as many lines of that
  kind as the sources do — only the kind `extract_section/2` does not stop
  at (spaces, non-ASCII, extra dashes), since a `---WORD---` line would cut
  the field short whatever its origin. `handle_ai_response/2` passes them.

      iex> Translation.parse_response(
      ...>   "---TITLE---\\nHola\\n---BODY---\\nMundo",
      ...>   ["title", "body"]
      ...> )
      {:ok, %{"title" => "Hola", "body" => "Mundo"}}

      iex> Translation.parse_response("---TITLE---\\nonly", ["title", "body"])
      {:error, {:parse_error, {:missing_fields, ["body"]}}}

      iex> Translation.parse_response(":shrug:", ["title"])
      {:error, {:parse_error, :no_markers}}
  """
  @spec parse_response(String.t(), [String.t()], keyword()) ::
          {:ok, field_map()} | {:error, {:parse_error, term()}}
  def parse_response(response, field_names, opts \\ [])
      when is_binary(response) and is_list(field_names) do
    upcased = Enum.map(field_names, &{&1, marker(&1)})
    body = response |> strip_reasoning() |> String.trim()

    parsed =
      Enum.reduce(upcased, %{}, fn {name, marker}, acc ->
        case extract_section(body, marker) do
          nil -> acc
          value -> Map.put(acc, name, value)
        end
      end)

    missing = for name <- field_names, not Map.has_key?(parsed, name), do: name
    content_lines = opts |> Keyword.get(:sources, []) |> content_marker_lines()
    unexpected = unexpected_markers(body, Enum.map(upcased, &elem(&1, 1)), content_lines)

    cond do
      map_size(parsed) == 0 -> {:error, {:parse_error, :no_markers}}
      unexpected != [] -> {:error, {:parse_error, {:unexpected_markers, unexpected}}}
      missing != [] -> {:error, {:parse_error, {:missing_fields, missing}}}
      true -> {:ok, parsed}
    end
  end

  defp marker(field) when is_binary(field) do
    field |> String.upcase() |> String.replace(~r/[^A-Z0-9]+/, "_")
  end

  # Why an error and not a repair: the heading a model turned into a marker
  # is gone from the response — `---MINIATURE_DETAILS---` carries neither
  # the translated heading text nor its level (`##` vs `###`), so rebuilding
  # the field would put untranslated, uppercased headings on a translated
  # page. A retry asks the model again; the worker allows for that.
  #
  # `content_lines` is how many whole-line markers the source values carry
  # themselves; that many in the response are their translations. Only the
  # `:line` kind qualifies: `extract_section/2` reads past it, so it stays
  # in the value exactly as it did in the source.
  defp unexpected_markers(body, requested, content_lines) do
    {unexpected, _seen, _content_lines} =
      body
      |> marker_sections()
      |> Enum.reduce({[], MapSet.new(), content_lines}, fn
        {_name, :line, _text}, {unexpected, seen, left} when left > 0 ->
          {unexpected, seen, left - 1}

        {name, _kind, text}, {unexpected, seen, left} ->
          key = marker(name)

          cond do
            key in requested and not MapSet.member?(seen, key) ->
              {unexpected, MapSet.put(seen, key), left}

            key not in requested and unbound_slot_echo?(text) ->
              {unexpected, seen, left}

            true ->
              {[name | unexpected], seen, left}
          end
      end)

    unexpected |> Enum.reverse() |> Enum.uniq()
  end

  # `[{marker_name, kind, section_text}]` in response order. Text before
  # the first marker (a preface) belongs to no section.
  defp marker_sections(body) do
    body
    |> String.split("\n")
    |> Enum.reduce([], fn line, sections ->
      case {marker_line(line), sections} do
        {nil, []} -> []
        {nil, [{name, kind, lines} | rest]} -> [{name, kind, [line | lines]} | rest]
        {{name, kind}, _} -> [{name, kind, []} | sections]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn {name, kind, lines} ->
      {name, kind, lines |> Enum.reverse() |> Enum.join("\n")}
    end)
  end

  defp content_marker_lines(sources) when is_map(sources),
    do: sources |> Map.values() |> content_marker_lines()

  defp content_marker_lines(sources) when is_list(sources) do
    sources
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&String.split(&1, "\n"))
    |> Enum.count(&match?({_name, :line}, marker_line(&1)))
  end

  # A line that is nothing but a marker, in any spelling a model produces:
  # underscores, spaces, digits, either case, any script, extra dashes.
  # It has to contain a letter or digit, so a Markdown rule (`---`) or a
  # table separator (`|---|`) is content.
  @marker_line ~r/\A\s*-{3,}\s*([^\s-](?:.*[^\s-])?)\s*-{3,}\s*\z/u
  @marker_name_char ~r/[\p{L}\p{N}]/u
  # What `extract_section/2` stops a capture at: a requested-format marker
  # opening a line, even with text after it. Every such line has to be
  # accounted for, or the capture before it is cut short unnoticed.
  @boundary_line ~r/\A---([A-Z0-9_]+)---/i

  # `{name, :boundary}` for a line `extract_section/2` stops at,
  # `{name, :line}` for a marker-shaped line it reads past, nil otherwise.
  defp marker_line(line) do
    whole_line = Regex.run(@marker_line, line, capture: :all_but_first)
    boundary = Regex.run(@boundary_line, line, capture: :all_but_first)

    cond do
      boundary -> {hd(boundary), :boundary}
      whole_line && Regex.match?(@marker_name_char, hd(whole_line)) -> {hd(whole_line), :line}
      true -> nil
    end
  end

  defp unbound_slot_echo?(text), do: Regex.match?(~r/\A\{\{\w+\}\}\z/, String.trim(text))

  # Reasoning / "thinking" models (DeepSeek-R1, QwQ, etc.) wrap their
  # chain-of-thought in `<think>…</think>` (also `<thinking>`/`<reasoning>`/
  # `<thought>`) before the real answer. That prose routinely *mentions* the
  # field markers inline ("…so skip ---TITLE---…"), which the extractor would
  # otherwise capture as a field value — overflowing the consumer's column on
  # persist. Strip balanced reasoning blocks before parsing.
  #
  # Only *balanced* blocks are removed: a truncated/unclosed `<think>` is left
  # alone (deleting to end-of-string could discard the real answer), and the
  # start-of-line marker anchor in `extract_section/3` + the `:no_markers`
  # guard handle whatever survives. Pairing the strip with the line anchor is
  # what turns a silent persist failure into a clean `:no_markers` parse error.
  @reasoning_block ~r{<\s*(think|thinking|reasoning|thought)\s*>.*?<\s*/\s*\1\s*>}is

  defp strip_reasoning(text), do: Regex.replace(@reasoning_block, text, "")

  # Pulls the text between `---MARKER---` and the next `---OTHER---`
  # marker (or end-of-string). Returns nil when the marker isn't
  # present.
  defp extract_section(body, marker) do
    # Boundary matches ANY `---<NAME>---` marker, not just the
    # requested-field markers. Without that, an AI that emits a
    # marker the caller didn't ask for (e.g. an extra `---TITLE---`
    # because the prompt template referenced `{{title}}` with no
    # variable bound, leaving the literal text in the rendered
    # prompt) gets that block's content rolled into the previous
    # requested field. The marker name pattern intentionally accepts
    # the same character class `marker/1` normalises field names
    # into: uppercase letters, digits, underscores.
    #
    # The `\n` before `---` is load-bearing: real AI-emitted markers
    # always start on their own line, so requiring a newline before
    # the boundary avoids prematurely terminating a capture when the
    # translated content happens to contain a literal `---WORD---`
    # token mid-paragraph (technical docs, API examples).
    #
    # `i` flag: markers are normalised to uppercase by `marker/1`,
    # but a model may emit them lowercased (`---title---`). Case-
    # insensitive matching keeps the documented "case-insensitive
    # marker matching" contract honest.
    #
    # `(.*?)` (not `.+?`) so a present-but-empty *trailing* marker
    # (`...\n---BODY---` at end-of-string) captures `""` and is
    # recorded as an empty field, matching how an empty *middle*
    # section resolves via the guard below. An entirely absent marker
    # still fails the `---MARKER---` literal and returns `nil` →
    # `missing_fields`, so the "model forgot a marker" signal is
    # preserved. The empty match only succeeds at `\z` (greedy `\s*`
    # always eats the newline before an inter-marker boundary), so a
    # mid-document field with real content is never falsely emptied.
    # The opening marker must START A LINE (`\A` or right after a `\n`), not
    # appear mid-sentence. Reasoning models narrate the markers inline
    # ("…so skip ---TITLE---…"); without this anchor that mention matches as a
    # section opener and swallows the surrounding prose into the field. Real
    # prompt-emitted markers always sit on their own line, so anchoring is safe
    # and mirrors the boundary lookahead, which already requires a leading `\n`.
    pattern = ~r/(?:\A|\n)---#{Regex.escape(marker)}---\s*\n?(.*?)(?=\n---[A-Z0-9_]+---|\z)/si

    case Regex.run(pattern, body) do
      [_, value] ->
        # Empty-section guard: when a section is truly empty (e.g.
        # `---TITLE---\n---BODY---\n...`), `\s*\n?` will consume the
        # `\n` between the markers and `(.+?)` starts capturing
        # `---BODY---\n...` as TITLE's content. The lookahead can't
        # rescue it because it requires a leading `\n` (which the
        # previous `\s*` already ate). Detect after the fact: if the
        # captured value starts with what LOOKS like another marker,
        # the original section had no content — return `""` so the
        # parser records it as empty rather than misattributing the
        # next field's content. The boundary regex up above ensures
        # only "real" marker shapes trigger this; legitimately
        # translated content that begins with `---WORD---` would be
        # an unlikely UI translation, and the cost of misclassifying
        # that as empty is lower than misattributing a whole field.
        trimmed = String.trim(value)

        if Regex.match?(~r/\A---[A-Z0-9_]+---/i, trimmed) do
          ""
        else
          trimmed
        end

      _ ->
        nil
    end
  end

  # Writes one `core.ai_translation.requested` audit entry per dispatched
  # request. The host's worker also logs its own per-resource action
  # (e.g. `publishing.translation.added`); this entry is the unified
  # token-spend audit trail.
  #
  # Core's log never raises: a failed insert is logged there and returned.
  defp log_request(source_lang, target_lang, field_names, opts) do
    PhoenixKit.Activity.log("ai", @core_activity_action,
      mode: "auto",
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: Keyword.get(opts, :resource_type, "ai_translation"),
      resource_uuid: Keyword.get(opts, :resource_uuid),
      metadata: %{
        "source_lang" => source_lang,
        "target_lang" => target_lang,
        "field_count" => length(field_names),
        "fields" => field_names
      }
    )
  end
end
