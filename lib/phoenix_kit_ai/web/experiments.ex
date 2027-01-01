defmodule PhoenixKitAI.Web.Experiments do
  @moduledoc """
  AI → Lab, the One-shot tab (the frame and history: `PhoenixKitAI.Web.Lab`):
  one message with any mix of images, video, audio (a file or a recording
  made here) and documents, sent to several models at once, the answers
  side by side (and as a table when they answer in JSON or by criteria).
  Every send is kept as a *run* in the history on the left: title it, star
  it, reopen it, change the model or the prompt, run it again and see the
  earlier answers next to the new ones. A saved prompt template
  fills the message and system prompt; its `{{Variables}}` get a box each,
  and the experiment keeps the template and the values to edit later.

  Answers come as text, JSON, scores by criteria, images (the attached
  images edited, or a new one made; kept in the AI Lab library), speech, or
  a transcript of every attached audio file (through the speech-to-text API
  or a chat model that hears, with an optional language; the message is the
  instructions); any other format is the "Custom" answer, an instruction
  sent with the message. An attached image can be
  marked up (boxes, arrows, a pen) before it is sent: the marked copy is
  stored beside the original.
  """
  alias PhoenixKitAI.Json
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Modules.Storage.URLSigner
  alias PhoenixKit.PubSub.Manager, as: PubSubManager
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Format
  alias PhoenixKit.Utils.Number
  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Experiments.Files
  alias PhoenixKitAI.Prompt
  alias PhoenixKitAI.Web.{Lab, MessageShape}

  @recorder "experiments-recorder"
  @markup_max_bytes 15_000_000
  @max_targets 12

  @impl true
  def mount(_params, session, socket) do
    # The session the page runs in, for `Lab.may_change?/2` to check a
    # manager's right again on every write (`Access.may_manage?/1`).
    socket = PhoenixKitAI.Web.Access.assign_session(socket, session)

    if connected?(socket) do
      Experiments.subscribe()
      AI.subscribe_endpoints()
      # A node restarted mid-run leaves experiments "running"; finish them.
      Experiments.finish_abandoned()
      Lab.watch_catalogue(Lab.connections())
    end

    {endpoints, _} = AI.list_endpoints(enabled: true, page: 1, page_size: 100)

    socket =
      socket
      |> assign(
        page_title: gettext("Lab"),
        page_section: gettext("AI"),
        page_section_path: PhoenixKitAI.Routes.ai_path(),
        page_crumbs: [],
        current_path: path(),
        endpoints: endpoints,
        connections: Lab.connections(),
        catalogue_rev: 0,
        prompts: AI.list_prompts(enabled: true),
        vars: %{},
        form: blank_form(),
        attachments: [],
        targets: default_targets(endpoints),
        experiment: nil,
        parent: nil,
        running: false,
        error: nil,
        show_picker: false,
        markup: nil,
        lightbox: nil,
        storing: 0,
        composer: 0,
        watching: nil,
        recorder_id: @recorder
      )
      |> allow_upload(:media,
        accept: :any,
        max_entries: 10,
        max_file_size: 100_000_000,
        auto_upload: true,
        progress: &upload_progress/3
      )
      |> Lab.mount_history(:compose)

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"uuid" => uuid}, _url, socket) do
    case Experiments.get(uuid) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("That run no longer exists."))
         |> push_patch(to: path())}

      %{kind: "chat"} = exp ->
        {:noreply, push_navigate(socket, to: Lab.path(exp))}

      exp ->
        if Lab.may_see?(socket, exp),
          do: {:noreply, socket |> watch(exp.uuid) |> open(exp)},
          else:
            {:noreply,
             socket
             |> put_flash(:error, gettext("That run no longer exists."))
             |> push_patch(to: path())}
    end
  end

  def handle_params(_params, _url, socket), do: {:noreply, socket}

  defp path, do: Lab.path(:compose)
  defp path(uuid), do: Lab.path(:compose, uuid)

  defp blank_form do
    %{
      "system" => "",
      "message" => "",
      "mode" => "text",
      "outputs" => ["text"],
      "voice_model" => "",
      "voice_source" => "",
      "schema" => "",
      "criteria" => "",
      "format" => "",
      "voice" => "",
      "temperature" => "",
      "max_tokens" => "",
      "label" => "",
      "prompt_uuid" => "",
      "language" => "",
      "transport" => ""
    }
  end

  defp default_targets(endpoints) do
    for e <- Enum.take(Lab.answering_endpoints(endpoints), 1),
        do: %{"endpoint_uuid" => e.uuid, "model" => ""}
  end

  # One experiment's topic at a time.
  defp watch(socket, uuid) do
    if connected?(socket) and socket.assigns.watching != uuid do
      if old = socket.assigns.watching,
        do: PubSubManager.unsubscribe(Experiments.topic() <> ":" <> old)

      Experiments.subscribe(uuid)
      assign(socket, watching: uuid)
    else
      socket
    end
  end

  # Files still uploading belong to the composer being left.
  defp drop_uploads(socket) do
    Enum.reduce(socket.assigns.uploads.media.entries, socket, &cancel_upload(&2, :media, &1.ref))
  end

  # Gates go stale when a permission changes on an open page: the history and
  # the experiment shown are checked again.
  @doc false
  def phoenix_kit_scope_changed(socket) do
    socket = Lab.load_history(socket)

    case socket.assigns.experiment do
      %{} = exp ->
        if Lab.may_see?(socket, exp),
          do: socket,
          else:
            socket
            |> assign(
              experiment: nil,
              parent: nil,
              form: blank_form(),
              vars: %{},
              attachments: []
            )
            |> push_patch(to: path())

      _ ->
        socket
    end
  end

  defp open(socket, exp) do
    socket
    |> drop_uploads()
    |> assign(
      composer: socket.assigns.composer + 1,
      experiment: exp,
      # Shown only to who may open it: a rerun can outlive the right to see
      # the run it was made from.
      parent: exp.parent_uuid && Lab.visible(socket, exp.parent_uuid),
      form: form_of(exp),
      vars: vars_of(exp),
      attachments: exp.attachments || [],
      targets: Enum.map(exp.targets || [], &Map.merge(%{"model" => ""}, &1)),
      running: exp.status == "running",
      error: nil
    )
  end

  # An experiment made from a template reopens as the template and its
  # values, not as the text they made.
  defp form_of(exp) do
    input = exp.input || %{}

    Map.merge(blank_form(), %{
      "system" => text_of(input, "system"),
      "message" => text_of(input, "message"),
      "prompt_uuid" => text_of(%{"template" => input["template"]}, "prompt_uuid"),
      "mode" => Experiments.text_format(input),
      "outputs" => Experiments.outputs(input),
      "schema" => schema_text(input["schema"]),
      "criteria" => criteria_text(input["criteria"]),
      "temperature" => to_string(input["temperature"] || ""),
      "max_tokens" => to_string(input["max_tokens"] || ""),
      "label" => exp.label || ""
    })
    |> Map.merge(
      Map.new(
        ~w(format voice voice_source voice_model language transport),
        &{&1, input[&1] || ""}
      )
    )
  end

  # The template's own text when there is one, else what was sent.
  defp text_of(%{"template" => %{} = template} = input, key),
    do: template[key] || input[key] || ""

  defp text_of(input, key), do: input[key] || ""

  defp vars_of(%{input: %{"template" => %{"variables" => %{} = vars}}}), do: strings(vars)
  defp vars_of(_exp), do: %{}

  defp schema_text(nil), do: ""
  defp schema_text(schema), do: Json.encode_pretty!(schema)

  defp criteria_text(nil), do: ""
  defp criteria_text("photography"), do: photography_text()

  defp criteria_text(list) when is_list(list) do
    Enum.map_join(list, "\n", fn
      %{"name" => n, "description" => d} when is_binary(d) -> "#{n}: #{d}"
      %{"name" => n} -> n
      n when is_binary(n) -> n
      other -> inspect(other)
    end)
  end

  # ── events: composing ────────────────────────────────────────────────

  @impl true
  def handle_event(event, params, socket) when event in ["lightbox", "lightbox_close"] do
    {:ok, socket} = Lab.lightbox_event(event, params, socket)
    {:noreply, socket}
  end

  def handle_event("change", %{"f" => %{} = f} = params, socket) do
    targets = parse_targets(params["t"], socket.assigns.targets)
    # Form fields are strings; anything else is ignored.
    f = Map.filter(f, fn {k, v} -> is_binary(k) and is_binary(v) end)
    vars = if is_map(params["v"]), do: strings(params["v"]), else: %{}

    # The event that picks a template also carries the message box's old
    # text; the template's text wins over it.
    picked = picked?(socket, f["prompt_uuid"])

    f =
      if picked,
        do: Map.drop(f, ["prompt_uuid", "message", "system"]),
        else: Map.delete(f, "prompt_uuid")

    {:noreply,
     socket
     |> pick_prompt(f_uuid(picked, params))
     |> then(&assign(&1, form: Map.merge(&1.assigns.form, f)))
     |> assign(targets: targets)
     |> then(&assign(&1, vars: if(picked, do: vars, else: Map.merge(&1.assigns.vars, vars))))}
  end

  def handle_event("change", params, socket),
    do: {:noreply, assign(socket, targets: parse_targets(params["t"], socket.assigns.targets))}

  def handle_event("add_target", _, socket) do
    targets = socket.assigns.targets

    if length(targets) >= @max_targets do
      {:noreply, socket}
    else
      last = List.last(targets) || List.first(default_targets(socket.assigns.endpoints)) || %{}
      {:noreply, assign(socket, targets: targets ++ [Map.put(last, "model", "")])}
    end
  end

  def handle_event("remove_target", %{"i" => i}, socket),
    do: {:noreply, assign(socket, targets: delete_at(socket.assigns.targets, i))}

  def handle_event("remove_attachment", %{"i" => i}, socket),
    do: {:noreply, assign(socket, attachments: delete_at(socket.assigns.attachments, i))}

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    if Enum.any?(socket.assigns.uploads.media.entries, &(&1.ref == ref)),
      do: {:noreply, cancel_upload(socket, :media, ref)},
      else: {:noreply, socket}
  end

  def handle_event("open_picker", _, socket), do: {:noreply, assign(socket, show_picker: true)}

  # Marking up an attached image: its bytes go to the editor as a data URL;
  # the marked copy is stored beside the original and takes its place in
  # the message.
  def handle_event("markup", %{"i" => i}, socket) do
    with {n, ""} <- Integer.parse(to_string(i)),
         %{"kind" => "image"} = a <- Enum.at(socket.assigns.attachments, n),
         {:ok, bytes, type} when byte_size(bytes) <= @markup_max_bytes <- files().read(a) do
      {:noreply,
       assign(socket,
         markup: %{
           i: n,
           name: a["name"],
           type: type,
           src: "data:#{type};base64," <> Base.encode64(bytes)
         }
       )}
    else
      {:ok, _bytes, _type} ->
        {:noreply, put_flash(socket, :error, gettext("This image is too large to mark up here."))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("markup_close", _, socket), do: {:noreply, assign(socket, markup: nil)}

  def handle_event("markup_save", %{"data" => "data:image/" <> rest}, socket) do
    with %{i: i, name: name} <- socket.assigns.markup,
         [subtype, b64] <- String.split(rest, ";base64,", parts: 2),
         subtype when subtype in ["png", "jpeg"] <- subtype,
         {:ok, bytes} <- Base.decode64(b64) do
      user = PhoenixKitWeb.Actor.uuid(socket)
      ext = if subtype == "png", do: "png", else: "jpg"
      marked = Path.rootname(name || "image") <> " (marked)." <> ext
      lv = self()
      token = socket.assigns.composer

      Task.start(fn ->
        result =
          try do
            files().store_bytes(bytes, marked, "image/" <> subtype, user)
          catch
            _kind, _ -> {:error, :raised}
          end

        send(lv, {:marked, token, i, result})
      end)

      {:noreply, assign(socket, markup: nil, storing: socket.assigns.storing + 1)}
    else
      _ -> {:noreply, assign(socket, markup: nil)}
    end
  end

  def handle_event("markup_save", _params, socket), do: {:noreply, assign(socket, markup: nil)}

  def handle_event("set_mode", %{"mode" => mode}, socket) do
    form = socket.assigns.form

    if format_off_limits?(form, mode),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, form: put_mode(form, mode))}
  end

  def handle_event("toggle_output", %{"output" => "transcript"}, socket),
    do: {:noreply, assign(socket, form: put_transcript(socket.assigns.form))}

  def handle_event("toggle_output", %{"output" => out}, socket),
    do: {:noreply, assign(socket, form: toggle_output(socket.assigns.form, out))}

  def handle_event("new", _, socket) do
    {:noreply,
     socket
     |> drop_uploads()
     |> assign(
       experiment: nil,
       parent: nil,
       composer: socket.assigns.composer + 1,
       form: blank_form(),
       vars: %{},
       attachments: [],
       error: nil,
       running: false
     )
     |> push_patch(to: path())}
  end

  # The submitted form, not only what the debounced change events brought.
  def handle_event("run", params, socket) do
    {:noreply, socket} = handle_event("change", params, socket)
    a = socket.assigns

    with {:ok, input} <- build_input(a.form, a.vars),
         :ok <- audio_to_write_down(input, a.attachments),
         targets when targets != [] <-
           Enum.filter(a.targets, &Lab.target_set?/1) do
      attrs = %{
        input: input,
        attachments: a.attachments,
        targets: targets,
        label: a.form["label"],
        parent_uuid: a.experiment && Lab.may_see?(socket, a.experiment) && a.experiment.uuid
      }

      case Experiments.run(attrs, user_uuid: PhoenixKitWeb.Actor.uuid(socket)) do
        {:ok, exp} ->
          count_prompt_use(a.form["prompt_uuid"])

          {:noreply,
           socket
           |> assign(running: true, error: nil)
           |> Lab.load_history()
           |> push_patch(to: path(exp.uuid))}

        {:error, :empty_input} ->
          {:noreply, assign(socket, error: gettext("Write a message or add a file."))}

        {:error, :no_models} ->
          {:noreply, assign(socket, error: gettext("Pick at least one model."))}
      end
    else
      [] -> {:noreply, assign(socket, error: gettext("Pick at least one model."))}
      {:error, message} -> {:noreply, assign(socket, error: message)}
    end
  end

  # ── events: history ──────────────────────────────────────────────────

  def handle_event(event, params, socket)
      when event in ~w(history_search history_all star history_cleanup) do
    {:noreply, socket} = Lab.handle_history(event, params, socket)
    {:noreply, refresh_current(socket)}
  end

  def handle_event("save_meta", %{"label" => label, "note" => note}, socket) do
    case socket.assigns.experiment do
      nil ->
        {:noreply, socket}

      exp ->
        save_meta(socket, exp, label, note)
    end
  end

  def handle_event("delete", %{"uuid" => uuid} = params, socket) do
    with %{} = exp <- Lab.visible(socket, uuid),
         true <- Lab.may_change?(socket, exp),
         {:ok, socket} <- Lab.delete_item(socket, exp, params) do
      socket = Lab.load_history(socket)

      if socket.assigns.experiment && socket.assigns.experiment.uuid == uuid,
        do: {:noreply, socket |> assign(experiment: nil, parent: nil) |> push_patch(to: path())},
        else: {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  # ── messages ─────────────────────────────────────────────────────────

  @impl true
  def handle_info({:experiment_updated, uuid}, socket) do
    socket = Lab.schedule_reload(socket)

    if socket.assigns.experiment && socket.assigns.experiment.uuid == uuid,
      do: {:noreply, refresh_current(socket)},
      else: {:noreply, socket}
  end

  def handle_info(:reload_history, socket), do: {:noreply, Lab.reload(socket)}

  def handle_info({:capabilities_refreshed, _base_urls}, socket),
    do: {:noreply, update(socket, :catalogue_rev, &(&1 + 1))}

  def handle_info({:media_selected, uuids}, socket) do
    scope = socket.assigns.phoenix_kit_current_scope

    Enum.each(uuids, fn uuid -> store_async(socket, fn -> Files.copy_in(uuid, scope) end) end)

    {:noreply,
     assign(socket, show_picker: false, storing: socket.assigns.storing + length(uuids))}
  end

  def handle_info({:media_selector_closed}, socket),
    do: {:noreply, assign(socket, show_picker: false)}

  # A voice note from the recorder: stored like an upload.
  def handle_info({:audio_recorded, @recorder, clip}, socket) do
    user = PhoenixKitWeb.Actor.uuid(socket)
    format = to_string(clip[:format] || "wav")
    data = clip[:data]

    store_async(socket, fn ->
      path = PhoenixKitAI.TempFile.path("pk-ai-voice-", "." <> format)

      name =
        "Voice note #{UtilsDate.for_viewer(DateTime.utc_now(), socket.assigns[:phoenix_kit_current_scope], as: :time)}.#{format}"

      with :ok <- PhoenixKitAI.TempFile.write(path, data) do
        try do
          Files.store_upload(path, name, "audio/" <> audio_subtype(format), user)
        after
          File.rm(path)
        end
      end
    end)

    {:noreply, assign(socket, storing: socket.assigns.storing + 1)}
  end

  # A file stored for an earlier composer (New, or another experiment
  # opened meanwhile) is not added to this one.
  # The marked copy replaces the image it was drawn on.
  def handle_info({:marked, token, i, result}, socket) do
    socket = assign(socket, storing: max(socket.assigns.storing - 1, 0))

    case result do
      _ when token != socket.assigns.composer ->
        {:noreply, socket}

      {:ok, attachment} ->
        original = Enum.at(socket.assigns.attachments, i)
        attachment = Map.put(attachment, "marked_from", original && original["file_uuid"])

        attachments =
          if original,
            do: List.replace_at(socket.assigns.attachments, i, attachment),
            else: socket.assigns.attachments ++ [attachment]

        {:noreply, assign(socket, attachments: attachments)}

      other ->
        {:noreply, stored_failed(socket, other)}
    end
  end

  def handle_info({:stored, token, result}, socket) do
    socket = assign(socket, storing: max(socket.assigns.storing - 1, 0))

    cond do
      token != socket.assigns.composer ->
        {:noreply, socket}

      match?({:ok, _}, result) ->
        {:noreply, assign(socket, attachments: socket.assigns.attachments ++ [elem(result, 1)])}

      true ->
        {:noreply, stored_failed(socket, result)}
    end
  end

  # An endpoint saved (in another tab, say): the lists follow.
  def handle_info({event, _uuid}, socket)
      when event in [:endpoint_created, :endpoint_updated, :endpoint_deleted],
      do:
        {:noreply,
         assign(socket, endpoints: Lab.enabled_endpoints(), connections: Lab.connections())}

  def handle_info(msg, socket) do
    Logger.debug(
      "[PhoenixKitAI.Web.Experiments] unexpected message: #{MessageShape.describe(msg)}"
    )

    {:noreply, socket}
  end

  defp files, do: Application.get_env(:phoenix_kit_ai, :experiment_files, Files)

  defp audio_subtype("mp3"), do: "mpeg"
  defp audio_subtype(other), do: other

  defp refresh_current(socket) do
    case socket.assigns.experiment do
      nil ->
        socket

      exp ->
        case Experiments.get(exp.uuid) do
          nil -> assign(socket, experiment: nil)
          fresh -> assign(socket, experiment: fresh, running: fresh.status == "running")
        end
    end
  end

  # Runs `fun` (a store or a copy) off the LiveView and reports back with the
  # composer it was started for; a raise is a failed store, never a lost one.
  defp store_async(socket, fun) do
    lv = self()
    token = socket.assigns.composer

    Task.start(fn ->
      result =
        try do
          fun.()
        catch
          :error, e when is_exception(e) -> {:error, {:raised, e.__struct__}}
          kind, _ -> {:error, kind}
        end

      send(lv, {:stored, token, result})
    end)
  end

  defp stored_failed(socket, {:error, reason}) do
    # The reason's kind only: a storage error can carry a file name.
    Logger.warning("[PhoenixKitAI.Web.Experiments] storing a file failed: #{reason_kind(reason)}")
    put_flash(socket, :error, gettext("A file could not be stored in the AI Lab library."))
  end

  defp stored_failed(socket, _other), do: stored_failed(socket, {:error, :unknown})

  defp reason_kind(r) when is_atom(r), do: Atom.to_string(r)
  defp reason_kind({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp reason_kind({tag, _, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp reason_kind(_), do: "error"

  defp delete_at(list, i) when not is_binary(i), do: list

  defp delete_at(list, i) do
    case Integer.parse(i) do
      {n, ""} when n >= 0 -> List.delete_at(list, n)
      _ -> list
    end
  end

  # Each upload is stored in the library as soon as it is up.
  defp upload_progress(:media, entry, socket) do
    if entry.done? do
      user = PhoenixKitWeb.Actor.uuid(socket)

      result =
        consume_uploaded_entry(socket, entry, fn %{path: path} ->
          {:ok,
           Files.store_upload(
             path,
             entry.client_name,
             entry.client_type || MIME.from_path(entry.client_name),
             user
           )}
        end)

      case result do
        {:ok, attachment} ->
          {:noreply, assign(socket, attachments: socket.assigns.attachments ++ [attachment])}

        {:error, _} = error ->
          {:noreply, stored_failed(socket, error)}
      end
    else
      {:noreply, socket}
    end
  end

  # ── form → input ─────────────────────────────────────────────────────

  # A template picked: its text replaces the message and the system prompt
  # (the person edits from there); "none" leaves the text as it is.
  defp pick_prompt(socket, nil), do: socket

  defp pick_prompt(socket, uuid) do
    form = socket.assigns.form

    cond do
      uuid == form["prompt_uuid"] ->
        socket

      prompt = Enum.find(socket.assigns.prompts, &(&1.uuid == uuid)) ->
        assign(socket,
          form: %{
            form
            | "prompt_uuid" => uuid,
              "message" => prompt.content || "",
              "system" => prompt.system_prompt || ""
          },
          vars: %{}
        )

      true ->
        assign(socket, form: %{form | "prompt_uuid" => ""})
    end
  end

  defp picked?(_socket, nil), do: false
  defp picked?(socket, uuid), do: uuid != socket.assigns.form["prompt_uuid"]

  defp f_uuid(true, %{"f" => %{"prompt_uuid" => uuid}}), do: uuid
  defp f_uuid(_picked, _params), do: nil

  defp strings(map), do: Map.filter(map, fn {k, v} -> is_binary(k) and is_binary(v) end)

  # The {{Variables}} of the message and the system prompt, in order.
  defp variables(form),
    do:
      Enum.uniq(
        Prompt.extract_variables(form["system"] || "") ++
          Prompt.extract_variables(form["message"] || "")
      )

  defp fill(text, vars) do
    {:ok, out} = Prompt.render(%Prompt{content: text}, vars)
    out
  end

  defp build_input(f, vars) do
    names = variables(f)
    vars = Map.take(vars, names)

    outputs = f["outputs"] || ["text"]
    mode = text_mode(f, outputs)

    base = %{
      "system" => String.trim(fill(f["system"] || "", vars)),
      "message" => fill(f["message"] || "", vars),
      "mode" => mode,
      "outputs" => outputs,
      "temperature" => f["temperature"],
      "max_tokens" => f["max_tokens"]
    }

    # The template and its values, to reopen and edit; the text sent is the
    # filled one above.
    base =
      if names != [] or f["prompt_uuid"] not in [nil, ""],
        do:
          Map.put(base, "template", %{
            "prompt_uuid" => blank_nil(f["prompt_uuid"]),
            "message" => f["message"] || "",
            "system" => f["system"] || "",
            "variables" => vars
          }),
        else: base

    mode_input(mode, f, speech_input(base, outputs, f))
  end

  # A transcript writes down audio files: without one there is nothing to send.
  defp audio_to_write_down(%{"mode" => "transcript"}, attachments) do
    if Enum.any?(attachments, &(&1["kind"] == "audio")),
      do: :ok,
      else:
        {:error,
         gettext("Add an audio file to write down: from the library, an upload or a recording.")}
  end

  defp audio_to_write_down(_input, _attachments), do: :ok

  defp text_mode(f, outputs), do: if("text" in outputs, do: f["mode"] || "text", else: "text")

  defp speech_input(base, outputs, f) do
    if "audio" in outputs,
      do:
        base
        |> put_present("voice", f["voice"])
        |> put_present("voice_source", f["voice_source"])
        |> put_present("voice_model", f["voice_model"]),
      else: base
  end

  defp count_prompt_use(uuid) when is_binary(uuid) and uuid != "",
    do: AI.increment_prompt_usage(uuid)

  defp count_prompt_use(_uuid), do: :ok

  defp blank_nil(""), do: nil
  defp blank_nil(v), do: v

  defp mode_input("json", f, base) do
    case String.trim(f["schema"] || "") do
      "" -> {:ok, base}
      text -> put_schema(Json.decode(text), base)
    end
  end

  defp mode_input("judge", f, base),
    do: {:ok, Map.put(base, "criteria", parse_criteria(f["criteria"]))}

  defp mode_input("transcript", f, base) do
    {:ok,
     base
     |> put_present("language", f["language"])
     |> put_present(
       "transport",
       if(f["transport"] in ["chat", "transcriptions"], do: f["transport"])
     )}
  end

  defp mode_input("custom", f, base) do
    case String.trim(f["format"] || "") do
      "" -> {:error, gettext("Describe the answer format, or pick another answer type.")}
      format -> {:ok, Map.put(base, "format", String.slice(format, 0, 4000))}
    end
  end

  defp mode_input(_mode, _f, base), do: {:ok, base}

  @modes ~w(text json judge custom)
  @all_outputs ~w(text image audio)

  # What comes back: any of text (in a format), pictures and speech; or,
  # alone, a transcript of the audio files.
  defp outputs do
    [
      {"text", gettext("Text"), "hero-document-text"},
      {"image", gettext("Image"), "hero-photo"},
      {"audio", gettext("Audio"), "hero-speaker-wave"},
      {"transcript", gettext("Transcript"), "hero-microphone"}
    ]
  end

  # A transcript is the audio written down, text alone: it is a text
  # format underneath (`mode`), the one older runs kept.
  defp transcript?(form), do: form["mode"] == "transcript"

  defp put_transcript(form), do: Map.merge(form, %{"mode" => "transcript", "outputs" => ["text"]})

  # Each output switches on and off; one stays on. JSON and scores are
  # text alone, so pictures or speech put the format back to free text.
  # From a transcript, the one clicked is the answer again.
  defp toggle_output(form, out) when out in @all_outputs do
    if transcript?(form),
      do: Map.merge(form, %{"mode" => "text", "outputs" => [out]}),
      else: toggle_output_on(form, out)
  end

  defp toggle_output(form, _out), do: form

  defp toggle_output_on(form, out) do
    outs = form["outputs"] || ["text"]

    outs =
      if out in outs,
        do: List.delete(outs, out),
        else: Enum.filter(@all_outputs, &(&1 in [out | outs]))

    cond do
      outs == [] ->
        form

      output_off_limits?(form, out) ->
        form

      true ->
        Map.put(form, "outputs", outs)
    end
  end

  defp output_on?(form, "transcript"), do: transcript?(form)
  defp output_on?(form, out), do: not transcript?(form) and out in (form["outputs"] || ["text"])

  # JSON and scores are text alone; pictures and speech do not mix with
  # them, so whichever was chosen first greys the other out.
  defp text_only?(mode), do: mode in ["json", "judge"]

  defp output_off_limits?(_form, "transcript"), do: false

  defp output_off_limits?(form, out),
    do:
      out != "text" and output_on?(form, "text") and text_only?(form["mode"]) and
        not output_on?(form, out)

  defp format_off_limits?(form, mode),
    do: text_only?(mode) and (output_on?(form, "image") or output_on?(form, "audio"))

  defp first_endpoint(endpoints, [t | _]),
    do: Enum.find(endpoints, &(&1.uuid == t["endpoint_uuid"])) || List.first(endpoints)

  defp first_endpoint(endpoints, _targets), do: List.first(endpoints)

  # The formats of a text answer.
  defp text_formats do
    [
      {"text", gettext("Free text")},
      {"json", gettext("JSON")},
      {"judge", gettext("Scores per criterion")},
      {"custom", gettext("Custom")}
    ]
  end

  # Picking an answer type fills its box with an example when it is empty,
  # to edit rather than to type from nothing.
  defp put_mode(form, mode) when mode in @modes do
    form
    |> Map.put("mode", mode)
    |> then(&if(mode in ["json", "judge"], do: Map.put(&1, "outputs", ["text"]), else: &1))
    |> fill_example(mode)
  end

  defp put_mode(form, _mode), do: form

  defp fill_example(%{"schema" => s} = form, "json") when s in ["", nil],
    do: Map.put(form, "schema", json_example())

  defp fill_example(%{"criteria" => c} = form, "judge") when c in ["", nil],
    do: Map.put(form, "criteria", photography_text())

  defp fill_example(form, _mode), do: form

  @doc false
  def json_example do
    Json.encode_pretty!(%{
      "type" => "object",
      "properties" => %{
        "artistic_value" => %{"type" => "integer", "description" => "1 to 10"},
        "style" => %{"type" => "string"},
        "reason" => %{"type" => "string"}
      },
      "required" => ["artistic_value", "style", "reason"]
    })
  end

  defp photography_text do
    PhoenixKitAI.Judging.criteria(:photography)
    |> Enum.map_join("\n", &"#{&1.name}: #{&1.description}")
  end

  defp put_present(map, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> map
      v -> Map.put(map, key, String.slice(v, 0, 40))
    end
  end

  defp put_present(map, _key, _value), do: map

  defp put_schema({:ok, %{} = schema}, base), do: {:ok, Map.put(base, "schema", schema)}
  defp put_schema(_, _base), do: {:error, gettext("The JSON schema isn't valid JSON.")}

  defp parse_criteria(text) do
    case String.trim(text || "") do
      t when t in ["", "photography"] ->
        "photography"

      t ->
        t
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&criterion/1)
    end
  end

  defp criterion(line) do
    case String.split(line, ":", parts: 2) do
      [name, desc] -> %{"name" => String.trim(name), "description" => String.trim(desc)}
      [name] -> %{"name" => name}
    end
  end

  defp parse_targets(nil, current), do: current

  defp parse_targets(rows, current) when not is_map(rows), do: current

  defp parse_targets(rows, current) do
    rows
    |> Enum.filter(fn {i, row} -> is_map(row) and match?({_, ""}, Integer.parse(i)) end)
    |> Enum.sort_by(fn {i, _} -> i |> Integer.parse() |> elem(0) end)
    |> Enum.with_index()
    |> Enum.map(fn {{_, row}, i} -> Lab.target_from(row, Enum.at(current, i)) end)
  end

  # ── view helpers ─────────────────────────────────────────────────────

  defp kind_icon("image"), do: "hero-photo"
  defp kind_icon("audio"), do: "hero-musical-note"
  defp kind_icon("video"), do: "hero-film"
  defp kind_icon(_), do: "hero-document"

  defp thumb(%{"kind" => "image", "file_uuid" => uuid}) do
    URLSigner.signed_url(uuid, "thumbnail")
  rescue
    _ -> nil
  end

  defp thumb(_), do: nil

  defp size_text(b), do: Format.bytes(b, base: 1000, unknown: "")

  defp money(nil), do: "—"

  defp money(%Decimal{} = d),
    do:
      Number.format_money(d, "USD",
        decimals: 0,
        max_decimals: 5,
        locale: :current
      )

  defp parent_result(nil, _r), do: nil

  # The same endpoint and model, else the same column.
  defp parent_result(parent, r),
    do:
      Enum.find(parent.results, &(&1.endpoint_uuid == r.endpoint_uuid and &1.model == r.model)) ||
        Enum.find(parent.results, &(&1.position == r.position))

  defp value_text(nil), do: "—"
  defp value_text(v) when is_binary(v), do: String.slice(v, 0, 60)
  defp value_text(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 2)
  defp value_text(v) when is_map(v) or is_list(v), do: v |> JSON.encode!() |> String.slice(0, 60)
  defp value_text(v), do: to_string(v)

  defp save_meta(socket, exp, label, note) do
    if Lab.may_change?(socket, exp) and is_binary(label) and is_binary(note) do
      case Experiments.update_meta(exp, %{"label" => label, "note" => note}) do
        {:ok, exp} ->
          {:noreply, socket |> assign(experiment: exp) |> Lab.load_history()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("The label or note is too long."))}
      end
    else
      {:noreply, socket}
    end
  end

  # The pictures of an image answer: kept files, or a provider's link.
  defp answer_images(%{output_json: %{"images" => images}}) when is_list(images),
    do: Enum.filter(images, &is_map/1)

  defp answer_images(_result), do: []

  # The clips of a spoken answer, kept in the library.
  defp answer_clips(%{output_json: %{"audio" => clips}}) when is_list(clips),
    do: Enum.filter(clips, &match?(%{"file_uuid" => uuid} when is_binary(uuid), &1))

  defp answer_clips(_result), do: []

  attr(:clips, :list, required: true)

  defp answer_audio(assigns) do
    ~H"""
    <div :for={c <- @clips} class="space-y-1">
      <audio controls preload="none" src={image_url(c, "original")} class="w-full"></audio>
    </div>
    """
  end

  attr(:images, :list, required: true)

  defp answer_pictures(assigns) do
    ~H"""
    <div :if={@images != []} class="flex flex-wrap gap-2">
      <Lab.picture
        :for={img <- @images}
        :if={image_url(img, "large")}
        img={img}
        src={image_url(img, "medium")}
        href={image_url(img, "large")}
      />
    </div>
    """
  end

  defp image_url(%{"file_uuid" => uuid}, size) when is_binary(uuid) do
    URLSigner.signed_url(uuid, size)
  rescue
    _ -> nil
  end

  defp image_url(%{"url" => "https://" <> _ = url}, _size), do: url
  defp image_url(_img, _size), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <Lab.lab
      viewer={@phoenix_kit_current_scope}
      tab={:compose}
      history={@history}
      history_q={@history_q}
      history_starred={@history_starred}
      history_all={@history_all}
      current_uuid={@experiment && @experiment.uuid}
    >
        <%!-- composer --%>
        <div class="card bg-base-100 border border-base-300">
          <form id="experiment-form" class="card-body p-4 gap-3" phx-change="change" phx-submit="run">
            <div class="flex flex-wrap items-center gap-2">
              <input
                type="text"
                name="f[label]"
                value={@form["label"]}
                maxlength="200"
                id="experiment-title"
                placeholder={gettext("Title (optional)")}
                aria-label={gettext("Title")}
                class="input input-ghost text-lg font-semibold flex-1 min-w-48 px-1"
                phx-debounce="400"
              />
              <span :if={@experiment} class="text-xs opacity-60">{gettext("Running it again keeps the earlier answers to compare.")}</span>
            </div>

            <label :if={@prompts != []} class="flex flex-col gap-1">
              <span class="text-xs opacity-70">{gettext("Start from a saved prompt")}</span>
              <span class="select select-sm w-full max-w-md">
                <select name="f[prompt_uuid]">
                  <option value="">{gettext("None (write your own)")}</option>
                  <option :for={p <- @prompts} value={p.uuid} selected={@form["prompt_uuid"] == p.uuid}>{p.name}</option>
                </select>
              </span>
            </label>

            <details class="collapse collapse-arrow bg-base-200/40 rounded-box" open={@form["system"] != ""}>
              <summary class="collapse-title text-sm py-2 min-h-0">{gettext("System prompt")}</summary>
              <div class="collapse-content">
                <textarea name="f[system]" rows="3" class="textarea textarea-bordered w-full text-sm" phx-debounce="400">{@form["system"]}</textarea>
              </div>
            </details>

            <div class="relative">
              <textarea id="experiment-message" name="f[message]" rows="4" class="textarea textarea-bordered w-full"
                placeholder={if transcript?(@form), do: gettext("Instructions (optional): names and spellings, or what the recording is about"), else: gettext("Your message, e.g. Rate the artistic value of this photo")}
                phx-debounce="300">{@form["message"]}</textarea>

            </div>

            <div :if={variables(@form) != []} class="grid gap-2 sm:grid-cols-2" id="experiment-variables">
              <label :for={name <- variables(@form)} class="flex flex-col gap-1">
                <span class="text-xs opacity-70 font-mono">{"{{" <> name <> "}}"}</span>
                <input type="text" name={"v[#{name}]"} value={@vars[name]} class="input input-sm input-bordered w-full" phx-debounce="300" />
              </label>
            </div>

            <%!-- attachments --%>
            <div class="space-y-2">
              <div class="flex flex-wrap items-center gap-2">
                <label class="btn btn-sm btn-outline focus-within:ring-2 focus-within:ring-primary">
                  <.icon name="hero-arrow-up-tray" class="w-4 h-4" /> {gettext("Add files")}
                  <.live_file_input upload={@uploads.media} class="sr-only" />
                </label>
                <button type="button" class="btn btn-sm btn-outline" phx-click="open_picker">
                  <.icon name="hero-photo" class="w-4 h-4" /> {gettext("From the media library")}
                </button>
                <PhoenixKitAI.Web.Components.Dictate.recorder
                  id={@recorder_id}
                  format={:wav_16k}
                  max_seconds={300}
                  label={gettext("Attach a recording")}
                  send_label={gettext("Attach")}
                  send_icon="hero-paper-clip"
                  sending_label={gettext("Attaching…")}
                  busy={false}
                  errors={:inline}
                  target={nil}
                />
                <span :if={@storing > 0} class="text-xs opacity-70 flex items-center gap-1">
                  <span class="loading loading-spinner loading-xs"></span> {gettext("Storing…")}
                </span>
              </div>
              <p class="text-xs opacity-60">{gettext("Images, video, audio and documents, mixed; a recording is sent to the models as audio. Each file is kept in the AI Lab library so the run can be repeated.")}</p>
              <p :for={err <- upload_errors(@uploads.media)} class="text-xs text-error">{Lab.upload_error(err)}</p>
              <div :for={entry <- @uploads.media.entries} class="flex items-center gap-2 text-xs">
                <progress class="progress progress-primary w-32" value={entry.progress} max="100"></progress>
                <span class="truncate">{entry.client_name}</span>
                <button type="button" class="btn btn-ghost btn-xs" phx-click="cancel_upload" phx-value-ref={entry.ref}>×</button>
                <span :for={err <- upload_errors(@uploads.media, entry)} class="text-error">{Lab.upload_error(err)}</span>
              </div>
              <div :if={@attachments != []} class="flex flex-wrap gap-2">
                <div :for={{a, i} <- Enum.with_index(@attachments)} class="flex items-center gap-2 rounded-box border border-base-300 pl-1 pr-2 py-1 bg-base-200/40">
                  <img :if={thumb(a)} src={thumb(a)} class="w-10 h-10 rounded object-cover" alt="" />
                  <.icon :if={!thumb(a)} name={kind_icon(a["kind"])} class="w-6 h-6 opacity-70 m-2" />
                  <div class="text-xs max-w-40">
                    <div class="truncate font-medium">{a["name"]}</div>
                    <div class="opacity-60">{a["kind"]} · {size_text(a["bytes"])}<span :if={a["marked_from"]}> · {gettext("marked")}</span></div>
                  </div>
                  <button :if={a["kind"] == "image"} type="button" class="btn btn-ghost btn-xs" phx-click="markup" phx-value-i={i} title={gettext("Draw boxes, arrows or lines on it; the marked copy is sent")}>
                    <.icon name="hero-pencil" class="w-3.5 h-3.5" /> {gettext("Mark up")}
                  </button>
                  <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="remove_attachment" phx-value-i={i} aria-label={gettext("Remove")}>×</button>
                </div>
              </div>
            </div>

            <%!-- output --%>
            <div class="space-y-2" id="experiment-answer-as">
              <input type="hidden" name="f[mode]" value={@form["mode"]} />
              <div class="flex flex-wrap items-center gap-2">
                <span class="text-sm font-medium">{gettext("Answer with")}</span>
                <div class="flex flex-wrap gap-1" role="group" aria-label={gettext("Answer with")}>
                  <button
                    :for={{out, label, icon} <- outputs()}
                    type="button"
                    class={["btn btn-sm gap-1", if(output_on?(@form, out), do: "btn-primary", else: "btn-outline")]}
                    phx-click="toggle_output"
                    phx-value-output={out}
                    disabled={output_off_limits?(@form, out)}
                    title={if output_off_limits?(@form, out), do: gettext("Not with JSON or scores: those are text alone.")}
                    aria-pressed={to_string(output_on?(@form, out))}
                  >
                    <.icon name={if(output_on?(@form, out), do: "hero-check", else: icon)} class="w-4 h-4" /> {label}
                  </button>
                </div>
                <span class="text-xs opacity-60">{gettext("Switch on any mix; a transcript comes alone.")}</span>
              </div>

              <div class="rounded-box border border-base-300 bg-base-200/30 p-3 space-y-3" id="experiment-answer-options">
                <%!-- text: a format, and its box --%>
                <div :if={output_on?(@form, "text")} class="space-y-2" id="experiment-answer-text">
                  <div class="flex flex-wrap items-center gap-1" role="group" aria-label={gettext("Format")}>
                    <span class="text-xs font-medium opacity-70 mr-1">{gettext("Text format")}</span>
                    <button
                      :for={{mode, label} <- text_formats()}
                      type="button"
                      class={["btn btn-xs", if(@form["mode"] == mode, do: "btn-neutral", else: "btn-ghost")]}
                      phx-click="set_mode"
                      phx-value-mode={mode}
                      disabled={format_off_limits?(@form, mode)}
                      title={if format_off_limits?(@form, mode), do: gettext("Text alone: switch Image and Audio off to use it.")}
                      aria-pressed={to_string(@form["mode"] == mode)}
                    >
                      {label}
                    </button>
                  </div>

                  <p :if={@form["mode"] == "text"} class="text-xs opacity-70">
                    {gettext("Each model answers in its own words.")}
                  </p>

                  <div :if={@form["mode"] == "custom"} class="space-y-1">
                    <textarea name="f[format]" rows="3" class="textarea textarea-bordered textarea-sm w-full text-sm" phx-debounce="400"
                      aria-label={gettext("Custom")}
                      placeholder={gettext("Describe the answer, e.g. Answer only in Morse code, or A table with three columns: object, colour, count")}>{@form["format"]}</textarea>
                    <p class="text-xs opacity-70">{gettext("Sent after the system prompt as the answer format.")}</p>
                  </div>

                  <div :if={@form["mode"] == "json"} class="space-y-1">
                    <textarea name="f[schema]" rows="10" class="textarea textarea-bordered textarea-sm w-full font-mono text-xs" phx-debounce="500"
                      aria-label={gettext("JSON")}>{@form["schema"]}</textarea>
                    <p class="text-xs opacity-70">{gettext("A JSON schema: edit the example or empty it for any JSON object. The answers line up as a table, one column per key.")}</p>
                  </div>

                  <div :if={@form["mode"] == "judge"} class="space-y-1">
                    <textarea name="f[criteria]" rows="8" class="textarea textarea-bordered textarea-sm w-full text-sm" phx-debounce="500"
                      aria-label={gettext("Scores per criterion")}>{@form["criteria"]}</textarea>
                    <p class="text-xs opacity-70">{gettext("One criterion per line, as Name: what it means. Each gets a score from 1 to 10 with a reason; the scores line up as a table.")}</p>
                  </div>

                  <p class="text-xs opacity-60">
                    {gettext("JSON and scores come as text alone, so they don't mix with Image or Audio.")}
                  </p>
                </div>

                <%!-- transcript: the audio files written down --%>
                <div :if={transcript?(@form)} class="space-y-2" id="experiment-answer-transcript">
                  <p class="text-xs font-medium opacity-70">{gettext("Transcript")}</p>
                  <p class="text-xs opacity-70">
                    {gettext("Each model writes down every audio file attached: add them from the library, upload or record them. The message box above takes the instructions. Only the models that can hear audio, and speech-to-text models, are offered.")}
                  </p>
                  <div class="grid gap-2 sm:grid-cols-2">
                    <label class="flex flex-col gap-1">
                      <span class="text-xs">{gettext("Language (optional)")}</span>
                      <input type="text" name="f[language]" value={@form["language"]} placeholder="en, et, ru…" class="input input-sm input-bordered w-full" phx-debounce="400" />
                    </label>
                    <label class="flex flex-col gap-1">
                      <span class="text-xs">{gettext("Path")}</span>
                      <span class="select select-sm w-full">
                        <select name="f[transport]" aria-label={gettext("Path")}>
                          <option value="" selected={@form["transport"] in ["", nil]}>{gettext("Automatic (by the model)")}</option>
                          <option value="transcriptions" selected={@form["transport"] == "transcriptions"}>{gettext("Speech-to-text API (e.g. whisper)")}</option>
                          <option value="chat" selected={@form["transport"] == "chat"}>{gettext("Chat (a model that hears)")}</option>
                        </select>
                      </span>
                    </label>
                  </div>
                </div>

                <%!-- image --%>
                <div :if={output_on?(@form, "image")} class="space-y-1" id="experiment-answer-image">
                  <p class="text-xs font-medium opacity-70">{gettext("Image")}</p>
                  <p class="text-xs opacity-70">
                    {gettext("With images attached, each model edits them as the message says; without, it makes a new one. Pick image models (e.g. google/gemini-2.5-flash-image). The pictures are kept in the AI Lab library.")}
                  </p>
                  <p :if={output_on?(@form, "text")} class="text-xs opacity-70">
                    {gettext("With Text on too, models that can (Gemini's image models on OpenRouter) also write about what they made.")}
                  </p>
                </div>

                <%!-- audio: the answer spoken --%>
                <div :if={output_on?(@form, "audio")} class="space-y-2" id="experiment-answer-audio">
                  <p class="text-xs font-medium opacity-70">{gettext("Audio")}</p>
                  <p class="text-xs opacity-70">
                    {gettext("Each model's answer, spoken. A speaking model (openai/gpt-audio or gpt-audio-mini) answers in its own voice; any other model writes its answer and the speaking model below reads it aloud. The clips are kept in the AI Lab library.")}
                  </p>
                  <Lab.speech_fields
                    prefix="f"
                    form={@form}
                    endpoint={first_endpoint(@endpoints, @targets)}
                    endpoints={@endpoints}
                    connections={@connections}
                    model_label={gettext("Speaking model (reads written answers aloud)")}
                  />
                </div>
              </div>
            </div>

            <%!-- models --%>
            <div class="space-y-2">
              <Lab.models_head title={gettext("Models") <> " (#{length(@targets)})"}>
                <:actions>
                  <button type="button" class="btn btn-xs btn-ghost" phx-click="add_target" disabled={length(@targets) >= 12}>
                    <.icon name="hero-plus" class="w-3.5 h-3.5" /> {gettext("Add a model")}
                  </button>
                </:actions>
              </Lab.models_head>
              <p :if={@endpoints == []} class="text-sm text-warning">{gettext("No endpoint is set up yet: add one with New endpoint.")}</p>
              <Lab.model_lists endpoints={@endpoints} connections={@connections} rev={@catalogue_rev} hearing={transcript?(@form)} />
              <div :for={{t, i} <- Enum.with_index(@targets)} class="flex gap-2 items-center">
                <Lab.model_row name={"t[#{i}]"} target={t} endpoints={@endpoints} connections={@connections} hearing={transcript?(@form)} />
                <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="remove_target" phx-value-i={i} aria-label={gettext("Remove")}>×</button>
              </div>
              <p class="text-xs opacity-60">{gettext("Pick the endpoint (the connection) on the left. Leave the model empty for the endpoint's own, or pick another from the list to try it through the same connection.")}</p>
            </div>

            <details class="collapse collapse-arrow bg-base-200/40 rounded-box">
              <summary class="collapse-title text-sm py-2 min-h-0">{gettext("More")}</summary>
              <div class="collapse-content grid gap-2 md:grid-cols-2">
                <label class="flex flex-col gap-1">
                  <span class="text-xs">{gettext("Temperature")}</span>
                  <input type="text" name="f[temperature]" value={@form["temperature"]} class="input input-sm input-bordered w-full" phx-debounce="400" />
                </label>
                <label class="flex flex-col gap-1">
                  <span class="text-xs">{gettext("Max tokens")}</span>
                  <input type="text" name="f[max_tokens]" value={@form["max_tokens"]} class="input input-sm input-bordered w-full" phx-debounce="400" />
                </label>
              </div>
            </details>

            <p :if={@error} class="text-error text-sm" role="alert">{@error}</p>
            <div class="flex justify-end gap-2">
              <button type="submit" class="btn btn-primary" disabled={@targets == [] or @storing > 0}>
                <.icon name="hero-play" class="w-4 h-4" />
                {if @experiment, do: gettext("Run again"), else: gettext("Run")}
              </button>
            </div>
          </form>
        </div>

        <%!-- results --%>
        <div :if={@experiment} class="space-y-3" id="experiment-results">
          <div class="flex flex-wrap items-center gap-2">
            <h2 class="font-semibold">{gettext("Answers")}</h2>
            <span :if={@running} class="loading loading-dots loading-sm"></span>
            <span class="text-xs opacity-60">{gettext("Total")} {money(@experiment.total_cost)}</span>
            <.link :if={@parent} patch={path(@parent.uuid)} class="link text-xs">{gettext("Open the earlier run")}</.link>
            <div class="flex-1"></div>
            <button type="button" class="btn btn-ghost btn-xs" phx-click="star" phx-value-uuid={@experiment.uuid}>
              <.icon name={if @experiment.starred, do: "hero-star-solid", else: "hero-star"} class={if @experiment.starred, do: "w-4 h-4 text-warning", else: "w-4 h-4"} />
            </button>
            <Lab.delete_menu id="experiment-delete" uuid={@experiment.uuid} />
          </div>

          <form phx-submit="save_meta" class="flex flex-wrap gap-2">
            <input type="text" name="label" value={@experiment.label} maxlength="200" placeholder={gettext("Title")} class="input input-sm input-bordered w-56" />
            <input type="text" name="note" value={@experiment.note} placeholder={gettext("Note")} class="input input-sm input-bordered flex-1" />
            <button type="submit" class="btn btn-sm">{gettext("Save")}</button>
          </form>

          <% keys = Experiments.table_keys(@experiment.results) %>
          <div :if={keys != []} class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
            <table class="table table-sm">
              <thead>
                <tr>
                  <th>{gettext("Model")}</th>
                  <th :for={k <- keys}>{String.replace_prefix(k, "scores.", "")}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={r <- @experiment.results}>
                  <td class="font-mono text-xs">{r.model}</td>
                  <td :for={k <- keys} class="text-sm">{value_text(Experiments.table_value(r, k))}</td>
                </tr>
              </tbody>
            </table>
          </div>

          <div class="grid gap-3 md:grid-cols-2 2xl:grid-cols-3">
            <div :for={r <- @experiment.results} class={["card bg-base-100 border", r.status == "error" && "border-error/50", r.status == "skipped" && "border-warning/50", r.status not in ["error", "skipped"] && "border-base-300"]}>
              <div class="card-body p-3 gap-2">
                <div class="flex items-start gap-2">
                  <div class="flex-1 min-w-0">
                    <p class="font-mono text-xs font-semibold truncate" title={r.model}>{r.model || "—"}</p>
                    <p class="text-xs opacity-60 truncate">{r.endpoint_name}</p>
                  </div>
                  <span :if={r.status in ["pending", "running"]} class="loading loading-spinner loading-xs"></span>
                  <span :if={r.status == "ok"} class="text-xs opacity-60 whitespace-nowrap">
                    {if r.latency_ms, do: "#{Float.round(r.latency_ms / 1000, 1)} s"} · {money(r.cost)}
                  </span>
                </div>
                <Lab.answer_skeleton :if={r.status in ["pending", "running"]} outputs={Experiments.outputs(@experiment.input)} />
                <div :if={r.status in ["error", "skipped"]} class={["text-sm rounded px-2 py-1", r.status == "error" && "bg-error/10 text-error", r.status == "skipped" && "bg-warning/10"]}>
                  {r.error["message"]}
                </div>
                <.answer_pictures images={answer_images(r)} />
                <.answer_audio clips={answer_clips(r)} />
                <div :if={r.output} class="text-sm whitespace-pre-wrap break-words max-h-80 overflow-y-auto">{r.output}</div>
                <p :if={r.output_json && r.output_json["audio_error"]} class="text-xs text-warning">
                  {gettext("Not spoken: %{reason}", reason: r.output_json["audio_error"])}
                </p>
                <details :if={r.output_json && keys == [] && answer_images(r) == [] && answer_clips(r) == [] && !r.output_json["audio_error"]} class="text-xs">
                  <summary class="cursor-pointer opacity-70">JSON</summary>
                  <pre class="whitespace-pre-wrap break-all">{Json.encode_pretty!(r.output_json)}</pre>
                </details>
                <% before = parent_result(@parent, r) %>
                <details :if={before && (is_binary(before.output) or answer_images(before) != [] or answer_clips(before) != [])} class="text-xs border-t border-base-300 pt-2">
                  <summary class="cursor-pointer opacity-70">
                    {gettext("Earlier answer")} ({before.model})
                  </summary>
                  <.answer_pictures images={answer_images(before)} />
                  <.answer_audio clips={answer_clips(before)} />
                  <div class="whitespace-pre-wrap break-words opacity-80 mt-1 max-h-60 overflow-y-auto">{before.output}</div>
                </details>
              </div>
            </div>
          </div>
        </div>

      <%!-- `unsaved`: what is drawn lives in the browser only, so one stray
           Escape or backdrop click must not throw it away. --%>
      <.modal :if={@markup} id="markup-modal" show unsaved on_close="markup_close" max_width="5xl" max_height="85vh">
          <div class="flex items-center gap-2 mb-2">
            <h3 id="markup-modal-title" class="font-semibold flex-1 truncate">{gettext("Mark up")} · {@markup.name}</h3>
            <button type="button" class="btn btn-ghost btn-sm btn-square" phx-click="markup_close" aria-label={gettext("Close")}>
              <.icon name="hero-x-mark" class="w-4 h-4" />
            </button>
          </div>
          <p class="text-xs opacity-60 mb-2">{gettext("Drag to draw. The marked copy is stored beside the original and sent in its place.")}</p>
          <div
            id={"markup-editor-#{@composer}-#{@markup.i}"}
            phx-hook="PhoenixKitAIImageMarkup"
            phx-update="ignore"
            data-src={@markup.src}
            data-type={@markup.type}
            data-label-box={gettext("Box")}
            data-label-arrow={gettext("Arrow")}
            data-label-pen={gettext("Pen")}
            data-label-undo={gettext("Undo")}
            data-label-clear={gettext("Clear")}
            data-label-save={gettext("Use the marked copy")}
          >
          </div>
      </.modal>

      <.live_component
        module={PhoenixKitWeb.Live.Components.MediaSelectorModal}
        id="experiments-media-selector"
        show={@show_picker}
        mode={:multiple}
        selected_uuids={[]}
        phoenix_kit_current_user={@phoenix_kit_current_scope && @phoenix_kit_current_scope.user}
        title={gettext("Add from the media library")}
      />
      <Lab.lightbox lightbox={@lightbox} />
    </Lab.lab>
    """
  end
end
