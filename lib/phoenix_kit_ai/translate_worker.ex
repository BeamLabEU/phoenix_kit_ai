defmodule PhoenixKitAI.TranslateWorker do
  @moduledoc """
  Generic Oban worker that translates one resource's fields into a single
  target language, shared by every consumer module.

  Resolves a `PhoenixKitAI.Translatable` adapter from the
  job's `resource_type` (registered via `ai_translatables/0` and
  discovered through `PhoenixKitAI.Translatables`), then runs:

      adapter.fetch/3-or-2 → adapter.source_fields/2 →
      Translation.translate_fields/6 → adapter.put_translation/4

  broadcasting `{:ai_translation, event, payload}` at each lifecycle step
  (see `PhoenixKitAI.Translations`) and writing one activity entry per
  terminal outcome — `ai.translation_added` on success, `ai.translation_failed`
  on a terminal discard or a retry-exhausted give-up (never on a pending
  retry, matching the broadcast).

  ## Job args

      %{
        "resource_type" => "catalogue_item",
        "resource_uuid" => uuid,
        "endpoint_uuid" => uuid,
        "prompt_uuid"   => uuid,
        "source_lang"   => "en",
        "target_lang"   => "es",
        "actor_uuid"    => uuid_or_nil,
        "resource_scope" => scope_or_nil,
        "source_hash"   => hash               # optional
      }

  `source_hash` (optional) is the host's own hash of the source the
  translation is made from; without it the worker uses a hash of the fields
  it sends (`PhoenixKitAI.Translations.source_hash/1`). Either is passed to
  `put_translation/4` as `:source_hash` and pinned to the translation
  (`PhoenixKitAI.Translations.stale?/5`).

  `resource_scope` is an optional, opaque, JSON-safe string partitioning a
  resource's jobs (e.g. a version number). When present and the adapter exports
  `fetch/3`, it's passed through so the adapter loads that exact slice; `nil`
  (or absent) means the default slice via `fetch/2`.

  ## De-duplication

  De-dup is **app-level** in `PhoenixKitAI.Translations.enqueue/1`
  (one in-flight job per `(resource_type, resource_uuid, resource_scope,
  target_lang)`), NOT
  Oban's built-in `unique:`. Oban's uniqueness query references the
  `:suspended` job state, which is absent from the `oban_job_state` enum on
  hosts that upgraded the Oban *lib* ahead of its *migration* — there the
  query raises `22P02` and kills every enqueue. The app guard queries only
  the four always-present states (`available`/`scheduled`/`executing`/
  `retryable`) and fails open. Same trade-off as the catalogue PDF worker.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  require Logger

  alias PhoenixKitAI.{RequestCache, Translation, Translations}
  alias PhoenixKitAI.Web.MessageShape

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    with {:ok, type} <- fetch_arg(args, "resource_type"),
         {:ok, uuid} <- fetch_arg(args, "resource_uuid"),
         {:ok, endpoint} <- fetch_arg(args, "endpoint_uuid"),
         {:ok, prompt} <- fetch_arg(args, "prompt_uuid"),
         {:ok, source} <- fetch_arg(args, "source_lang"),
         {:ok, target} <- fetch_arg(args, "target_lang"),
         {:ok, adapter} <- resolve_adapter(type),
         scope = Map.get(args, "resource_scope"),
         {:ok, resource} <- load_resource(adapter, type, uuid, scope, last_attempt?(job)) do
      do_translate(%{
        type: type,
        uuid: uuid,
        endpoint: endpoint,
        prompt: prompt,
        source: source,
        target: target,
        scope: scope,
        actor: Map.get(args, "actor_uuid"),
        source_hash: source_hash_arg(Map.get(args, "source_hash")),
        adapter: adapter,
        resource: resource,
        attempt: job.attempt,
        max_attempts: job.max_attempts,
        snoozed: snooze_count(job)
      })
    else
      {:error, reason} ->
        # Deterministic setup failure (bad args, unknown adapter, missing
        # row) — not worth retrying. Surface a normalised failure on the
        # global topic (we may lack a per-resource topic), then discard.
        Translations.broadcast(:translation_failed, %{
          resource_type: Map.get(args, "resource_type"),
          resource_uuid: Map.get(args, "resource_uuid"),
          resource_scope: Map.get(args, "resource_scope"),
          source_lang: Map.get(args, "source_lang"),
          target_lang: Map.get(args, "target_lang"),
          reason: classify_reason(reason)
        })

        log_failed(
          %{
            type: Map.get(args, "resource_type"),
            uuid: Map.get(args, "resource_uuid"),
            scope: Map.get(args, "resource_scope"),
            source: Map.get(args, "source_lang"),
            target: Map.get(args, "target_lang"),
            actor: Map.get(args, "actor_uuid")
          },
          reason
        )

        {:discard, reason}
    end
  end

  defp do_translate(ctx) do
    broadcast(ctx, :translation_started, %{})

    case safe_source_fields(ctx) do
      {:error, reason} ->
        # Adapter misbehaved (crashed or returned a non-`%{String=>String}`
        # map). Deterministic — discard with a clean failure broadcast.
        fail(ctx, {:adapter_error, reason}, retry?: false)

      fields when map_size(fields) == 0 ->
        # Nothing to translate — treat as success so the host clears its
        # spinner; the resource just has no source content for these fields.
        broadcast(ctx, :translation_completed, %{fields: %{}, empty: true})
        :ok

      fields ->
        case safe_translate_fields(
               ctx.endpoint,
               ctx.prompt,
               ctx.source,
               ctx.target,
               fields,
               actor_uuid: ctx.actor,
               resource_type: ctx.type,
               resource_uuid: ctx.uuid,
               source: "PhoenixKitAI.TranslateWorker",
               # The usage-sink attribution payload (opaque to this
               # package): lets a sink resolve the resource to whatever
               # it accounts against — the projects work ledger resolves
               # assignments/projects from exactly this pair.
               attribution: %{
                 "resource_type" => ctx.type,
                 "resource_uuid" => ctx.uuid,
                 "actor_uuid" => ctx.actor
               },
               cache: retry_cache_mode(ctx.attempt)
             ) do
          {:ok, translated} ->
            persist(ctx, translated, fields)

          # Rate-limited: snooze instead of consuming a retry attempt, so a
          # burst of concurrent jobs (enqueue_all_missing) backs off and
          # drains rather than exhausting max_attempts. The language stays
          # in-flight on the UI (no terminal broadcast) until it lands.
          #
          # A snooze never consumes an attempt, so it is bounded here: once
          # the budget is spent the 429 is an ordinary retryable failure, and
          # an exhausted quota ends in a terminal event instead of holding
          # its in-flight slot forever.
          {:error, {:ai_error, :rate_limited} = reason} ->
            snooze_or_fail(ctx, reason)

          {:error, reason} ->
            fail(ctx, reason, retry?: retryable?(reason))
        end
    end
  end

  # A raise inside the engine would otherwise retry in silence and, on the
  # last attempt, be discarded by Oban with no terminal event: the host's
  # spinner would never clear. It becomes an ordinary failure, which is
  # terminal at once because a raise is not in `retryable?/1`.
  defp safe_translate_fields(endpoint, prompt, source, target, fields, opts) do
    Translation.translate_fields(endpoint, prompt, source, target, fields, opts)
  rescue
    e -> {:error, {:translate_raised, e.__struct__}}
  end

  defp snooze_or_fail(ctx, reason) do
    case rate_limit_snooze(ctx.snoozed) do
      {:snooze, _seconds} = snooze -> snooze
      :exhausted -> fail(ctx, reason, retry?: true)
    end
  end

  defp source_hash_arg(hash) when is_binary(hash) and hash != "", do: hash
  defp source_hash_arg(_hash), do: nil

  defp persist(ctx, translated, source_fields) do
    case safe_put_translation(ctx, translated, source_fields) do
      {:ok, _updated} ->
        Translations.pin_after_persist(ctx, pin_hash(ctx, source_fields))
        log_added(ctx, translated)
        broadcast(ctx, :translation_completed, %{fields: translated})
        :ok

      {:error, reason} ->
        # Persist failures are deterministic (changeset/constraint) — discard.
        fail(ctx, {:persist_error, reason}, retry?: false)
    end
  end

  # Broadcast a terminal failure only when the job won't be retried (either
  # deterministic, or the final attempt). During a pending retry we stay
  # silent so a host UI keeps its spinner rather than flashing a failure the
  # next attempt may clear.
  #
  # The log line and the broadcast carry the classified reason, never the
  # raw term: a persist error wraps the adapter's changeset (the translated
  # text) and an unexpected provider answer wraps the whole response.
  defp fail(ctx, reason, retry?: retry?) do
    {category, detail} = classified = classify_reason(reason)

    Logger.warning(
      "[AI.TranslateWorker] translation failed for #{ctx.type} #{ctx.uuid} → #{ctx.target} " <>
        "(attempt #{ctx.attempt}/#{ctx.max_attempts}): #{category}" <>
        if(detail, do: " (#{detail})", else: "")
    )

    final? = ctx.attempt >= ctx.max_attempts

    cond do
      retry? and not final? ->
        {:error, reason}

      retry? ->
        # Out of attempts — now it's terminal, so surface it.
        broadcast(ctx, :translation_failed, %{reason: classified})
        log_failed(ctx, reason)
        {:error, reason}

      true ->
        broadcast(ctx, :translation_failed, %{reason: classified})
        log_failed(ctx, reason)
        {:discard, reason}
    end
  end

  # Adapter callbacks are external module code — normalize crashes and bad
  # return shapes into `{:error, _}` instead of letting them blow up the
  # worker after `:translation_started` (which would retry with no clean
  # failure signal).
  defp safe_source_fields(ctx) do
    case ctx.adapter.source_fields(ctx.resource, ctx.source) do
      map when is_map(map) -> validate_source_map(map)
      other -> {:error, {:bad_source_fields, other}}
    end
  rescue
    e -> {:error, {:exception, MessageShape.describe(e)}}
  catch
    # An adapter that exits or throws fails the job the same clean way
    # (broadcast, activity entry), not past them.
    kind, reason -> {:error, {:exception, caught(kind, reason)}}
  end

  defp caught(kind, reason),
    do: "#{kind}: #{MessageShape.describe(reason)}"

  defp validate_source_map(map) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end) do
      map
    else
      {:error, :non_string_fields}
    end
  end

  @doc false
  # Public-for-testing (same rationale as `TranslateWorker.retryable?/1`
  # below — a pure-ish seam that doesn't need a live `PhoenixKitAI` plugin
  # or a registered adapter to unit-test).
  #
  # §9.3 fix: `do_translate/1` already computes `source_fields` (the
  # `%{field => text}` this job actually sent to the AI, read BEFORE the
  # translation happened) but used to drop it here — `opts` only ever
  # carried `:actor_uuid`, so `put_translation/4` had no way to know what
  # the source looked like at translation time. Without it, a consumer
  # can't correctly stamp a source-fingerprint on the row it just wrote
  # (see the translation-control design doc §4.1/§9.3): the `resource`
  # struct handed to this worker was loaded before the (multi-second) AI
  # call, so hashing `resource`'s current fields at persist time risks
  # fingerprinting content that already changed again. Threading the
  # exact fields translated closes that gap. Adapters that don't need a
  # fingerprint simply ignore the key — additive, not a contract break.
  def safe_put_translation(ctx, translated, source_fields) do
    case ctx.adapter.put_translation(ctx.resource, ctx.target, translated,
           actor_uuid: ctx.actor,
           source_fields: source_fields,
           source_hash: pin_hash(ctx, source_fields)
         ) do
      {:ok, updated} -> {:ok, updated}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_put_translation, other}}
    end
  rescue
    e -> {:error, {:exception, MessageShape.describe(e)}}
  catch
    kind, reason -> {:error, {:exception, caught(kind, reason)}}
  end

  # The source a translation is pinned to: the host's own hash when the job
  # carries one, else a hash of the fields this job sent.
  defp pin_hash(ctx, source_fields),
    do: Map.get(ctx, :source_hash) || Translations.source_hash(source_fields)

  # ── Adapter resolution + loading ─────────────────────────────────

  defp resolve_adapter(type) do
    case PhoenixKitAI.Translatables.find(type) do
      nil -> {:error, {:no_adapter, type}}
      adapter -> {:ok, adapter}
    end
  end

  # Prefer the scoped `fetch/3` when the adapter exports it (load the exact
  # slice the `resource_scope` names); otherwise fall back to `fetch/2`. Guard
  # `function_exported?/3` with `ensure_loaded?/1` — it returns false for a
  # not-yet-loaded module, which would silently drop the scope.
  #
  # A raise in the adapter (a database error, a clause that does not match
  # the scope) is retried like any crash, but on the last attempt it becomes
  # an ordinary failure: Oban would otherwise discard the job with no
  # terminal event, and the form's language would stay in flight.
  defp load_resource(adapter, type, uuid, scope, last_attempt?) do
    result =
      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :fetch, 3) do
        adapter.fetch(type, uuid, scope)
      else
        adapter.fetch(type, uuid)
      end

    case result do
      {:ok, resource} -> {:ok, resource}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_adapter_fetch, other}}
    end
  rescue
    e ->
      if last_attempt?,
        do: {:error, {:adapter_error, {:exception, MessageShape.describe(e)}}},
        else: reraise(e, __STACKTRACE__)
  catch
    # An exit (a query's or a GenServer's timeout) or a throw, the same way.
    kind, reason ->
      if last_attempt?,
        do: {:error, {:adapter_error, {:exception, caught(kind, reason)}}},
        else: :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp last_attempt?(%Oban.Job{attempt: attempt, max_attempts: max})
       when is_integer(attempt) and is_integer(max),
       do: attempt >= max

  defp last_attempt?(_job), do: true

  # ── Broadcast + activity ─────────────────────────────────────────

  defp broadcast(ctx, event, extra) do
    payload =
      Map.merge(
        %{
          resource_type: ctx.type,
          resource_uuid: ctx.uuid,
          resource_scope: ctx.scope,
          source_lang: ctx.source,
          target_lang: ctx.target
        },
        extra
      )

    Translations.broadcast(event, payload, adapter_topics(ctx))
  end

  defp adapter_topics(%{adapter: adapter, resource: resource}) do
    if function_exported?(adapter, :pubsub_topics, 1) do
      case adapter.pubsub_topics(resource) do
        topics when is_list(topics) -> topics
        _ -> []
      end
    else
      []
    end
  rescue
    # A broadcast helper must never crash the worker — drop extra topics.
    _ -> []
  catch
    _kind, _reason -> []
  end

  # Only record resource_scope when present, so unversioned resources' audit
  # entries stay unchanged.
  defp maybe_put_scope(metadata, nil), do: metadata
  defp maybe_put_scope(metadata, scope), do: Map.put(metadata, "resource_scope", scope)

  defp log_added(ctx, translated) do
    PhoenixKit.Activity.log("ai", "ai.translation_added",
      mode: "auto",
      actor_uuid: ctx.actor,
      resource_type: ctx.type,
      resource_uuid: ctx.uuid,
      metadata:
        %{
          "source_lang" => ctx.source,
          "target_lang" => ctx.target,
          "fields" => Map.keys(translated)
        }
        |> maybe_put_scope(ctx.scope)
    )
  end

  # Mirrors `log_added/2` — best-effort, as core's log never raises. `ctx` here is
  # only ever the small map both `fail/3` and the `perform/1` setup-failure
  # branch build (`:type`, `:uuid`, `:scope`, `:source`, `:target`, `:actor`),
  # not the full `do_translate` context.
  #
  # `reason` is never written to metadata verbatim — some shapes carry an
  # adapter- or provider-supplied payload (a changeset, an arbitrary "other"
  # return value, an exception message) that could embed resource content.
  # `classify_reason/1` reduces it to a short, static classification tag
  # before it reaches metadata.
  defp log_failed(ctx, reason) do
    {category, detail} = classify_reason(reason)

    PhoenixKit.Activity.log("ai", "ai.translation_failed",
      mode: "auto",
      actor_uuid: ctx.actor,
      resource_type: ctx.type,
      resource_uuid: ctx.uuid,
      metadata:
        %{
          "source_lang" => ctx.source,
          "target_lang" => ctx.target,
          "reason" => category
        }
        |> maybe_put_reason_detail(detail)
        |> maybe_put_scope(ctx.scope)
    )
  end

  defp maybe_put_reason_detail(metadata, nil), do: metadata
  defp maybe_put_reason_detail(metadata, detail), do: Map.put(metadata, "reason_detail", detail)

  # ── Failure classification ────────────────────────────────────────

  # Reduce a failure `reason` to a `{category, detail}` pair of short, static
  # strings safe for the activity log — never the raw term. `detail` is
  # `nil` when the category alone says everything useful (e.g. a persist
  # error's `reason` is an adapter changeset/return value we don't want to
  # serialize). Public + `@doc false` so it's directly unit-testable, same
  # convention as `retryable?/1` below.
  @doc false
  @spec classify_reason(term()) :: {String.t(), String.t() | nil}
  def classify_reason({:missing_arg, key}), do: {"invalid_args", to_string(key)}
  def classify_reason({:no_adapter, type}), do: {"no_adapter", to_string(type)}
  def classify_reason({:bad_adapter_fetch, _other}), do: {"adapter_error", "bad_fetch_result"}

  def classify_reason({:adapter_error, {:bad_source_fields, _other}}),
    do: {"adapter_error", "bad_source_fields"}

  def classify_reason({:adapter_error, :non_string_fields}),
    do: {"adapter_error", "non_string_fields"}

  def classify_reason({:adapter_error, {:exception, _message}}),
    do: {"adapter_error", "exception"}

  def classify_reason({:adapter_error, _other}), do: {"adapter_error", "unclassified"}

  # `persist/2` always wraps `safe_put_translation/2`'s error in
  # `{:persist_error, _}` (see `translate_worker.ex`'s `persist/2`) — these
  # two nested-shape clauses must stay ABOVE the generic `{:persist_error,
  # _reason}` catch-all below, or they're unreachable dead code: the generic
  # clause matches any 2-tuple tagged `:persist_error` regardless of what's
  # nested inside it.
  def classify_reason({:persist_error, {:bad_put_translation, _other}}),
    do: {"persist_error", "bad_put_translation"}

  def classify_reason({:persist_error, {:exception, _message}}),
    do: {"persist_error", "exception"}

  def classify_reason({:persist_error, _reason}), do: {"persist_error", nil}

  def classify_reason({:parse_error, :no_markers}), do: {"parse_error", "no_markers"}

  def classify_reason({:parse_error, {:missing_fields, _fields}}),
    do: {"parse_error", "missing_fields"}

  def classify_reason({:parse_error, {:duplicate_markers, _duplicates}}),
    do: {"parse_error", "duplicate_markers"}

  def classify_reason({:parse_error, {:unexpected_markers, _markers}}),
    do: {"parse_error", "unexpected_markers"}

  def classify_reason({:parse_error, {:placeholder_echo, _fields}}),
    do: {"parse_error", "placeholder_echo"}

  def classify_reason({:parse_error, _other}), do: {"parse_error", "unclassified"}
  def classify_reason({:ai_error, detail}), do: {"ai_error", classify_ai_detail(detail)}
  def classify_reason(reason) when is_atom(reason), do: {"error", Atom.to_string(reason)}

  def classify_reason(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      tag when is_atom(tag) -> {"error", Atom.to_string(tag)}
      _other -> {"error", "unclassified"}
    end
  end

  def classify_reason(_reason), do: {"error", "unclassified"}

  defp classify_ai_detail(:rate_limited), do: "rate_limited"
  defp classify_ai_detail(:request_timeout), do: "request_timeout"
  defp classify_ai_detail(:timeout), do: "timeout"
  defp classify_ai_detail(:invalid_api_key), do: "invalid_api_key"
  defp classify_ai_detail(:insufficient_credits), do: "insufficient_credits"
  defp classify_ai_detail(:invalid_json_response), do: "invalid_json_response"
  defp classify_ai_detail(:invalid_response_format), do: "invalid_response_format"
  defp classify_ai_detail(:no_choices_in_response), do: "no_choices_in_response"
  defp classify_ai_detail({:api_error, status}) when is_integer(status), do: "api_error_#{status}"
  defp classify_ai_detail({:connection_error, _reason}), do: "connection_error"
  defp classify_ai_detail({:exit, _reason}), do: "exit"
  defp classify_ai_detail({:output_truncated, _text}), do: "output_truncated"

  # The refusals made before any HTTP (`PhoenixKitAI.Guard`, `TaskLimits`,
  # `Budget`): the tag only, never the scope, the unit or the missing needs.
  defp classify_ai_detail({:task_limit_exceeded, _scope, _unit, _period}),
    do: "task_limit_exceeded"

  defp classify_ai_detail({:budget_exceeded, _scope}), do: "budget_exceeded"
  defp classify_ai_detail({:task_disabled, _key}), do: "task_disabled"
  defp classify_ai_detail({:budget_unmigrated, _scope}), do: "budget_unmigrated"
  defp classify_ai_detail({:task_limit_unmigrated, _task}), do: "task_limit_unmigrated"
  defp classify_ai_detail({:model_unfit, _missing}), do: "model_unfit"
  defp classify_ai_detail({:model_unverified, _unclear}), do: "model_unverified"
  defp classify_ai_detail(detail) when is_atom(detail), do: Atom.to_string(detail)
  defp classify_ai_detail(_detail), do: "unclassified"

  # ── Rate-limit snoozing ──────────────────────────────────────────

  @max_rate_limit_snoozes 5
  @rate_limit_snooze_base 30

  @doc false
  # How long to snooze a rate-limited job that has already snoozed
  # `snoozed` times: 30s doubling per snooze (30, 60, 120, 240, 480 —
  # about a quarter of an hour in all), then `:exhausted`.
  @spec rate_limit_snooze(non_neg_integer()) :: {:snooze, pos_integer()} | :exhausted
  def rate_limit_snooze(snoozed) when snoozed < @max_rate_limit_snoozes,
    do: {:snooze, @rate_limit_snooze_base * Integer.pow(2, snoozed)}

  def rate_limit_snooze(_snoozed), do: :exhausted

  # Oban counts a job's snoozes in `meta["snoozed"]`.
  defp snooze_count(%Oban.Job{meta: %{"snoozed" => count}}) when is_integer(count) and count >= 0,
    do: count

  defp snooze_count(_job), do: 0

  # ── Retry classification ─────────────────────────────────────────

  @doc false
  @spec retryable?(term()) :: boolean()
  def retryable?({:ai_error, :request_timeout}), do: true
  # `PhoenixKitAI.Completion` normalizes a transport timeout to `:request_timeout`
  # (above) before it reaches this worker. The bare `:timeout` below is a
  # defensive fallback for any provider/path that surfaces the raw atom instead —
  # a timeout is transient, so retry rather than discard.
  def retryable?({:ai_error, :timeout}), do: true
  def retryable?({:ai_error, :rate_limited}), do: true
  # `PhoenixKitAI.Limiter`: too many calls in flight here, not a bad request.
  def retryable?({:ai_error, :concurrency_limit_timeout}), do: true
  def retryable?({:ai_error, :concurrency_queue_full}), do: true
  def retryable?({:ai_error, {:connection_error, _}}), do: true
  def retryable?({:ai_error, {:exit, _}}), do: true

  # Defense-in-depth: the built-in OpenRouter client maps HTTP 429 to the
  # `:rate_limited` atom (snoozed in `do_translate/1`, before this is
  # consulted). A custom/future provider that instead surfaces a bare
  # `{:api_error, 429}` should still retry — 429 is the canonical retry-after.
  def retryable?({:ai_error, {:api_error, 429}}), do: true

  def retryable?({:ai_error, {:api_error, status}})
      when status in [500, 502, 503, 504, 520, 521, 522, 523, 524, 529],
      do: true

  # §9.5 — insurance, not a fix: §2 of the translation-control design doc
  # diagnosed the ACTUAL cause of missing_fields discards (a self-defeating
  # prompt rule substituting into `{{title}}`) and §9.1 removes it. This
  # clause covers ordinary model non-determinism after that — a forgotten
  # marker on an otherwise-fine attempt — within the existing
  # `max_attempts: 3` ceiling. It must not be read as "missing_fields means
  # retry always fixes it"; a prompt that structurally can't produce a given
  # marker will just burn all 3 attempts.
  def retryable?({:parse_error, {:missing_fields, _}}), do: true

  # Same footing: a model that turned a heading into a marker, or appended a
  # note about the prompt, usually answers cleanly on a fresh sample (a retry
  # refreshes the request cache). The rejected answer is never persisted.
  def retryable?({:parse_error, {:unexpected_markers, _}}), do: true
  def retryable?({:parse_error, {:placeholder_echo, _}}), do: true

  def retryable?(_), do: false

  @doc false
  # A retry has to reach the model again. With the host's request cache on
  # (`request_cache: [default: true]`), attempt 2 would otherwise replay
  # attempt 1's stored answer — the one whose missing marker made it
  # retryable — and burn every attempt on the same text. So retries refresh
  # the entry; the first attempt, and a host with caching off, keep the
  # host's own mode (`:refresh` would store even when caching is off).
  @spec retry_cache_mode(pos_integer()) :: boolean() | :refresh
  def retry_cache_mode(attempt) when attempt > 1 do
    if RequestCache.mode([]) == false, do: false, else: :refresh
  end

  def retry_cache_mode(_attempt), do: RequestCache.mode([]) != false

  # ── Args ─────────────────────────────────────────────────────────

  defp fetch_arg(args, key) do
    case Map.get(args, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, {:missing_arg, key}}
    end
  end
end
