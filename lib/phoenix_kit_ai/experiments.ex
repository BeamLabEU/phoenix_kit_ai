defmodule PhoenixKitAI.Experiments do
  @moduledoc """
  Playground experiments: one input (a system prompt, a message, any mix of
  images, audio, video and documents) sent to one or many models at once,
  each answer kept beside the others, the whole kept for later — labelled,
  starred, reopened, edited and run again as a child of the first.

  Each model answers on its own: a model whose catalogue says it cannot take
  one of the attachments is not called and shows "doesn't take audio";
  a provider's refusal is that model's error. The others go on.

  Output modes (`input["mode"]`):

    * `"text"` — a plain answer;
    * `"json"` — a JSON object, `input["schema"]` when given (any object
      otherwise); answers line up as a table by key;
    * `"judge"` — scores against `input["criteria"]` (a list, or
      `"photography"`), through `PhoenixKitAI.judge/4`: images and text only.

  Calls are the `ai.playground` task of the person running them, tagged
  `run: "experiment:<uuid>"`, `step: "<position>"`, so the usage journal
  ties every row to its experiment.
  """

  import Ecto.Query
  require Logger

  alias PhoenixKit.PubSub.Manager, as: PubSubManager
  alias PhoenixKitAI.{Capabilities, Completion, Endpoint, Errors, Parts}
  alias PhoenixKitAI.Experiments.{Experiment, Files, Result}
  alias PhoenixKitAI.Experiments.JSON, as: SafeJSON

  @topic "phoenix_kit:ai:experiments"
  @task "ai.playground"

  def topic, do: @topic
  def subscribe, do: PubSubManager.subscribe(@topic)
  def subscribe(uuid), do: PubSubManager.subscribe(@topic <> ":" <> uuid)

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # ── reading ──────────────────────────────────────────────────────────

  @doc """
  Experiments, newest first: `user:` (a user uuid), `starred: true`,
  `q:` (label, note or message text), `limit:` (50), `before:`.
  """
  def list(opts \\ []) do
    from(e in Experiment, order_by: [desc: e.inserted_at], limit: ^(opts[:limit] || 50))
    |> filter(:user, opts[:user])
    |> filter(:starred, opts[:starred])
    |> filter(:before, opts[:before])
    |> filter(:q, opts[:q])
    |> repo().all()
    |> repo().preload(:results)
  end

  defp filter(q, _key, nil), do: q
  defp filter(q, _key, false), do: q
  defp filter(q, _key, ""), do: q
  defp filter(q, :user, uuid), do: where(q, [e], e.user_uuid == ^uuid)
  defp filter(q, :starred, true), do: where(q, [e], e.starred)
  defp filter(q, :before, at), do: where(q, [e], e.inserted_at < ^at)

  defp filter(q, :q, text) when is_binary(text) do
    like = "%" <> String.replace(text, ~r/([%_\\])/, "\\\\\\1") <> "%"

    where(
      q,
      [e],
      ilike(e.label, ^like) or ilike(e.note, ^like) or
        ilike(fragment("?->>'message'", e.input), ^like)
    )
  end

  defp filter(q, _key, _value), do: q

  def get(uuid) when is_binary(uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> Experiment |> repo().get(uuid) |> preload()
      :error -> nil
    end
  end

  def get(_), do: nil

  defp preload(nil), do: nil
  defp preload(e), do: repo().preload(e, results: from(r in Result, order_by: r.position))

  @doc "The experiments made from this one (edits, reruns)."
  def children(%Experiment{uuid: uuid}),
    do:
      repo().all(from(e in Experiment, where: e.parent_uuid == ^uuid, order_by: e.inserted_at))
      |> repo().preload(:results)

  # ── changing ─────────────────────────────────────────────────────────

  def update_meta(%Experiment{} = e, attrs) do
    attrs =
      Map.take(Map.new(attrs, fn {k, v} -> {to_string(k), v} end), ["label", "note", "starred"])

    with {:ok, e} <- e |> Experiment.changeset(attrs) |> repo().update(stale_error_field: :uuid) do
      broadcast(e.uuid)
      {:ok, preload(e)}
    end
  end

  def delete(%Experiment{} = e) do
    with {:ok, _} <- repo().delete(e, stale_error_field: :uuid) do
      broadcast(e.uuid)
      :ok
    end
  end

  # ── running ──────────────────────────────────────────────────────────

  @doc """
  Saves an experiment and runs it. `attrs`: `input` (a map, see the module
  doc), `attachments` (attachment maps from `Experiments.Files`), `targets`
  (`[%{"endpoint_uuid" => …, "model" => … | nil}]`, at most 12), `label`,
  `parent_uuid`. Options: `user_uuid:`, `sync: true` (wait for every answer;
  tests and scripts), `call:` (a 3-arity function used instead of the AI
  calls, for tests).

  Returns `{:ok, experiment}` at once; answers arrive as
  `{:experiment_updated, uuid}` on `topic/0` and `topic <> ":" <> uuid`.
  """
  def run(attrs, opts \\ []) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    targets = attrs |> Map.get("targets", []) |> Enum.take(12)

    cond do
      targets == [] ->
        {:error, :no_models}

      blank?(get_in(attrs, ["input", "message"])) and (attrs["attachments"] || []) == [] ->
        {:error, :empty_input}

      true ->
        do_run(attrs, targets, opts)
    end
  end

  defp do_run(attrs, targets, opts) do
    {:ok, exp} =
      repo().transaction(fn ->
        exp = insert_experiment!(attrs, targets, opts)
        targets |> Enum.with_index() |> Enum.each(fn {t, i} -> insert_result!(exp, t, i) end)
        exp
      end)

    exp = preload(exp)
    broadcast(exp.uuid)

    if opts[:sync] do
      execute(exp, opts)
      {:ok, get(exp.uuid)}
    else
      started(exp, start(fn -> execute(exp, opts) end))
    end
  end

  defp started(exp, {:ok, _pid}), do: {:ok, exp}

  # Not started: every model is told so, and the experiment is done.
  defp started(exp, _error) do
    finish(exp, "Could not be started, try again")
    {:ok, get(exp.uuid)}
  end

  defp insert_experiment!(attrs, targets, opts) do
    %Experiment{}
    |> Experiment.changeset(%{
      kind: attrs["kind"] || "compose",
      label: attrs["label"],
      parent_uuid: attrs["parent_uuid"],
      user_uuid: opts[:user_uuid],
      input: attrs["input"] || %{},
      attachments: attrs["attachments"] || [],
      targets: Enum.map(targets, &Map.take(stringify(&1), ["endpoint_uuid", "model"])),
      status: "running"
    })
    |> repo().insert!()
  end

  defp insert_result!(exp, target, position) do
    t = stringify(target)
    endpoint = t["endpoint_uuid"] && PhoenixKitAI.get_endpoint(t["endpoint_uuid"])

    %Result{}
    |> Result.changeset(%{
      experiment_uuid: exp.uuid,
      position: position,
      endpoint_uuid: endpoint && endpoint.uuid,
      endpoint_name: endpoint && endpoint.name,
      model: blank_nil(t["model"]) || (endpoint && endpoint.model),
      status: "pending"
    })
    |> repo().insert!()
  end

  @doc """
  Runs an experiment again as a new one (a child), with `changes` over its
  input, attachments, targets or label. Same options as `run/2`.
  """
  def rerun(%Experiment{} = e, changes \\ %{}, opts \\ []) do
    changes = Map.new(changes, fn {k, v} -> {to_string(k), v} end)

    run(
      %{
        "kind" => e.kind,
        "label" => Map.get(changes, "label", e.label),
        "parent_uuid" => e.uuid,
        "input" => Map.merge(e.input || %{}, changes["input"] || %{}),
        "attachments" => Map.get(changes, "attachments", e.attachments),
        "targets" => Map.get(changes, "targets", e.targets)
      },
      opts
    )
  end

  defp start(fun) do
    case Process.whereis(PhoenixKit.TaskSupervisor) do
      nil -> Task.start(fun)
      _ -> Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, fun)
    end
  catch
    # The supervisor went away between the lookup and the call.
    :exit, _ -> {:error, :not_started}
  end

  @doc false
  # Each model in a task of its own, not linked to this one: a model's
  # crash, exit or timeout is that model's error, and `finish/2` always
  # runs, so no experiment is left "running".
  def execute(%Experiment{} = exp, opts) do
    media = load_media(exp.attachments)

    exp.results
    |> stream(&answer(exp, &1, media, opts), opts[:timeout] || 300_000)
    |> Stream.run()
  catch
    kind, reason ->
      Logger.error("[PhoenixKitAI.Experiments] run failed: #{describe(kind, reason)}")
  after
    safe_finish(exp, "No answer")
  end

  # The database can fail here too; `finish_abandoned/1` closes what this
  # could not.
  defp safe_finish(exp, unanswered) do
    finish(exp, unanswered)
  rescue
    e ->
      Logger.error("[PhoenixKitAI.Experiments] finishing a run failed: #{inspect(e.__struct__)}")
  end

  defp stream(results, fun, timeout) do
    opts = [timeout: timeout, on_timeout: :kill_task, max_concurrency: 12, ordered: false]

    case Process.whereis(PhoenixKit.TaskSupervisor) do
      nil -> Task.async_stream(results, fun, opts)
      _ -> Task.Supervisor.async_stream_nolink(PhoenixKit.TaskSupervisor, results, fun, opts)
    end
  end

  # The kind of a failure, never its message (which can hold an answer or a
  # file name).
  defp describe(:error, %{__struct__: mod}), do: inspect(mod)
  defp describe(kind, _reason), do: Atom.to_string(kind)

  @doc """
  Experiments still "running" after `minutes` (30) — the node was
  restarted mid-run — are finished: their unanswered models get an error.
  """
  def finish_abandoned(minutes \\ 30)

  # 30 minutes is far past the default model timeout (5 minutes); a caller
  # that runs experiments with a longer `timeout:` passes more.
  def finish_abandoned(minutes) do
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -minutes * 60, :second)

    from(e in Experiment, where: e.status == "running" and e.updated_at < ^cutoff)
    |> repo().all()
    |> Enum.each(&finish(&1, "Interrupted"))
  end

  defp finish(exp, unanswered) do
    results = repo().all(from(r in Result, where: r.experiment_uuid == ^exp.uuid))

    # A model still pending here crashed, was killed by the timeout or never ran.
    for r <- results, r.status in ["pending", "running"] do
      update_result(r, %{status: "error", error: %{"message" => unanswered}})
    end

    results = repo().all(from(r in Result, where: r.experiment_uuid == ^exp.uuid))

    total =
      results
      |> Enum.map(&(&1.cost || Decimal.new(0)))
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    repo().update_all(from(e in Experiment, where: e.uuid == ^exp.uuid),
      set: [
        status: "done",
        total_cost: total,
        updated_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      ]
    )

    broadcast(exp.uuid)
  end

  # Every attachment read once, shared by every model.
  defp load_media(attachments) do
    Enum.map(attachments || [], fn a ->
      case files().read(a) do
        {:ok, bytes, type} -> {:ok, a, bytes, type}
        {:error, reason} -> {:error, a, reason}
      end
    end)
  end

  defp answer(exp, %Result{} = r, media, opts) do
    update_result(r, %{status: "running"})
    broadcast(exp.uuid)

    started = System.monotonic_time(:millisecond)

    outcome =
      with {:ok, endpoint} <- endpoint_for(r),
           :ok <- media_ok(media),
           :ok <- accepts(endpoint, r.model, media, mode(exp)) do
        call(exp, r, endpoint, media, opts)
      end

    elapsed = System.monotonic_time(:millisecond) - started
    update_result(r, result_attrs(outcome, elapsed))
    broadcast(exp.uuid)
  catch
    kind, reason ->
      Logger.error("[PhoenixKitAI.Experiments] a model's call failed: #{describe(kind, reason)}")

      update_result(r, %{
        status: "error",
        error: %{"message" => "Failed (#{describe(kind, reason)})"}
      })

      broadcast(exp.uuid)
  end

  defp endpoint_for(%Result{endpoint_uuid: nil}), do: {:skip, "The endpoint was deleted"}

  defp endpoint_for(%Result{endpoint_uuid: uuid}) do
    case PhoenixKitAI.get_endpoint(uuid) do
      %Endpoint{enabled: false} -> {:skip, "The endpoint is switched off"}
      %Endpoint{} = e -> {:ok, e}
      nil -> {:skip, "The endpoint was deleted"}
    end
  end

  defp media_ok(media) do
    case Enum.find(media, &match?({:error, _, _}, &1)) do
      nil -> :ok
      {:error, a, _} -> {:error, %{"message" => "#{a["name"]} could not be read from storage"}}
    end
  end

  @doc """
  Whether a model is known to refuse one of the media kinds: `:ok`, or
  `{:skip, "Doesn't take audio"}` when its catalogue says `:no`. Unknown
  capabilities are tried.
  """
  def accepts(%Endpoint{} = endpoint, model, media, mode) do
    caps =
      endpoint
      |> Capabilities.resolved_base_url()
      |> Capabilities.lookup(model || endpoint.model)
      |> Capabilities.merge(
        if(model in [nil, endpoint.model], do: Capabilities.declared(endpoint), else: %{})
      )

    # What a part is comes from the bytes' content type, the same one the
    # part is built from (`Parts.media/3`).
    kinds = media |> Enum.map(fn {:ok, _a, _bytes, type} -> Parts.kind(type) end) |> Enum.uniq()

    caps = if match?(%Capabilities{}, caps), do: caps, else: %{}
    check(mode, kinds, caps)
  end

  # A transcript needs audio and a model that hears it; other attachments
  # are not sent.
  defp check("transcript", kinds, caps) do
    cond do
      :audio not in kinds -> {:skip, "Needs an audio file or a voice note"}
      Map.get(caps, :audio_input) == :no -> {:skip, "Doesn't take audio"}
      true -> :ok
    end
  end

  defp check(mode, kinds, caps) do
    refused = Enum.find(kinds, &(Map.get(caps, Parts.need(&1)) == :no))

    if refused,
      do: {:skip, "Doesn't take " <> Parts.kind_label(refused)},
      else: check_mode(mode, Enum.all?(kinds, &(&1 == :image)), caps)
  end

  defp check_mode("judge", false, _caps), do: {:skip, "Rating takes images and text only"}
  defp check_mode("image", false, _caps), do: {:skip, "Image answers take images and text only"}

  defp check_mode("image", true, caps) do
    if Map.get(caps, :image_output) == :no, do: {:skip, "Doesn't make images"}, else: :ok
  end

  defp check_mode(_mode, _only_images, _caps), do: :ok

  defp mode(exp), do: get_in(exp.input, ["mode"]) || "text"

  defp call(exp, r, endpoint, media, opts) do
    call_opts = call_options(exp, r, endpoint, opts)
    mode = mode(exp)

    case opts[:call] do
      fun when is_function(fun, 3) -> fun.(exp, r, media)
      _ when mode in ["image", "transcript"] -> made_call(mode, exp, endpoint, media, call_opts)
      _ -> real_call(mode, exp, endpoint, media, call_opts)
    end
  end

  defp call_options(exp, r, endpoint, opts) do
    input = exp.input || %{}

    [
      model: blank_nil(r.model) || endpoint.model,
      task: @task,
      source: "playground.experiment",
      run: "experiment:" <> exp.uuid,
      step: Integer.to_string(r.position),
      user_uuid: opts[:user_uuid] || exp.user_uuid,
      cache: false
    ]
    |> put_number(:temperature, input["temperature"])
    |> put_number(:max_tokens, input["max_tokens"])
  end

  defp real_call("judge", exp, endpoint, media, call_opts) do
    images = for {:ok, _a, bytes, type} <- media, do: %{data: bytes, content_type: type}
    text = blank_nil(exp.input["message"])

    subject = judge_subject(images, text)
    criteria = judge_criteria(exp.input["criteria"])

    opts =
      call_opts |> Keyword.delete(:max_tokens) |> put_text(:instructions, exp.input["system"])

    with {:ok, j} <- PhoenixKitAI.judge(endpoint.uuid, subject, criteria, opts) do
      {:ok,
       %{
         output: j[:summary],
         json: %{
           "scores" => j.scores,
           "total" => j.total,
           "weighted" => j.weighted,
           "normalized" => j.normalized,
           "summary" => j[:summary]
         },
         request_uuid: j[:request_uuid],
         cost: j[:cost],
         model: j[:model]
       }}
    end
  end

  defp real_call(mode, exp, endpoint, media, call_opts) do
    input = exp.input || %{}

    parts = [
      Parts.text(input["message"] || "")
      | for({:ok, a, bytes, type} <- media, do: Parts.media(bytes, type, a["name"]))
    ]

    messages = system_message(input["system"]) ++ [%{"role" => "user", "content" => parts}]
    call_opts = json_options(mode, input["schema"], call_opts)

    with {:ok, response} <- PhoenixKitAI.complete(endpoint.uuid, messages, call_opts) do
      usage = response["usage"] || %{}
      request_uuid = response["request_uuid"]

      {:ok,
       %{
         output: content(response),
         json: response["json"],
         request_uuid: request_uuid,
         model: response["model"],
         input_tokens: usage["prompt_tokens"],
         output_tokens: usage["completion_tokens"]
       }}
    end
  end

  # An image answer: with images attached, they are edited or restyled by
  # the message; without, the message is the picture to make. What comes
  # back is kept in the Playground library.
  defp made_call("image", exp, endpoint, media, call_opts) do
    input = exp.input || %{}
    prompt = [input["system"], input["message"]] |> Enum.reject(&blank?/1) |> Enum.join("\n\n")
    images = for {:ok, _a, bytes, type} <- media, do: %{data: bytes, content_type: type}
    opts = Keyword.drop(call_opts, [:temperature, :max_tokens])

    result =
      if images == [],
        do: PhoenixKitAI.generate_image(endpoint.uuid, prompt, opts),
        else: PhoenixKitAI.edit_image(endpoint.uuid, prompt, images, opts)

    with {:ok, made} <- result,
         {:ok, kept} <- keep_images(made[:images] || [], exp, call_opts[:user_uuid]) do
      {:ok,
       %{
         output: blank_nil(made[:text]),
         json: %{"images" => kept},
         request_uuid: made[:request_uuid],
         cost: made[:cost],
         model: made[:model]
       }}
    end
  end

  # A transcript: the first audio attachment written down; the message, if
  # any, is the instructions (names, spelling, what it is about).
  defp made_call("transcript", exp, endpoint, media, call_opts) do
    input = exp.input || %{}
    {:ok, _a, bytes, type} = Enum.find(media, fn {:ok, _a, _b, t} -> Parts.kind(t) == :audio end)

    opts =
      call_opts
      |> Keyword.drop([:max_tokens])
      |> put_text(
        :instructions,
        [input["system"], input["message"]] |> Enum.reject(&blank?/1) |> Enum.join("\n\n")
      )
      |> put_text(:language, input["language"])
      |> put_transport(input["transport"])

    with {:ok, t} <-
           PhoenixKitAI.transcribe(endpoint.uuid, %{data: bytes, content_type: type}, opts) do
      {:ok,
       %{
         output: t.text,
         json:
           %{
             "language" => t[:language],
             "path" => t[:transport] && to_string(t[:transport]),
             "seconds" => t[:duration]
           }
           |> Map.reject(fn {_k, v} -> is_nil(v) end),
         request_uuid: t[:request_uuid],
         cost: t[:cost],
         model: t[:model]
       }}
    end
  end

  defp put_transport(opts, "chat"), do: Keyword.put(opts, :transport, :chat)
  defp put_transport(opts, "transcriptions"), do: Keyword.put(opts, :transport, :transcriptions)
  defp put_transport(opts, _auto), do: opts

  defp keep_images([], _exp, _user), do: {:error, %{"message" => "No image came back"}}

  defp keep_images(images, exp, user_uuid) do
    images
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {img, i}, {:ok, acc} ->
      case keep_image(img, exp, i, user_uuid) do
        {:ok, kept} -> {:cont, {:ok, [kept | acc]}}
        {:error, _} -> {:halt, {:error, %{"message" => "The image could not be kept in storage"}}}
      end
    end)
    |> then(fn
      {:ok, kept} -> {:ok, Enum.reverse(kept)}
      error -> error
    end)
  end

  defp keep_image(%{data: data} = img, exp, i, user_uuid) when is_binary(data) do
    type = img[:content_type] || "image/png"
    ext = type |> String.split("/") |> List.last() |> String.replace("jpeg", "jpg")
    name = "answer-#{String.slice(exp.uuid, -6, 6)}-#{i}.#{ext}"
    files().store_bytes(data, name, type, user_uuid)
  end

  defp keep_image(%{url: url}, _exp, _i, _user) when is_binary(url),
    do: {:ok, %{"url" => url, "name" => "image", "content_type" => "image/*", "kind" => "image"}}

  defp keep_image(_img, _exp, _i, _user), do: {:error, :empty}

  defp judge_subject([], text), do: {:text, text || ""}
  defp judge_subject(images, nil), do: images
  defp judge_subject(images, text), do: %{images: images, text: text}

  defp judge_criteria(list) when is_list(list) and list != [], do: list
  defp judge_criteria(_), do: :photography

  defp system_message(system) do
    if blank?(system), do: [], else: [%{"role" => "system", "content" => system}]
  end

  defp json_options("json", %{} = schema, opts) when map_size(schema) > 0,
    do: Keyword.put(opts, :schema, schema)

  defp json_options("json", _schema, opts), do: Keyword.put(opts, :json, true)
  defp json_options(_mode, _schema, opts), do: opts

  defp content(response) do
    case Completion.extract_content(response) do
      {:ok, text} when is_binary(text) -> text
      _ -> nil
    end
  end

  defp money(%Decimal{} = d), do: d
  defp money(n) when is_float(n), do: Decimal.from_float(n)
  defp money(0), do: Decimal.new(0)

  defp money(s) when is_binary(s) do
    case Decimal.parse(s) do
      {d, ""} -> if Decimal.inf?(d) or Decimal.nan?(d), do: nil, else: d
      _ -> nil
    end
  end

  defp money(_), do: nil

  defp result_attrs({:ok, map}, elapsed) do
    # The usage row may not be written yet (`request_log_mode: :async`): the
    # result names it, and takes its cost, only when it is there.
    row = map[:request_uuid] && PhoenixKitAI.get_request(map[:request_uuid])

    %{
      status: "ok",
      output: if(is_binary(map[:output]), do: map[:output]),
      output_json: json_map(map[:json]),
      request_uuid: row && row.uuid,
      cost: money(map[:cost]) || (row && row.cost),
      latency_ms: elapsed,
      input_tokens: map[:input_tokens],
      output_tokens: map[:output_tokens],
      error: nil
    }
    |> then(fn attrs ->
      if is_binary(map[:model]),
        do: Map.put(attrs, :model, String.slice(map[:model], 0, 255)),
        else: attrs
    end)
  end

  defp result_attrs({:skip, message}, _elapsed),
    do: %{status: "skipped", error: %{"message" => message}}

  defp result_attrs({:error, %{"message" => _} = error}, elapsed),
    do: %{status: "error", error: error, latency_ms: elapsed}

  defp result_attrs({:error, reason}, elapsed) do
    %{
      status: "error",
      latency_ms: elapsed,
      error: %{"message" => Errors.message(reason), "kind" => error_kind(reason)}
    }
  end

  defp error_kind({kind, _}) when is_atom(kind), do: Atom.to_string(kind)
  defp error_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp error_kind(_), do: "error"

  defp json_map(%{} = m), do: SafeJSON.safe(m)

  defp json_map(list) when is_list(list),
    do: %{"items" => SafeJSON.safe(list)}

  defp json_map(_), do: nil

  defp update_result(r, attrs) do
    from(x in Result, where: x.uuid == ^r.uuid)
    |> repo().update_all(
      set:
        Enum.to_list(
          Map.put(attrs, :updated_at, NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second))
        )
    )
  end

  defp broadcast(uuid) do
    PubSubManager.broadcast(@topic, {:experiment_updated, uuid})
    PubSubManager.broadcast(@topic <> ":" <> uuid, {:experiment_updated, uuid})
  rescue
    _ -> :ok
  end

  # ── helpers ──────────────────────────────────────────────────────────

  # Where attachments are read from and image answers stored: the AI
  # Playground library; tests name a stand-in (`:experiment_files`).
  defp files, do: Application.get_env(:phoenix_kit_ai, :experiment_files, Files)

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank?(_), do: false

  defp blank_nil(v), do: if(blank?(v), do: nil, else: v)

  defp put_number(opts, _key, nil), do: opts
  defp put_number(opts, _key, ""), do: opts
  defp put_number(opts, key, n) when is_number(n), do: Keyword.put(opts, key, n)

  defp put_number(opts, key, s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> Keyword.put(opts, key, if(key == :max_tokens, do: trunc(f), else: f))
      :error -> opts
    end
  end

  defp put_text(opts, key, v), do: if(blank?(v), do: opts, else: Keyword.put(opts, key, v))

  @doc """
  The keys an experiment's JSON answers share, for the compare table: every
  scalar key (and `scores.<criterion>` of a judgement), in first-seen order.
  """
  def table_keys(results) do
    results
    |> Enum.flat_map(fn r -> flat_keys(r.output_json) end)
    |> Enum.uniq()
    |> Enum.take(20)
  end

  def table_value(%{output_json: nil}, _key), do: nil

  def table_value(%{output_json: json}, key) do
    case get_in(json, String.split(key, ".")) do
      %{"score" => s} -> s
      v -> v
    end
  rescue
    _ -> nil
  end

  defp flat_keys(nil), do: []

  defp flat_keys(%{"scores" => %{} = scores} = json) do
    Enum.map(Map.keys(scores), &("scores." <> &1)) ++
      (["total", "weighted"] |> Enum.filter(&Map.has_key?(json, &1)))
  end

  defp flat_keys(%{} = json) do
    for {k, v} <- json, is_binary(v) or is_number(v) or is_boolean(v), do: k
  end
end

defmodule PhoenixKitAI.Experiments.JSON do
  @moduledoc false
  # Atoms, tuples and structs into what a jsonb column keeps.
  def safe(%Decimal{} = d), do: Decimal.to_float(d)
  def safe(%_{} = s), do: s |> Map.from_struct() |> safe()
  def safe(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), safe(v)} end)
  def safe(l) when is_list(l), do: Enum.map(l, &safe/1)
  def safe(t) when is_tuple(t), do: t |> Tuple.to_list() |> safe()
  def safe(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  def safe(v), do: v
end
