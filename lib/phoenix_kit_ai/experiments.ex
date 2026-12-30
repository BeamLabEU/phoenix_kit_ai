defmodule PhoenixKitAI.Experiments do
  @moduledoc """
  The AI → Lab's items. A *run* (One-shot): one input (a system prompt, a
  message, any mix of images, audio, video and documents) sent to one or
  many models at once, each answer kept beside the others, the whole kept
  for later — labelled, starred, reopened, edited and run again as a child
  of the first.

  Each model answers on its own: a model whose catalogue says it cannot take
  one of the attachments is not called and shows "doesn't take audio";
  a provider's refusal is that model's error. The others go on.

  Output modes (`input["mode"]`):

    * `"text"` — a plain answer;
    * `"json"` — a JSON object, `input["schema"]` when given (any object
      otherwise); answers line up as a table by key;
    * `"custom"` — any format, `input["format"]`, an instruction sent after
      the system prompt ("Answer only in Morse code");
    * `"judge"` — scores against `input["criteria"]` (a list, or
      `"photography"`), through `PhoenixKitAI.judge/4`: images and text only.

  A chat (`kind: "chat"`, `start_chat/2` and `send_turn/3`, the
  Conversation tab) is a conversation kept with one model: each message goes
  to the model with the conversation so far, and the model's replies are
  its result's `output_json["replies"]`. Chats made when a chat could hold
  up to four models keep a result per model and go on with all of them.

  Calls are the `ai.playground` task of the person running them, tagged
  `run: "experiment:<uuid>"`, `step: "<position>"`, so the usage journal
  ties every row to its experiment.
  """

  import Ecto.Query
  require Logger

  alias PhoenixKit.PubSub.Manager, as: PubSubManager
  alias PhoenixKitAI.{Capabilities, Completion, Endpoint, Errors, Parts, Transcription}
  alias PhoenixKitAI.Experiments.{Experiment, Files, Result}
  alias PhoenixKitAI.Experiments.JSON, as: SafeJSON
  alias PhoenixKitAI.Json

  @topic "phoenix_kit:ai:experiments"
  @task "ai.playground"

  def topic, do: @topic
  def subscribe, do: PubSubManager.subscribe(@topic)
  def subscribe(uuid), do: PubSubManager.subscribe(@topic <> ":" <> uuid)

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # ── reading ──────────────────────────────────────────────────────────

  @doc """
  Experiments, newest first: `user:` (a user uuid), `starred: true`,
  `q:` (title, note, or any text of the input: message, system prompt, a
  chat's messages), `kind:` (`"compose"` or `"chat"`), `limit:` (50),
  `before:`.
  """
  def list(opts \\ []) do
    from(e in Experiment, order_by: [desc: e.inserted_at], limit: ^(opts[:limit] || 50))
    |> filter(:user, opts[:user])
    |> filter(:kind, opts[:kind])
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
  defp filter(q, :kind, kind) when is_binary(kind), do: where(q, [e], e.kind == ^kind)

  defp filter(q, :q, text) when is_binary(text) do
    like = "%" <> String.replace(text, ~r/([%_\\])/, "\\\\\\1") <> "%"

    where(
      q,
      [e],
      ilike(e.label, ^like) or ilike(e.note, ^like) or
        ilike(fragment("?::text", e.input), ^like)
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
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), SafeJSON.safe(v)} end)
      |> Map.take(["label", "note", "starred"])

    with {:ok, e} <- e |> Experiment.changeset(attrs) |> repo().update(stale_error_field: :uuid) do
      broadcast(e.uuid)
      {:ok, preload(e)}
    end
  end

  @doc """
  Deletes a run or a chat with its answers. Its files stay in the Lab's
  library unless `files: true`: then each file it used that no other item
  uses is moved to the trash in Storage (restorable there), and
  `{:ok, trashed}` says how many. Without the option, `:ok`.
  """
  def delete(e, opts \\ [])

  def delete(%Experiment{} = e, opts) do
    # Read again: a page's copy can be older than the files (a live call's
    # page holds the item as it was when the call began).
    uuids = if opts[:files] == true, do: file_uuids(get(e.uuid) || preload(e)), else: []

    with {:ok, _} <- repo().delete(e, stale_error_field: :uuid) do
      broadcast(e.uuid)
      if opts[:files] == true, do: {:ok, trash_unused(uuids)}, else: :ok
    end
  end

  @doc """
  Deletes a person's own runs and chats last changed more than `days` days
  ago, starred ones kept: what the Lab's "Clean up" does, when someone
  clicks it (nothing is ever deleted by itself). An old chat that got a
  message since is not old. `files: true` also trashes the files no other
  item uses, as `delete/2`. `{:ok, %{deleted: n, trashed: m}}`.
  """
  def delete_older(user_uuid, days, opts \\ [])

  def delete_older(user_uuid, days, opts)
      when is_binary(user_uuid) and is_integer(days) and days > 0 do
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -days * 86_400)

    old =
      from(e in Experiment,
        where: e.user_uuid == ^user_uuid and not e.starred,
        where: e.inserted_at < ^cutoff and e.updated_at < ^cutoff
      )

    uuids =
      if opts[:files] == true,
        do: old |> repo().all() |> repo().preload(:results) |> Enum.flat_map(&file_uuids/1),
        else: []

    # The same conditions again, not the uuids just read: an item starred or
    # continued meanwhile stays, and so do its files (`trash_unused/1`).
    {deleted, ids} = repo().delete_all(from(e in old, select: e.uuid))
    Enum.each(ids, &broadcast/1)

    {:ok, %{deleted: deleted, trashed: trash_unused(Enum.uniq(uuids))}}
  end

  def delete_older(_user_uuid, _days, _opts), do: {:ok, %{deleted: 0, trashed: 0}}

  @doc """
  Every library file an item uses: its attachments, its chat's and its
  answers', and the original of an image marked up before it was sent.
  """
  def file_uuids(%Experiment{} = e) do
    results = if is_list(e.results), do: Enum.map(e.results, & &1.output_json), else: []

    [e.attachments, e.input | results]
    |> Enum.flat_map(&collect_file_uuids/1)
    |> Enum.uniq()
  end

  defp collect_file_uuids(%{} = map) do
    own = Enum.filter([map["file_uuid"], map["marked_from"]], &is_binary/1)

    own ++ Enum.flat_map(Map.values(map), &collect_file_uuids/1)
  end

  defp collect_file_uuids(list) when is_list(list), do: Enum.flat_map(list, &collect_file_uuids/1)
  defp collect_file_uuids(_other), do: []

  # The files no item left uses, moved to the trash: a rerun shares its
  # first run's files, so one still named by another item stays. Only
  # files of the Lab's own library are touched (`Files.trash/1`).
  defp trash_unused([]), do: 0

  defp trash_unused(uuids) do
    used = still_used(uuids)

    uuids
    |> Enum.reject(&(&1 in used))
    |> Enum.count(&(files().trash(&1) == :ok))
  end

  # One read of the history, however many files are asked about.
  defp still_used(uuids) do
    named =
      for path <- ["$.**.file_uuid", "$.**.marked_from"],
          {schema, column} <- [
            {Experiment, :attachments},
            {Experiment, :input},
            {Result, :output_json}
          ] do
        from(x in schema,
          select: %{
            uuid:
              fragment(
                "jsonb_path_query(?, (?::text)::jsonpath) #>> '{}'",
                field(x, ^column),
                ^path
              )
          }
        )
      end
      |> Enum.reduce(&union_all(&2, ^&1))

    from(n in subquery(named), where: n.uuid in ^uuids, distinct: true, select: n.uuid)
    |> repo().all()
    |> MapSet.new()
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
    # A file trashed with another item, still in the composer, is in use again.
    Files.revive(exp.attachments)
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
    close(exp, "Could not be started, try again")
    {:ok, get(exp.uuid)}
  end

  defp insert_experiment!(attrs, targets, opts) do
    %Experiment{}
    |> Experiment.changeset(%{
      kind: attrs["kind"] || "compose",
      label: SafeJSON.safe(attrs["label"]),
      parent_uuid: attrs["parent_uuid"],
      user_uuid: opts[:user_uuid],
      input: SafeJSON.safe(attrs["input"] || %{}),
      attachments: attrs["attachments"] || [],
      targets: Enum.map(targets, &target_map/1),
      status: "running"
    })
    |> repo().insert!()
  end

  defp insert_result!(exp, target, position) do
    t = target_map(target)

    endpoint =
      case t do
        %{"connection_uuid" => uuid} -> connection_endpoint(uuid, t["model"])
        %{"endpoint_uuid" => uuid} when is_binary(uuid) -> PhoenixKitAI.get_endpoint(uuid)
        _ -> nil
      end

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

  # A model to ask: an endpoint (`"endpoint_uuid"`, the model optional: its
  # own), or any model straight from an AI connection (`"connection_uuid"`
  # and `"model"`), no endpoint needed — for trying a model first.
  defp target_map(target) do
    t = stringify(target)

    case blank_nil(t["connection_uuid"]) do
      nil -> Map.take(t, ["endpoint_uuid", "model"])
      uuid -> %{"connection_uuid" => uuid, "model" => t["model"]}
    end
  end

  @doc """
  The AI connections a model can be asked through without an endpoint
  (core's Integrations, the providers that chat), as
  `%{uuid, name, provider}` by name.
  """
  def connections do
    Endpoint.chat_providers()
    |> Enum.flat_map(&PhoenixKit.Integrations.list_connections/1)
    |> Enum.map(&%{uuid: &1.uuid, name: &1.name, provider: &1.data["provider"]})
    |> Enum.uniq_by(& &1.uuid)
    |> Enum.sort_by(&String.downcase(&1.name))
  rescue
    _ -> []
  end

  @doc """
  An endpoint that is not saved, for asking `model` through a connection
  directly: its provider and default address, no generation settings. Its
  usage rows name no endpoint, only the connection's name. `nil` when the
  connection is gone.
  """
  def connection_endpoint(uuid, model) when is_binary(uuid) do
    case Enum.find(connections(), &(&1.uuid == uuid)) do
      nil ->
        nil

      c ->
        %Endpoint{
          name: c.name,
          provider: c.provider,
          integration_uuid: c.uuid,
          base_url: Endpoint.default_base_url(c.provider),
          model: blank_nil(model),
          enabled: true,
          provider_settings: %{}
        }
    end
  end

  def connection_endpoint(_uuid, _model), do: nil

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

  # ── live calls ───────────────────────────────────────────────────

  @doc """
  Starts the record of a live voice call (the Lab's Conversation, Live): a
  chat (`kind: "chat"`) with `input["live"]` true and one model, the
  voice agent. What the person said is added as messages
  (`record_heard/2`), what the agent said as its replies (`record_said/2`),
  and the audio of both is kept in the AI Lab library, one clip per
  message and per answer (`store_clip/3`, `put_turn_audio/3`,
  `put_reply_audio/3`): the Lab is for finding out why an answer came out
  as it did.
  """
  def start_live(attrs, opts \\ []) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    input =
      %{"system" => attrs["system"] || "", "live" => true, "voice" => attrs["voice"]}
      |> Map.put("turns", [])

    target = %{"endpoint_uuid" => attrs["endpoint_uuid"], "model" => attrs["model"]}

    {:ok, exp} =
      repo().transaction(fn -> insert_chat!(attrs["label"], input, [target], opts) end)

    broadcast(exp.uuid)
    {:ok, get(exp.uuid)}
  end

  @doc "Adds what the person said in a live call as a message."
  def record_heard(%Experiment{uuid: uuid}, text) when is_binary(text) do
    turn = %{
      "text" => text |> SafeJSON.safe() |> String.slice(0, 8000),
      "spoken" => true,
      "attachments" => []
    }

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    from(e in Experiment,
      where: e.uuid == ^uuid,
      update: [
        set: [
          updated_at: ^now,
          input:
            fragment(
              "jsonb_set(?, '{turns}', coalesce(?->'turns', '[]'::jsonb) || jsonb_build_array(?::jsonb))",
              e.input,
              e.input,
              ^turn
            )
        ]
      ]
    )
    |> repo().update_all([])

    broadcast(uuid)
    {:ok, get(uuid)}
  end

  @doc """
  Adds what the agent said in a live call: its reply to the last message
  (`"turn"` -1 before anyone spoke); a second answer to the same message
  (after an interruption) is added to the first.
  """
  def record_said(%Experiment{uuid: uuid}, text) when is_binary(text) do
    exp = get(uuid)
    turn = length(exp.input["turns"] || []) - 1

    case exp.results do
      [r | _] ->
        replies = get_in(r.output_json || %{}, ["replies"]) || []
        text = text |> SafeJSON.safe() |> String.slice(0, 8000)

        replies =
          case Enum.split_with(replies, &(&1["turn"] == turn)) do
            {[old], rest} -> rest ++ [Map.put(old, "text", old["text"] <> "\n" <> text)]
            _ -> replies ++ [SafeJSON.safe(%{"text" => text, "turn" => turn})]
          end

        update_result(r, %{status: "ok", output: text, output_json: %{"replies" => replies}})
        broadcast(uuid)
        {:ok, get(uuid)}

      _ ->
        {:error, :no_models}
    end
  end

  @live_rate 24_000

  @doc """
  Keeps a piece of a live call — 24 kHz 16-bit mono PCM — as a WAV in the AI
  Lab library: `{:ok, clip}` (an attachment map, `"kind" => "audio"`).
  """
  def store_clip(pcm, name, user_uuid) when is_binary(pcm) and pcm != "" do
    case files().store_bytes(live_wav(pcm), name, "audio/wav", user_uuid) do
      {:ok, kept} ->
        {:ok,
         Map.merge(kept, %{
           "kind" => "audio",
           "seconds" => Float.round(byte_size(pcm) / (@live_rate * 2), 1)
         })}

      other ->
        other
    end
  end

  def store_clip(_pcm, _name, _user), do: {:error, :empty}

  defp live_wav(pcm) do
    size = byte_size(pcm)

    <<"RIFF", size + 36::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      @live_rate::little-32, @live_rate * 2::little-32, 2::little-16, 16::little-16, "data",
      size::little-32, pcm::binary>>
  end

  @doc """
  Puts the recording of what the person said on message `index` of a live
  call (`turn["attachments"]`, so it plays like any recording sent).
  """
  def put_turn_audio(%Experiment{uuid: uuid}, index, clip) when is_integer(index) do
    exp = get(uuid)
    turns = exp.input["turns"] || []

    case Enum.at(turns, index) do
      %{} = turn ->
        turn = Map.update(turn, "attachments", [clip], &(&1 ++ [clip]))
        input = Map.put(exp.input, "turns", List.replace_at(turns, index, turn))
        repo().update_all(from(e in Experiment, where: e.uuid == ^uuid), set: [input: input])
        broadcast(uuid)
        {:ok, get(uuid)}

      _ ->
        {:error, :no_message}
    end
  end

  @doc """
  Puts the agent's speech on its answer to message `turn` of a live call
  (`reply["audio"]`; a second answer to the same message, after an
  interruption, goes to `reply["more_audio"]`). An answer whose words never
  came gets a reply of its own.
  """
  def put_reply_audio(%Experiment{uuid: uuid}, turn, clip) when is_integer(turn) do
    case get(uuid) do
      %{results: [r | _]} ->
        replies = get_in(r.output_json || %{}, ["replies"]) || []

        replies =
          case Enum.split_with(replies, &(&1["turn"] == turn)) do
            {[%{"audio" => %{}} = old], rest} ->
              rest ++ [Map.update(old, "more_audio", [clip], &(&1 ++ [clip]))]

            {[old], rest} ->
              rest ++ [Map.put(old, "audio", clip)]

            _ ->
              replies ++ [%{"text" => "", "turn" => turn, "audio" => clip}]
          end
          |> Enum.sort_by(& &1["turn"])

        update_result(r, %{output_json: Map.put(r.output_json || %{}, "replies", replies)})
        broadcast(uuid)
        {:ok, get(uuid)}

      _ ->
        {:error, :no_models}
    end
  end

  @doc "Adds what a stretch of a live call cost to the conversation's total."
  def add_live_cost(%Experiment{uuid: uuid}, %Decimal{} = cost) do
    from(r in Result,
      where: r.experiment_uuid == ^uuid and r.position == 0,
      update: [set: [cost: fragment("coalesce(?, 0) + ?", r.cost, type(^cost, :decimal))]]
    )
    |> repo().update_all([])

    broadcast(uuid)
    :ok
  end

  # ── chats ────────────────────────────────────────────────────────────

  @max_chat_models 4

  @doc """
  Starts a chat with its model (`targets`; the Lab sends one, and up to
  four are taken, as older chats had), an optional `label`
  and `input["system"]`. Nothing is sent until `send_turn/3`.
  """
  def start_chat(attrs, opts \\ []) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    targets = attrs |> Map.get("targets", []) |> Enum.take(@max_chat_models)

    if targets == [] do
      {:error, :no_models}
    else
      input = Map.merge(%{"system" => ""}, attrs["input"] || %{}) |> Map.put("turns", [])

      {:ok, exp} =
        repo().transaction(fn -> insert_chat!(attrs["label"], input, targets, opts) end)

      broadcast(exp.uuid)
      {:ok, get(exp.uuid)}
    end
  end

  # A chat starts done, each model with no replies yet.
  defp insert_chat!(label, input, targets, opts) do
    exp =
      insert_experiment!(
        %{"kind" => "chat", "label" => label, "input" => input},
        targets,
        opts
      )

    targets |> Enum.with_index() |> Enum.each(fn {t, i} -> insert_result!(exp, t, i) end)

    repo().update_all(from(r in Result, where: r.experiment_uuid == ^exp.uuid),
      set: [status: "ok", output_json: %{"replies" => []}]
    )

    repo().update_all(from(e in Experiment, where: e.uuid == ^exp.uuid), set: [status: "done"])
    exp
  end

  @doc """
  Moves a one-model chat to another endpoint and model, from its next
  message on: the conversation so far goes to the new model, and each reply
  keeps the model that wrote it (`"model"`). An empty `model` is the
  endpoint's own. `source` is an endpoint's uuid or `{:connection, uuid}`
  (any model straight from a connection; then `model` is needed).
  `{:error, :busy}` while a message is being answered.
  """
  def switch_model(
        %Experiment{kind: "chat", results: [%Result{} = r]} = exp,
        source,
        model
      ) do
    model = blank_nil(if is_binary(model), do: String.trim(model))

    with %Endpoint{} = endpoint <- switch_source(source, model),
         %Experiment{status: "done"} <- get(exp.uuid) || {:error, :not_found} do
      model = model || endpoint.model

      target =
        case source do
          {:connection, uuid} -> %{"connection_uuid" => uuid, "model" => model}
          _ -> %{"endpoint_uuid" => endpoint.uuid, "model" => model}
        end

      repo().transaction(fn ->
        r
        |> Ecto.Changeset.change(
          endpoint_uuid: endpoint.uuid,
          endpoint_name: endpoint.name,
          model: model
        )
        |> repo().update!()

        from(e in Experiment, where: e.uuid == ^exp.uuid)
        |> repo().update_all(set: [targets: [target]])
      end)

      broadcast(exp.uuid)
      {:ok, get(exp.uuid)}
    else
      %Experiment{} -> {:error, :busy}
      {:error, _} = error -> error
    end
  end

  def switch_model(_exp, _source, _model), do: {:error, :not_switchable}

  defp switch_source({:connection, _uuid}, nil), do: {:error, :model_required}

  defp switch_source({:connection, uuid}, model),
    do: connection_endpoint(uuid, model) || {:error, :connection_not_found}

  defp switch_source(uuid, _model) when is_binary(uuid),
    do: PhoenixKitAI.get_endpoint(uuid) || {:error, :endpoint_not_found}

  defp switch_source(_source, _model), do: {:error, :endpoint_not_found}

  @doc """
  Sends one message of a chat (`%{"text" => …, "attachments" => [...]}`) to
  every model in it; each answers with its own conversation so far. The
  message may name what its reply is made of (`"outputs"`, any of text,
  image and audio) and the speaking model and voice (`"voice_model"`,
  `"voice"`); without them the chat's own settings hold.
  `{:error, :busy}` while the last message is still being answered,
  `{:error, :empty_input}` for nothing to send. Options as `run/2`.
  """
  def send_turn(exp, turn, opts \\ [])

  def send_turn(%Experiment{kind: "chat"} = exp, turn, opts) do
    turn = Map.new(turn, fn {k, v} -> {to_string(k), v} end)
    text = if is_binary(turn["text"]), do: turn["text"], else: ""
    attachments = turn["attachments"] || []

    with :ok <- not_empty(text, attachments),
         {:ok, exp} <- claim_turn(exp, SafeJSON.safe(turn_entry(text, attachments, turn))) do
      Files.revive(attachments)
      broadcast(exp.uuid)
      answer_turn(exp, opts)
    end
  end

  def send_turn(_exp, _turn, _opts), do: {:error, :not_a_chat}

  # A message as stored: its words, files and, when it names them, the
  # reply's formats and voice.
  defp turn_entry(text, attachments, turn) do
    entry = %{"text" => text, "attachments" => attachments}

    entry =
      if is_list(turn["outputs"]),
        do: Map.put(entry, "outputs", outputs(%{"outputs" => turn["outputs"]})),
        else: entry

    entry =
      if turn["reply"] in ["auto", "fixed"],
        do: Map.put(entry, "reply", turn["reply"]),
        else: entry

    Enum.reduce(
      ~w(picture_model voice_source voice_model voice),
      entry,
      &put_turn_text(&2, &1, turn[&1])
    )
  end

  defp put_turn_text(entry, key, v) when is_binary(v),
    do: Map.put(entry, key, String.slice(String.trim(v), 0, 200))

  defp put_turn_text(entry, _key, _v), do: entry

  @doc """
  What the reply to message `i` of a chat was asked to be: the message's
  own `"outputs"`, else the chat's (`chat_outputs/1`).
  """
  def turn_outputs(%Experiment{input: input}, i) when is_integer(i) do
    case Enum.at(input["turns"] || [], i) do
      %{"outputs" => outs} when is_list(outs) -> outputs(%{"outputs" => outs})
      _ -> chat_outputs(input)
    end
  end

  # The last message's own formats and voice, over the chat's, for the
  # calls answering it.
  defp with_turn_settings(%Experiment{input: input} = exp, turns) do
    last = List.last(turns) || %{}

    input =
      Enum.reduce(
        ~w(outputs reply picture_model voice_source voice_model voice),
        input,
        fn key, acc ->
          if Map.has_key?(last, key), do: Map.put(acc, key, last[key]), else: acc
        end
      )

    %{exp | input: input}
  end

  defp not_empty(text, attachments) do
    if blank?(text) and attachments == [], do: {:error, :empty_input}, else: :ok
  end

  defp answer_turn(exp, opts) do
    if opts[:sync] do
      execute_turn(exp, opts)
      {:ok, get(exp.uuid)}
    else
      started(exp, start(fn -> execute_turn(exp, opts) end))
    end
  end

  # The turn is added only while nothing is being answered: one conditional
  # UPDATE, so two sends at once cannot both start.
  defp claim_turn(exp, turn) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    {count, _} =
      from(e in Experiment,
        where: e.uuid == ^exp.uuid and e.status == "done",
        update: [
          set: [
            status: "running",
            updated_at: ^now,
            input:
              fragment(
                "jsonb_set(?, '{turns}', coalesce(?->'turns', '[]'::jsonb) || jsonb_build_array(?::jsonb))",
                e.input,
                e.input,
                ^turn
              )
          ]
        ]
      )
      |> repo().update_all([])

    if count == 1 do
      from(r in Result, where: r.experiment_uuid == ^exp.uuid)
      |> repo().update_all(set: [status: "running", updated_at: now])

      {:ok, get(exp.uuid)}
    else
      {:error, :busy}
    end
  end

  @doc false
  def execute_turn(%Experiment{} = exp, opts) do
    turns = exp.input["turns"] || []
    media = Enum.map(turns, &load_media(&1["attachments"]))
    exp = with_turn_settings(exp, turns)

    exp.results
    |> stream(&reply(exp, &1, turns, media, opts), opts[:timeout] || 300_000)
    |> Stream.run()
  catch
    kind, reason ->
      Logger.error("[PhoenixKitAI.Experiments] chat turn failed: #{describe(kind, reason)}")
  after
    safe_finish_turn(exp)
  end

  defp reply(exp, %Result{} = r, turns, media, opts) do
    started = System.monotonic_time(:millisecond)

    outcome =
      with {:ok, endpoint} <- endpoint_for(r, exp),
           # Only this message's files must be there: one deleted from an
           # earlier message must not end the conversation.
           :ok <- media_ok(List.last(media) || []),
           :ok <- accepts(endpoint, r.model, List.last(media) || [], chat_check_key(exp)) do
        chat_call(exp, r, endpoint, turns, media, opts)
      end

    elapsed = System.monotonic_time(:millisecond) - started
    add_reply(r, reply_entry(outcome, elapsed), length(turns) - 1)
    broadcast(exp.uuid)
  catch
    kind, reason ->
      Logger.error("[PhoenixKitAI.Experiments] a chat reply failed: #{describe(kind, reason)}")
      add_reply(r, %{"error" => "Failed (#{describe(kind, reason)})"}, length(turns) - 1)
      broadcast(exp.uuid)
  end

  defp chat_call(exp, r, endpoint, turns, media, opts) do
    case opts[:call] do
      fun when is_function(fun, 4) ->
        fun.(exp, r, turns, media)

      _ ->
        call_opts =
          call_options(exp, r, endpoint, opts)
          |> Keyword.put(:step, "#{r.position}:#{length(turns)}")

        chat_reply(chat_outputs(exp.input), exp, r, endpoint, turns, media, call_opts)
    end
  end

  # What a reply is made of decides the call: a picture, a speaking model's
  # own voice, or written words (read aloud afterwards with Audio on).
  defp chat_reply(outs, exp, r, endpoint, turns, media, call_opts) do
    cond do
      auto?(exp.input) ->
        chat_auto(exp, r, endpoint, turns, media, call_opts)

      "image" in outs ->
        with {:ok, answer} <- chat_picture(exp, r, endpoint, turns, media, call_opts) do
          {:ok, maybe_speak_reply(answer, exp, endpoint, call_opts)}
        end

      "audio" in outs and speaking_model?(call_opts[:model] || endpoint.model) ->
        chat_spoken(exp, r, endpoint, turns, media, call_opts)

      true ->
        chat_written(exp, r, endpoint, turns, media, call_opts)
    end
  end

  # A written reply with the whole thread, read aloud afterwards with Audio on.
  defp chat_written(exp, r, endpoint, turns, media, call_opts) do
    messages = system_message(exp.input["system"]) ++ thread(r, turns, media)

    with {:ok, response} <- PhoenixKitAI.complete(endpoint, messages, call_opts) do
      answer = %{
        output: content(response),
        request_uuid: response["request_uuid"],
        model: response["model"]
      }

      {:ok, maybe_speak_reply(answer, exp, endpoint, call_opts)}
    end
  end

  @doc """
  Whether a chat (or a message of it) leaves pictures to the model: `"reply"
  => "auto"`. The model answers in words and draws only when the message
  asks for a picture; `"outputs"` then says only whether replies are also
  spoken. A chat saved before Auto existed reads as fixed.
  """
  def auto?(%{"reply" => "auto"}), do: true
  def auto?(_input), do: false

  @default_picture_model "google/gemini-2.5-flash-image"

  @doc "The model that draws for a text model in Auto (`input[\"picture_model\"]`)."
  def picture_model(input) when is_map(input),
    do: blank_nil(input["picture_model"]) || @default_picture_model

  def picture_model(_input), do: @default_picture_model

  @auto_hint "Answer in words. Make or change a picture only when the person asks for one."

  # Auto: a model that draws itself is asked for words and, when fitting, a
  # picture; any other model gets a make_picture tool and a picture model
  # draws when it calls it; a model that takes no tools just writes.
  defp chat_auto(exp, r, endpoint, turns, media, call_opts) do
    model = call_opts[:model] || endpoint.model
    caps = model_caps(endpoint, model)

    result =
      cond do
        Map.get(caps, :image_output) == :yes ->
          chat_auto_drawing(exp, r, endpoint, turns, media, call_opts)

        Map.get(caps, :tools) != :no ->
          chat_with_picture_tool(exp, r, endpoint, turns, media, call_opts)

        true ->
          chat_written_only(exp, r, turns, media, endpoint, call_opts)
      end

    with {:ok, answer} <- result, do: {:ok, maybe_speak_reply(answer, exp, endpoint, call_opts)}
  end

  defp model_caps(endpoint, model) do
    caps =
      endpoint
      |> Capabilities.resolved_base_url()
      |> Capabilities.lookup(model)
      |> Capabilities.merge(
        if(model == endpoint.model, do: Capabilities.declared(endpoint), else: %{})
      )

    if match?(%Capabilities{}, caps), do: Map.from_struct(caps), else: %{}
  end

  # A drawing model on its own: the conversation as one prompt, the pictures
  # attached (else its last) as what it may change; words alone are a reply.
  defp chat_auto_drawing(exp, r, endpoint, turns, media, call_opts) do
    prompt =
      [exp.input["system"], @auto_hint, conversation_prompt(r, turns)]
      |> Enum.reject(&blank?/1)
      |> Enum.join("\n\n")

    images =
      case attached_images(media) do
        [] -> last_pictures(r, length(turns) - 2)
        attached -> attached
      end

    opts =
      call_opts
      |> Keyword.drop([:temperature, :max_tokens])
      |> words_with_pictures(%{"outputs" => ["text", "image"]}, endpoint)

    _ = PhoenixKitAI.take_unparsed_cost()

    result =
      if images == [],
        do: PhoenixKitAI.generate_image(endpoint, prompt, opts),
        else: PhoenixKitAI.edit_image(endpoint, prompt, images, opts)

    case result do
      {:ok, made} ->
        with {:ok, kept} <- keep_images(made[:images] || [], exp, call_opts[:user_uuid]) do
          {:ok,
           %{
             output: blank_nil(made[:text]),
             images: kept,
             request_uuid: made[:request_uuid],
             cost: made[:cost],
             model: made[:model]
           }}
        end

      # It chose to answer in words.
      # Its row is written, unparsed (it was billed): the cost is the reply's.
      {:error, {:no_image_in_response, text}} when is_binary(text) and text != "" ->
        {:ok, %{output: text, cost: PhoenixKitAI.take_unparsed_cost()}}

      other ->
        other
    end
  end

  defp attached_images(media) do
    for {:ok, _a, bytes, type} <- List.last(media) || [],
        Parts.kind(type) == :image,
        do: %{data: bytes, content_type: type}
  end

  defp picture_tool do
    %{
      "type" => "function",
      "function" => %{
        "name" => "make_picture",
        "description" =>
          "Make a picture when the person asks for one, or change the last picture of " <>
            "this conversation (or the one they attached). Only when a picture is asked for.",
        "parameters" => %{
          "type" => "object",
          "properties" => %{
            "prompt" => %{
              "type" => "string",
              "description" => "The whole picture described, or the change to make."
            },
            "change_last" => %{
              "type" => "boolean",
              "description" => "true to change the last or attached picture, false for a new one"
            }
          },
          "required" => ["prompt"]
        }
      }
    }
  end

  # A text model with a make_picture tool: when it calls it, the picture
  # model draws (or changes the last picture) and both costs are the reply's.
  defp chat_with_picture_tool(exp, r, endpoint, turns, media, call_opts) do
    system = [exp.input["system"], @auto_hint] |> Enum.reject(&blank?/1) |> Enum.join("\n\n")
    messages = system_message(system) ++ thread(r, turns, media)

    with {:ok, response} <-
           PhoenixKitAI.complete(
             endpoint,
             messages,
             Keyword.merge(call_opts, tools: [picture_tool()], tool_choice: "auto")
           ) do
      words = blank_nil(content(response))
      row = response["request_uuid"]

      case picture_call(response) do
        nil ->
          {:ok, %{output: words || "", request_uuid: row, model: response["model"]}}

        args ->
          base = %{output: words, request_uuid: row, model: response["model"]}
          _ = PhoenixKitAI.take_unparsed_cost()
          {:ok, with_picture(base, draw_for(exp, r, endpoint, turns, media, call_opts, args))}
      end
    end
  end

  defp with_picture(base, {:ok, drawn}),
    do:
      Map.merge(base, %{
        images: drawn.images,
        extra_cost: drawn.cost,
        drawn_by: drawn.model,
        picture_prompt: drawn.prompt
      })

  # A picture model that answered in words was billed (its row is unparsed,
  # with its cost): that cost is the reply's too.
  defp with_picture(base, {:error, reason}) do
    base
    |> Map.merge(%{output: base.output || "", picture_error: picture_error(reason)})
    |> then(fn reply ->
      case PhoenixKitAI.take_unparsed_cost() do
        nil -> reply
        cost -> Map.put(reply, :extra_cost, cost)
      end
    end)
  end

  defp picture_call(response) do
    Enum.find_value(PhoenixKitAI.extract_tool_calls(response), fn
      %{"function" => %{"name" => "make_picture", "arguments" => args}} -> picture_args(args)
      _ -> nil
    end)
  end

  defp picture_args(args) when is_binary(args) do
    case Json.decode(args) do
      {:ok, map} -> picture_args(map)
      _ -> nil
    end
  end

  defp picture_args(%{"prompt" => p} = args) when is_binary(p) and p != "", do: args
  defp picture_args(_args), do: nil

  defp draw_for(exp, r, endpoint, turns, media, call_opts, args) do
    model = picture_model(exp.input)

    images = pictures_to_change(media, r, turns, args["change_last"] == true)

    opts =
      call_opts
      |> Keyword.drop([:temperature, :max_tokens])
      |> Keyword.put(:model, model)
      |> Keyword.put(:step, to_string(call_opts[:step]) <> ":picture")
      # OpenRouter reports a picture's cost on the chat path only.
      |> words_with_pictures(%{"outputs" => ["text", "image"]}, endpoint)

    result =
      if images == [],
        do: PhoenixKitAI.generate_image(endpoint, args["prompt"], opts),
        else: PhoenixKitAI.edit_image(endpoint, args["prompt"], images, opts)

    with {:ok, made} <- result,
         {:ok, kept} <- keep_images(made[:images] || [], exp, call_opts[:user_uuid]) do
      {:ok,
       %{
         images: kept,
         cost: made_cost(made),
         model: made[:model] || model,
         prompt: args["prompt"]
       }}
    end
  end

  # The pictures attached to the message, else (asked to change it) the
  # model's last picture, else none: a new one.
  defp pictures_to_change(media, r, turns, change_last?) do
    case attached_images(media) do
      [] when change_last? -> last_pictures(r, length(turns) - 2)
      [] -> []
      attached -> attached
    end
  end

  # A picture's cost: the call's, else its usage row's.
  defp made_cost(made) do
    case money(made[:cost]) do
      nil ->
        row = made[:request_uuid] && PhoenixKitAI.get_request(made[:request_uuid])
        row && row.cost

      cost ->
        cost
    end
  end

  defp picture_error(%{"message" => m}), do: m
  defp picture_error(reason), do: Errors.message(reason)

  # A model that takes no tools: words only, the Auto hint in its system prompt.
  defp chat_written_only(exp, r, turns, media, endpoint, call_opts) do
    system = [exp.input["system"], @auto_hint] |> Enum.reject(&blank?/1) |> Enum.join("\n\n")
    messages = system_message(system) ++ thread(r, turns, media)

    with {:ok, response} <- PhoenixKitAI.complete(endpoint, messages, call_opts) do
      {:ok,
       %{
         output: content(response),
         request_uuid: response["request_uuid"],
         model: response["model"]
       }}
    end
  end

  @doc """
  What a chat's replies are made of: any of `"text"`, `"image"` and
  `"audio"` (`input["outputs"]`). A chat saved when a reply was text or
  voice (`input["reply_as"]`) reads as text, or text and audio.
  """
  def chat_outputs(input) when is_map(input) do
    cond do
      is_list(input["outputs"]) -> outputs(input)
      input["reply_as"] == "voice" -> ["text", "audio"]
      true -> ["text"]
    end
  end

  def chat_outputs(_input), do: ["text"]

  defp chat_check_key(exp) do
    cond do
      auto?(exp.input) -> "text"
      "image" in chat_outputs(exp.input) -> "image"
      true -> "text"
    end
  end

  # A picture in reply: the image models take one prompt, so the
  # conversation so far is written into it, and the pictures of the last
  # message are what is edited. With Text on too an OpenRouter model also
  # writes (the chat path).
  defp chat_picture(exp, r, endpoint, turns, media, call_opts) do
    prompt =
      [exp.input["system"], conversation_prompt(r, turns)]
      |> Enum.reject(&blank?/1)
      |> Enum.join("\n\n")

    images =
      case for {:ok, _a, bytes, type} <- List.last(media) || [],
               Parts.kind(type) == :image,
               do: %{data: bytes, content_type: type} do
        [] -> last_pictures(r, length(turns) - 2)
        attached -> attached
      end

    opts =
      call_opts
      |> Keyword.drop([:temperature, :max_tokens])
      |> words_with_pictures(%{"outputs" => chat_outputs(exp.input)}, endpoint)

    result =
      if images == [],
        do: PhoenixKitAI.generate_image(endpoint, prompt, opts),
        else: PhoenixKitAI.edit_image(endpoint, prompt, images, opts)

    with {:ok, made} <- result,
         {:ok, kept} <- keep_images(made[:images] || [], exp, call_opts[:user_uuid]) do
      {:ok,
       %{
         output: blank_nil(made[:text]),
         images: kept,
         request_uuid: made[:request_uuid],
         cost: made[:cost],
         model: made[:model]
       }}
    end
  end

  # A message with no picture of its own changes the model's last picture
  # ("now make it yellow"): its pictures are read back from the library.
  # The newest reply up to that message that has any: words may have been
  # exchanged since.
  defp last_pictures(r, turn) do
    replies = get_in(r.output_json || %{}, ["replies"]) || []

    newest =
      replies
      |> Enum.filter(&(&1["turn"] <= turn and match?([_ | _], &1["images"])))
      |> Enum.max_by(& &1["turn"], fn -> %{} end)

    for kept <- newest["images"] || [],
        {:ok, bytes, type} <- [files().read(kept)],
        do: %{data: bytes, content_type: type}
  end

  # A speaking model (openai/gpt-audio…) answers in its own voice, in one
  # call: text only, the conversation written into its message.
  defp chat_spoken(exp, r, endpoint, turns, media, call_opts) do
    if (List.last(media) || []) != [] do
      {:skip, "A speaking model answers text only"}
    else
      opts =
        call_opts
        |> Keyword.drop([:max_tokens, :temperature])
        |> Keyword.put(:answer, true)
        |> put_text(:instructions, exp.input["system"])
        |> put_text(:voice, exp.input["voice"])

      endpoint = %{endpoint | model: call_opts[:model] || endpoint.model}

      with {:ok, spoken} <- PhoenixKitAI.speak(endpoint, conversation_prompt(r, turns), opts),
           {:ok, kept} <- keep_audio(spoken, exp, call_opts[:user_uuid]) do
        {:ok,
         %{
           output: blank_nil(spoken[:transcript]) || "",
           audio: kept,
           request_uuid: spoken[:request_uuid],
           cost: spoken[:cost],
           model: spoken[:model]
         }}
      end
    end
  end

  # The last message alone when it is the first; else the conversation so
  # far as text, for the calls that take one prompt.
  defp conversation_prompt(r, turns) do
    last = List.last(turns)["text"] || ""

    case Enum.drop(turns, -1) do
      [] ->
        last

      earlier ->
        lines =
          earlier
          |> Enum.with_index()
          |> Enum.flat_map(fn {turn, i} ->
            ["Person: " <> (turn["text"] || "")] ++ said_line(reply_to(r, i))
          end)

        "Conversation so far:\n" <>
          Enum.join(lines, "\n") <> "\n\nAnswer the person's last message:\n" <> last
    end
  end

  # This model's words to an earlier message (with a note of any picture it
  # made); a failed reply adds no line.
  defp said_line(reply) do
    case said(reply) do
      nil -> []
      words -> ["You: " <> words]
    end
  end

  # What a reply said, for the conversation sent next time: its words and,
  # when it made pictures, a note of them, so the model knows it drew.
  defp said(%{} = reply) do
    words = if is_binary(reply["text"]), do: String.trim(reply["text"]), else: ""

    note =
      case reply["images"] do
        [_ | _] -> "(I made a picture: " <> (reply["picture_prompt"] || "as asked") <> ")"
        _ -> ""
      end

    case String.trim(words <> " " <> note) do
      "" -> nil
      text -> text
    end
  end

  defp said(_reply), do: nil

  # "Reply as voice": the model's answer, read aloud by a speaking model
  # (`input["voice_model"]`, on the same connection) and kept with the reply.
  # A reply that could not be spoken keeps its text and says why.
  @default_voice_model "openai/gpt-audio-mini"

  # Who reads an answer aloud: the endpoint picked for it
  # (`input["voice_source"]`, its own model unless a speaking model is
  # named), else the answering model's endpoint with the speaking model or
  # the default one.
  defp voice_endpoint(input, endpoint) do
    named = blank_nil(input["voice_model"])

    with source when is_binary(source) <- blank_nil(input["voice_source"]),
         %Endpoint{} = picked <- source_endpoint(source, named) do
      {picked, named || picked.model || @default_voice_model}
    else
      _ -> {endpoint, named || @default_voice_model}
    end
  end

  @doc """
  The endpoint a picker's value names: `"c:<uuid>"` is a connection (an
  unsaved endpoint asking `model`), else an endpoint's uuid (`"e:"` optional).
  """
  def source_endpoint("c:" <> uuid, model), do: connection_endpoint(uuid, model)
  def source_endpoint("e:" <> uuid, _model), do: PhoenixKitAI.get_endpoint(uuid)
  def source_endpoint(uuid, _model) when is_binary(uuid), do: PhoenixKitAI.get_endpoint(uuid)
  def source_endpoint(_source, _model), do: nil

  # The voices offered are OpenAI's; a speech-only provider (ElevenLabs) knows
  # none of them and reads in its endpoint's default voice.
  defp put_reader_voice(opts, %Endpoint{provider: provider}, voice) do
    if Endpoint.speech_only?(provider), do: opts, else: put_text(opts, :voice, voice)
  end

  defp maybe_speak_reply(
         %{output: text} = answer,
         %{input: input} = exp,
         endpoint,
         call_opts
       )
       when is_binary(text) and text != "" do
    if "audio" in chat_outputs(input),
      do: speak_reply(answer, exp, endpoint, call_opts),
      else: answer
  end

  defp maybe_speak_reply(answer, exp, _endpoint, _call_opts) do
    if "audio" in chat_outputs(exp.input) and answer[:images],
      do: Map.put(answer, :audio_error, "No words to speak"),
      else: answer
  end

  defp speak_reply(%{output: text} = answer, exp, endpoint, call_opts) do
    input = exp.input
    {endpoint, model} = voice_endpoint(input, endpoint)

    opts =
      call_opts
      |> Keyword.drop([:max_tokens, :temperature, :model])
      |> Keyword.put(:step, to_string(call_opts[:step]) <> ":voice")
      |> put_reader_voice(endpoint, input["voice"])

    with {:ok, spoken} <- PhoenixKitAI.speak(%{endpoint | model: model}, text, opts),
         {:ok, kept} <- keep_audio(spoken, exp, call_opts[:user_uuid]) do
      Map.merge(answer, %{audio: kept, voice_cost: spoken[:cost]})
    else
      {:error, %{"message" => message}} -> Map.put(answer, :audio_error, message)
      {:error, reason} -> Map.put(answer, :audio_error, Errors.message(reason))
    end
  end

  @doc """
  A chat model's reply to message `i` (0-based), or nil: replies carry the
  number of the message they answer.
  """
  def reply_to(%Result{} = r, i) do
    Enum.find(get_in(r.output_json || %{}, ["replies"]) || [], &(&1["turn"] == i))
  end

  # One model's conversation: every message, and this model's answer to
  # each (a failed answer leaves only the message).
  defp thread(r, turns, media) do
    turns
    |> Enum.zip(media)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{turn, turn_media}, i} ->
      parts =
        for(
          {:ok, a, bytes, type} <- turn_media,
          do: Parts.media(bytes, type, a["name"])
        )

      text =
        if blank?(turn["text"]) and parts == [],
          do: "(a file that is no longer available)",
          else: turn["text"]

      user = %{"role" => "user", "content" => with_text(text, parts)}

      case said(reply_to(r, i)) do
        nil -> [user]
        words -> [user, %{"role" => "assistant", "content" => words}]
      end
    end)
  end

  # A message of files alone has no text part: Anthropic refuses an empty one.
  defp with_text(text, parts) do
    if blank?(text) and parts != [], do: parts, else: [Parts.text(text || "") | parts]
  end

  defp reply_entry({:ok, map}, elapsed) do
    row = map[:request_uuid] && PhoenixKitAI.get_request(map[:request_uuid])

    cost =
      (money(map[:cost]) || (row && row.cost))
      |> add_cost(money(map[:voice_cost]))
      |> add_cost(money(map[:extra_cost]))

    %{
      "text" => map[:output] || "",
      "model" => map[:model],
      "latency_ms" => elapsed,
      "cost" => cost && Decimal.to_string(cost),
      "request_uuid" => row && row.uuid,
      "audio" => map[:audio],
      "images" => map[:images],
      "audio_error" => map[:audio_error],
      "drawn_by" => map[:drawn_by],
      "picture_prompt" => map[:picture_prompt],
      "picture_error" => map[:picture_error]
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp reply_entry({:skip, message}, _elapsed), do: %{"error" => message, "skipped" => true}
  defp reply_entry({:error, %{"message" => message}}, _elapsed), do: %{"error" => message}
  defp reply_entry({:error, reason}, _elapsed), do: %{"error" => Errors.message(reason)}

  defp add_cost(nil, b), do: b
  defp add_cost(a, nil), do: a
  defp add_cost(a, b), do: Decimal.add(a, b)

  # Each model's row is its own: only its task writes it. A reply already
  # there for the message (a late answer after "No answer") is kept.
  defp add_reply(r, entry, turn) do
    current = repo().get(Result, r.uuid)
    previous = get_in(current.output_json || %{}, ["replies"]) || []

    replies =
      if Enum.any?(previous, &(&1["turn"] == turn)),
        do: previous,
        else: previous ++ [SafeJSON.safe(Map.put(entry, "turn", turn))]

    # The column also carries what a live call billed into it (`add_live_cost/2`,
    # a SQL increment their replies never see): add only the DELTA of the
    # replies' cost, so a late answer for a turn already answered changes
    # nothing and the accumulated live spend is not wiped.
    cost =
      Decimal.add(
        current.cost || Decimal.new(0),
        Decimal.sub(reply_cost(replies), reply_cost(previous))
      )

    update_result(current, %{
      status: if(entry["error"], do: "error", else: "ok"),
      output: entry["text"],
      output_json: %{"replies" => replies},
      error: if(entry["error"], do: %{"message" => entry["error"]}),
      cost: cost,
      latency_ms: entry["latency_ms"]
    })
  end

  defp reply_cost(replies) do
    replies
    |> Enum.map(&(&1["cost"] && Decimal.new(&1["cost"])))
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  # A model still "running" here never answered: it gets an error reply.
  defp safe_finish_turn(exp, unanswered \\ "No answer") do
    turn = length(exp.input["turns"] || []) - 1

    for r <- repo().all(from(r in Result, where: r.experiment_uuid == ^exp.uuid)),
        r.status == "running" do
      add_reply(r, %{"error" => unanswered}, turn)
    end

    finish(exp, unanswered)
  rescue
    e ->
      Logger.error(
        "[PhoenixKitAI.Experiments] finishing a chat turn failed: #{inspect(e.__struct__)}"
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
    |> stream(&answer(exp, &1, media, opts), opts[:timeout] || run_timeout(exp, media))
    |> Stream.run()
  catch
    kind, reason ->
      Logger.error("[PhoenixKitAI.Experiments] run failed: #{describe(kind, reason)}")
  after
    safe_finish(exp, "No answer")
  end

  # A model has 5 minutes; a transcript has them for each audio file, since
  # it asks once per file, but less than `finish_abandoned/1`'s 30 minutes.
  defp run_timeout(exp, media) do
    clips = Enum.count(media, &match?({:ok, _, _, "audio/" <> _}, &1))

    if check_key(exp) == "transcript",
      do: min(300_000 * max(clips, 1), 1_500_000),
      else: 300_000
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
    |> Enum.each(&close(&1, "Interrupted"))
  end

  # A chat shows a message's failure in its reply, a run in its result.
  defp close(%Experiment{kind: "chat"} = chat, why), do: safe_finish_turn(chat, why)
  defp close(run, why), do: finish(run, why)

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
      with {:ok, endpoint} <- endpoint_for(r, exp),
           :ok <- media_ok(media),
           :ok <- accepts(endpoint, r.model, media, check_key(exp)),
           :ok <- speaks_here(exp, r, endpoint, media) do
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

  defp endpoint_for(%Result{endpoint_uuid: nil} = r, exp) do
    case Enum.at(exp.targets || [], r.position) do
      %{"connection_uuid" => uuid} ->
        case connection_endpoint(uuid, r.model) do
          nil -> {:skip, "The connection was deleted"}
          %Endpoint{model: nil} -> {:skip, "Pick a model"}
          e -> {:ok, e}
        end

      _ ->
        {:skip, "The endpoint was deleted"}
    end
  end

  defp endpoint_for(%Result{endpoint_uuid: uuid}, _exp) do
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

  @doc """
  Whether a model can write speech down, by the checks a transcript run
  makes: what its catalogue (or the endpoint's declaration) says of
  `:audio_input`, and where that is unknown, `:yes` for a speech-to-text
  model (`Transcription.transport/2` sends it to `/audio/transcriptions`).
  `:yes`, `:no` or `:unknown`. An empty model is the endpoint's own.
  """
  def hears(%Endpoint{} = endpoint, model) do
    model = blank_nil(model) || endpoint.model

    # A known "no" wins: `transcribe/3` refuses it on either path.
    with :unknown <- Map.get(model_caps(endpoint, model), :audio_input, :unknown) do
      if Transcription.transport(endpoint, model: model) == :transcriptions,
        do: :yes,
        else: :unknown
    end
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

  defp check("audio", [], _caps), do: :ok
  defp check("audio", _kinds, _caps), do: {:skip, "Spoken answers take text only"}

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

  @outputs ~w(text image audio)
  @text_formats ~w(text json judge custom transcript)

  @doc """
  What a run asks back, in order: any of `"text"`, `"image"` and
  `"audio"` (`input["outputs"]`). A run saved before the outputs were a
  set names one in its mode (`"image"`, `"audio"`), else it is text.
  """
  def outputs(input) when is_map(input) do
    case input["outputs"] do
      list when is_list(list) ->
        case Enum.filter(@outputs, &(&1 in list)) do
          [] -> ["text"]
          outs -> outs
        end

      _ ->
        case input["mode"] do
          "image" -> ["image"]
          "audio" -> ["audio"]
          _ -> ["text"]
        end
    end
  end

  def outputs(_input), do: ["text"]

  @doc """
  The form of a run's text: `"text"` (free), `"json"`, `"judge"` (scores
  per criterion), `"custom"` or `"transcript"` (the audio files written
  down).
  """
  def text_format(input) when is_map(input) do
    if input["mode"] in @text_formats, do: input["mode"], else: "text"
  end

  def text_format(_input), do: "text"

  # A run saved when Audio meant "read the message aloud" (no outputs set).
  defp read_aloud?(input), do: input["mode"] == "audio" and not is_list(input["outputs"])

  # What the media check is made against.
  defp check_key(exp) do
    input = exp.input || %{}

    cond do
      read_aloud?(input) -> "audio"
      text_format(input) == "transcript" -> "transcript"
      "image" in outputs(input) -> "image"
      true -> text_format(input)
    end
  end

  # A speaking model answers in one call, from text alone.
  defp speaks_here(exp, r, endpoint, media) do
    if native_speech?(exp, model_of(r, endpoint)) and media != [],
      do: {:skip, "A speaking model answers text only"},
      else: :ok
  end

  defp model_of(r, endpoint), do: blank_nil(r.model) || endpoint.model

  # The model writes nothing but speaks: an OpenRouter speaking model
  # (openai/gpt-audio, gpt-audio-mini) asked for a spoken answer without
  # pictures.
  defp native_speech?(exp, model) do
    outs = outputs(exp.input || %{})
    "audio" in outs and "image" not in outs and speaking_model?(model)
  end

  @doc "Whether a model answers in speech itself (its id names audio)."
  def speaking_model?(model) when is_binary(model), do: String.contains?(model, "audio")
  def speaking_model?(_model), do: false

  defp call(exp, r, endpoint, media, opts) do
    call_opts = call_options(exp, r, endpoint, opts)
    input = exp.input || %{}
    outs = outputs(input)
    format = text_format(input)

    case opts[:call] do
      fun when is_function(fun, 3) ->
        fun.(exp, r, media)

      _ ->
        cond do
          read_aloud?(input) ->
            made_call("audio", exp, endpoint, media, call_opts)

          format == "transcript" ->
            made_call("transcript", exp, endpoint, media, call_opts)

          "image" in outs ->
            made_call("image", exp, endpoint, media, call_opts)
            |> then_speak(exp, endpoint, call_opts)

          native_speech?(exp, call_opts[:model]) ->
            spoken_answer(exp, endpoint, call_opts)

          true ->
            real_call(format, exp, endpoint, media, call_opts)
            |> then_speak(exp, endpoint, call_opts)
        end
    end
  end

  # Audio on: the answer's words read aloud by a speaking model on the same
  # connection (`input["voice_model"]`, default openai/gpt-audio-mini). The
  # words stay the answer when the speech fails, with the reason.
  defp then_speak({:ok, %{output: text} = answer}, exp, endpoint, call_opts)
       when is_binary(text) and text != "" do
    input = exp.input || %{}

    if "audio" in outputs(input) do
      {endpoint, model} = voice_endpoint(input, endpoint)

      opts =
        call_opts
        |> Keyword.drop([:max_tokens, :temperature, :model])
        |> Keyword.put(:step, to_string(call_opts[:step]) <> ":voice")
        |> put_reader_voice(endpoint, input["voice"])

      json = if is_map(answer[:json]), do: answer[:json], else: %{}

      case speak_kept(%{endpoint | model: model}, text, opts, exp, call_opts[:user_uuid]) do
        {:ok, kept, spoken} ->
          {:ok,
           Map.merge(answer, %{
             json: Map.put(json, "audio", [kept]),
             extra_cost: spoken[:cost]
           })}

        {:error, message} ->
          {:ok, Map.put(answer, :json, Map.put(json, "audio_error", message))}
      end
    else
      {:ok, answer}
    end
  end

  defp then_speak({:ok, answer}, exp, _endpoint, _call_opts) do
    if "audio" in outputs(exp.input || %{}) and is_map(answer[:json]) do
      {:ok, put_in(answer, [:json, "audio_error"], "No words to speak")}
    else
      {:ok, answer}
    end
  end

  defp then_speak(other, _exp, _endpoint, _call_opts), do: other

  defp speak_kept(endpoint, text, opts, exp, user_uuid) do
    with {:ok, spoken} <- PhoenixKitAI.speak(endpoint, text, opts),
         {:ok, kept} <- keep_audio(spoken, exp, user_uuid) do
      {:ok, kept, spoken}
    else
      {:error, %{"message" => message}} -> {:error, message}
      {:error, reason} -> {:error, Errors.message(reason)}
    end
  end

  # A speaking model's own answer: one streamed call, its words and its
  # voice. A custom format joins the system prompt.
  defp spoken_answer(exp, endpoint, call_opts) do
    input = exp.input || %{}

    opts =
      call_opts
      |> Keyword.drop([:max_tokens, :temperature])
      |> Keyword.put(:answer, true)
      |> put_text(
        :instructions,
        with_format(input["system"], text_format(input), input["format"])
      )
      |> put_text(:voice, input["voice"])

    endpoint = %{endpoint | model: call_opts[:model] || endpoint.model}

    with {:ok, spoken} <- PhoenixKitAI.speak(endpoint, input["message"] || "", opts),
         {:ok, kept} <- keep_audio(spoken, exp, call_opts[:user_uuid]) do
      {:ok,
       %{
         output: blank_nil(spoken[:transcript]),
         json: %{"audio" => [kept]},
         request_uuid: spoken[:request_uuid],
         cost: spoken[:cost],
         model: spoken[:model]
       }}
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

    with {:ok, j} <- PhoenixKitAI.judge(endpoint, subject, criteria, opts) do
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

    parts =
      with_text(
        input["message"],
        for({:ok, a, bytes, type} <- media, do: Parts.media(bytes, type, a["name"]))
      )

    system = with_format(input["system"], mode, input["format"])
    messages = system_message(system) ++ [%{"role" => "user", "content" => parts}]
    call_opts = json_options(mode, input["schema"], call_opts)

    with {:ok, response} <- PhoenixKitAI.complete(endpoint, messages, call_opts) do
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
  # back is kept in the AI Lab library.
  defp made_call("image", exp, endpoint, media, call_opts) do
    input = exp.input || %{}
    system = with_format(input["system"], text_format(input), input["format"])
    prompt = [system, input["message"]] |> Enum.reject(&blank?/1) |> Enum.join("\n\n")
    images = for {:ok, _a, bytes, type} <- media, do: %{data: bytes, content_type: type}

    opts =
      call_opts
      |> Keyword.drop([:temperature, :max_tokens])
      |> words_with_pictures(input, endpoint)

    result =
      if images == [],
        do: PhoenixKitAI.generate_image(endpoint, prompt, opts),
        else: PhoenixKitAI.edit_image(endpoint, prompt, images, opts)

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

  # Audio: the message spoken by a text-to-speech model (`speak/3`); the
  # system prompt is its instructions (tone, accent, pace) where the model
  # takes them. The clip is kept in the AI Lab library.
  defp made_call("audio", exp, endpoint, _media, call_opts) do
    input = exp.input || %{}

    opts =
      call_opts
      |> Keyword.drop([:max_tokens, :temperature])
      |> put_text(:instructions, input["system"])
      |> put_text(:voice, input["voice"])

    # speak/3 speaks with the endpoint's model: the row's is put on it.
    endpoint = %{endpoint | model: call_opts[:model] || endpoint.model}

    with {:ok, spoken} <- PhoenixKitAI.speak(endpoint, input["message"] || "", opts),
         {:ok, kept} <- keep_audio(spoken, exp, call_opts[:user_uuid]) do
      {:ok,
       %{
         # What the model said, where it reports it (OpenRouter's speaking models).
         output: blank_nil(spoken[:transcript]),
         json: %{"audio" => [kept]},
         request_uuid: spoken[:request_uuid],
         cost: spoken[:cost],
         model: spoken[:model]
       }}
    end
  end

  # A transcript: every audio attachment written down, one call each (in
  # order, the costs added up); other attachments are not sent. The message,
  # if any, is the instructions (names, spelling, what it is about). A file
  # that fails does not lose the others, already paid for: it shows its
  # reason in its place. All of them failed: the first one's error.
  defp made_call("transcript", exp, endpoint, media, call_opts) do
    input = exp.input || %{}

    opts =
      call_opts
      |> Keyword.drop([:max_tokens])
      |> put_text(
        :instructions,
        [input["system"], input["message"]] |> Enum.reject(&blank?/1) |> Enum.join("\n\n")
      )
      |> put_text(:language, input["language"])
      |> put_transport(input["transport"])

    clips = for {:ok, a, bytes, type} <- media, Parts.kind(type) == :audio, do: {a, bytes, type}

    done =
      for {a, bytes, type} <- clips,
          do: {a, PhoenixKitAI.transcribe(endpoint, %{data: bytes, content_type: type}, opts)}

    if Enum.any?(done, &match?({_a, {:ok, _}}, &1)),
      do: {:ok, transcripts(done)},
      else: done |> hd() |> elem(1)
  end

  # One file: its text, and what the call said of it (a table row per
  # model). Several: each under its name, and the files in `"files"`.
  defp transcripts([{_a, {:ok, t}}]) do
    %{
      output: t.text,
      json: transcript_facts(t),
      request_uuid: t[:request_uuid],
      cost: t[:cost],
      model: t[:model]
    }
  end

  defp transcripts(done) do
    [first | _] = written = for {_a, {:ok, t}} <- done, do: t
    costs = Enum.map(written, &made_cost/1)
    seconds = written |> Enum.map(& &1[:duration]) |> Enum.filter(&is_number/1)

    %{
      output:
        Enum.map_join(done, "\n\n", fn {a, t} -> "— #{a["name"]} —\n#{transcript_text(t)}" end),
      json:
        %{
          "path" => first[:transport] && to_string(first[:transport]),
          "seconds" => if(seconds != [], do: Enum.sum(seconds)),
          "files" =>
            Enum.map(done, fn
              {a, {:ok, t}} ->
                Map.merge(%{"name" => a["name"], "text" => t.text}, transcript_facts(t))

              {a, {:error, reason}} ->
                %{"name" => a["name"], "error" => Errors.message(reason)}
            end)
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end),
      request_uuid: first[:request_uuid],
      cost: Enum.reduce(costs, nil, &add_cost(&2, &1)),
      model: first[:model]
    }
  end

  defp transcript_text({:ok, t}), do: t.text
  defp transcript_text({:error, reason}), do: "(Not written down: #{Errors.message(reason)})"

  defp transcript_facts(t) do
    %{
      "language" => t[:language],
      "path" => t[:transport] && to_string(t[:transport]),
      "seconds" => t[:duration]
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # Text with pictures: OpenRouter's chat path answers with both (the images
  # API sends pictures alone).
  defp words_with_pictures(opts, input, %Endpoint{provider: provider}) do
    if "text" in outputs(input) and to_string(provider) =~ "openrouter",
      do: Keyword.put(opts, :transport, :chat),
      else: opts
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

    # Its size, so a page can hold the picture's place before it loads.
    with {:ok, kept} <- files().store_bytes(data, name, type, user_uuid) do
      case PhoenixKitAI.Images.dimensions(data) do
        {:ok, {w, h}} -> {:ok, Map.merge(kept, %{"width" => w, "height" => h})}
        :error -> {:ok, kept}
      end
    end
  end

  defp keep_image(%{url: url}, _exp, _i, _user) when is_binary(url),
    do: {:ok, %{"url" => url, "name" => "image", "content_type" => "image/*", "kind" => "image"}}

  defp keep_image(_img, _exp, _i, _user), do: {:error, :empty}

  defp keep_audio(%{audio: data} = spoken, exp, user_uuid) when is_binary(data) and data != "" do
    format = to_string(spoken[:format] || "mp3")
    type = "audio/" <> if(format == "mp3", do: "mpeg", else: format)
    name = "answer-#{String.slice(exp.uuid, -6, 6)}.#{format}"

    case files().store_bytes(data, name, type, user_uuid) do
      {:ok, kept} -> {:ok, Map.put(kept, "kind", "audio")}
      _ -> {:error, %{"message" => "The audio could not be kept in storage"}}
    end
  end

  defp keep_audio(_spoken, _exp, _user), do: {:error, %{"message" => "No audio came back"}}

  defp judge_subject([], text), do: {:text, text || ""}
  defp judge_subject(images, nil), do: images
  defp judge_subject(images, text), do: %{images: images, text: text}

  defp judge_criteria(list) when is_list(list) and list != [], do: list
  defp judge_criteria(_), do: :photography

  # A custom answer format is an instruction after the system prompt.
  defp with_format(system, "custom", format) when is_binary(format) do
    case {String.trim(system || ""), String.trim(format)} do
      {s, ""} -> s
      {"", f} -> "Answer format: " <> f
      {s, f} -> s <> "\n\nAnswer format: " <> f
    end
  end

  defp with_format(system, _mode, _format), do: system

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
      cost: add_cost(money(map[:cost]) || (row && row.cost), money(map[:extra_cost])),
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
    attrs = Map.new(attrs, fn {k, v} -> {k, storable(v)} end)

    from(x in Result, where: x.uuid == ^r.uuid)
    |> repo().update_all(
      set:
        Enum.to_list(
          Map.put(attrs, :updated_at, NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second))
        )
    )
  end

  # A NUL in an answer must not lose the whole (paid) answer.
  defp storable(%Decimal{} = v), do: v
  defp storable(v) when is_binary(v) or is_map(v), do: SafeJSON.safe(v)
  defp storable(v), do: v

  defp broadcast(uuid) do
    PubSubManager.broadcast(@topic, {:experiment_updated, uuid})
    PubSubManager.broadcast(@topic <> ":" <> uuid, {:experiment_updated, uuid})
  rescue
    _ -> :ok
  end

  # ── helpers ──────────────────────────────────────────────────────────

  # Where attachments are read from and image answers stored: the AI
  # AI Lab library; tests name a stand-in (`:experiment_files`).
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
    for {k, v} <- json,
        k != "audio_error",
        is_binary(v) or is_number(v) or is_boolean(v),
        do: k
  end
end

defmodule PhoenixKitAI.Experiments.JSON do
  @moduledoc false
  # Atoms, tuples and structs into what a jsonb column keeps.
  def safe(%Decimal{} = d), do: Decimal.to_float(d)
  def safe(%_{} = s), do: s |> Map.from_struct() |> safe()
  def safe(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), safe(v)} end)
  # PostgreSQL refuses NUL in text and jsonb.
  def safe(s) when is_binary(s), do: String.replace(s, "\0", "")
  def safe(l) when is_list(l), do: Enum.map(l, &safe/1)
  def safe(t) when is_tuple(t), do: t |> Tuple.to_list() |> safe()
  def safe(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  def safe(v), do: v
end
