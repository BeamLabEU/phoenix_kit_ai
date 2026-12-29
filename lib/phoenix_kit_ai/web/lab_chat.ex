defmodule PhoenixKitAI.Web.LabChat do
  @moduledoc """
  AI → Lab, Conversation turn by turn: a conversation with one model
  (comparing models is One-shot's job). Each message (text, files, a
  recording) goes to the model with the conversation so far. Chats made
  when a chat could hold up to four models still show a column each and go
  on with all of them. Kept as a *chat* in the history (`PhoenixKitAI.Experiments`,
  `kind: "chat"`): reopen it and go on, from any device.
  """
  alias PhoenixKitAI.Web.Dates
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Modules.Storage.URLSigner
  alias PhoenixKit.PubSub.Manager, as: PubSubManager
  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Experiments.Files
  alias PhoenixKitAI.Web.{Lab, MessageShape}

  @recorder "lab-chat-recorder"

  @impl true
  def mount(_params, session, socket) do
    # The session the page runs in, for `Lab.may_change?/2` to check a
    # manager's right again on every write (`Access.may_manage?/1`).
    socket = PhoenixKitAI.Web.Access.assign_session(socket, session)

    if connected?(socket) do
      Experiments.subscribe()
      AI.subscribe_endpoints()
      Experiments.finish_abandoned()
      Lab.watch_catalogue(Lab.connections())
    end

    {endpoints, _} = AI.list_endpoints(enabled: true, page: 1, page_size: 100)

    {:ok,
     socket
     |> assign(
       page_title: gettext("Lab"),
       page_section: gettext("AI"),
       page_section_path: PhoenixKitAI.Routes.ai_path(),
       page_crumbs: [],
       current_path: Lab.path(:chat),
       endpoints: endpoints,
       connections: Lab.connections(),
       catalogue_rev: 0,
       switch_pending: nil,
       chat: nil,
       watching: nil,
       targets: default_targets(endpoints),
       setup: blank_setup(),
       message: "",
       attachments: [],
       storing: 0,
       lightbox: nil,
       composer: 0,
       error: nil,
       recorder_id: @recorder
     )
     |> allow_upload(:media,
       accept: :any,
       max_entries: 10,
       max_file_size: 100_000_000,
       auto_upload: true,
       progress: &upload_progress/3
     )
     |> Lab.mount_history(:chat)}
  end

  @impl true
  def handle_params(%{"uuid" => uuid}, _url, socket) do
    case Lab.visible(socket, uuid) do
      %{kind: "chat", input: %{"live" => true}} = call ->
        {:noreply, push_navigate(socket, to: Lab.path(call))}

      %{kind: "chat"} = chat ->
        socket =
          if socket.assigns.watching == chat.uuid and
               match?(%{uuid: uuid} when uuid == chat.uuid, socket.assigns.chat),
             do: socket,
             else: assign(socket, setup: setup_from(chat), switch_pending: nil)

        {:noreply, socket |> watch(chat.uuid) |> assign(chat: chat, error: nil)}

      %{} = run ->
        {:noreply, push_navigate(socket, to: Lab.path(run))}

      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("That chat no longer exists."))
         |> push_patch(to: Lab.path(:chat))}
    end
  end

  def handle_params(_params, _url, socket), do: {:noreply, assign(socket, chat: nil)}

  @doc false
  def phoenix_kit_scope_changed(socket) do
    socket = Lab.load_history(socket)

    case socket.assigns.chat do
      %{} = chat ->
        if Lab.may_see?(socket, chat),
          do: socket,
          else: socket |> assign(chat: nil) |> push_patch(to: Lab.path(:chat))

      _ ->
        socket
    end
  end

  defp default_targets(endpoints) do
    for e <- Enum.take(Lab.answering_endpoints(endpoints), 1),
        do: %{"endpoint_uuid" => e.uuid, "model" => ""}
  end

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

  # ── events ───────────────────────────────────────────────────────────

  @impl true
  def handle_event(event, params, socket) when event in ["lightbox", "lightbox_close"] do
    {:ok, socket} = Lab.lightbox_event(event, params, socket)
    {:noreply, socket}
  end

  def handle_event(event, params, socket) when event in ~w(history_search history_all star) do
    {:noreply, socket} = Lab.handle_history(event, params, socket)
    {:noreply, refresh(socket)}
  end

  def handle_event("new", _, socket) do
    {:noreply,
     socket
     |> drop_uploads()
     |> assign(
       chat: nil,
       setup: blank_setup(),
       message: "",
       attachments: [],
       composer: socket.assigns.composer + 1,
       error: nil
     )
     |> push_patch(to: Lab.path(:chat))}
  end

  # Auto (the model draws when asked) or Choose (the switches decide).
  def handle_event("set_reply", %{"reply" => reply}, socket) when reply in ~w(auto fixed),
    do: {:noreply, assign(socket, setup: Map.put(socket.assigns.setup, "reply", reply))}

  def handle_event("set_reply", _params, socket), do: {:noreply, socket}

  # Text and Image switch on and off; one of them stays on.
  def handle_event("toggle_output", %{"output" => out}, socket)
      when out in ~w(text image) do
    outs = socket.assigns.setup["outputs"]

    outs =
      cond do
        out not in outs -> Enum.filter(~w(text image), &(&1 in [out | outs]))
        Enum.any?(outs -- [out]) -> List.delete(outs, out)
        true -> outs
      end

    {:noreply, assign(socket, setup: Map.put(socket.assigns.setup, "outputs", outs))}
  end

  def handle_event("toggle_output", _params, socket), do: {:noreply, socket}

  def handle_event("change", params, socket) do
    socket = socket |> maybe_save_title(params["s"]) |> maybe_switch(params["switch"])

    setup =
      case params["s"] do
        %{} = s ->
          Map.merge(
            socket.assigns.setup,
            Map.take(strings(s), ~w(label system voice_model voice picture_model))
          )

        _ ->
          socket.assigns.setup
      end

    {:noreply,
     assign(socket,
       setup: setup,
       targets: parse_targets(params["t"], socket.assigns.targets),
       message:
         if(is_binary(params["message"]), do: params["message"], else: socket.assigns.message)
     )}
  end

  def handle_event("remove_attachment", %{"i" => i}, socket),
    do: {:noreply, assign(socket, attachments: delete_at(socket.assigns.attachments, i))}

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    if Enum.any?(socket.assigns.uploads.media.entries, &(&1.ref == ref)),
      do: {:noreply, cancel_upload(socket, :media, ref)},
      else: {:noreply, socket}
  end

  def handle_event("send", params, socket) do
    {:noreply, socket} = handle_event("change", params, socket)
    a = socket.assigns

    turn = %{
      "text" => String.trim(a.message),
      "attachments" => a.attachments,
      "outputs" => sent_outputs(a.setup),
      "reply" => a.setup["reply"],
      "voice_model" => String.trim(a.setup["voice_model"] || ""),
      "voice" => String.trim(a.setup["voice"] || "")
    }

    with {:ok, chat} <- ensure_chat(socket),
         {:ok, chat} <-
           Experiments.send_turn(chat, turn, user_uuid: PhoenixKitWeb.Actor.uuid(socket)) do
      socket =
        socket
        |> assign(
          chat: chat,
          message: "",
          attachments: [],
          composer: a.composer + 1,
          error: nil
        )
        |> Lab.load_history()

      if a.chat,
        do: {:noreply, socket},
        else: {:noreply, push_patch(socket, to: Lab.path(:chat, chat.uuid))}
    else
      {:error, :empty_input} ->
        {:noreply, assign(socket, error: gettext("Write a message or add a file."))}

      {:error, :no_models} ->
        {:noreply, assign(socket, error: gettext("Pick at least one model."))}

      {:error, :busy} ->
        {:noreply, assign(socket, error: gettext("Wait for the answers to the last message."))}

      {:error, :not_yours} ->
        {:noreply,
         assign(socket, error: gettext("Only the person who started this chat can continue it."))}

      {:error, _} ->
        {:noreply, assign(socket, error: gettext("The message could not be sent."))}
    end
  end

  def handle_event("save_title", %{"label" => label}, socket) when is_binary(label) do
    with %{} = chat <- socket.assigns.chat,
         true <- Lab.may_change?(socket, chat),
         {:ok, chat} <- Experiments.update_meta(chat, %{"label" => label}) do
      {:noreply, socket |> assign(chat: chat) |> Lab.load_history()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("delete", _params, socket) do
    with %{} = chat <- socket.assigns.chat,
         true <- Lab.may_change?(socket, chat),
         :ok <- Experiments.delete(chat) do
      {:noreply,
       socket |> assign(chat: nil) |> Lab.load_history() |> push_patch(to: Lab.path(:chat))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp maybe_save_title(%{assigns: %{chat: %{} = chat}} = socket, %{"label" => label})
       when is_binary(label) do
    # Only a title typed here: the box can hold an older one than the chat
    # (renamed in another tab), and every event of the form carries it.
    with true <- String.trim(label) != String.trim(socket.assigns.setup["label"] || ""),
         true <- String.trim(label) != String.trim(chat.label || ""),
         true <- Lab.may_change?(socket, chat),
         {:ok, chat} <- Experiments.update_meta(chat, %{"label" => label}) do
      socket |> assign(chat: chat) |> Lab.load_history()
    else
      _ -> socket
    end
  end

  defp maybe_save_title(socket, _s), do: socket

  # The header's model picker: the next message goes to the model picked.
  defp maybe_switch(%{assigns: %{chat: %{results: [r]} = chat}} = socket, %{} = sw) do
    current = Lab.source_value(chat_target(chat))
    pending = socket.assigns[:switch_pending]
    {picked, model} = switch_choice(sw, current, pending, r.model)
    source = switch_source(picked)

    cond do
      picked == current and pending != nil and picked != pending ->
        # Back to the chat's own choice.
        assign(socket, switch_pending: nil)

      match?({:connection, _}, source) and model == "" ->
        assign(socket, switch_pending: picked)

      true ->
        do_switch(socket, chat, r, picked, current, source, model)
    end
  end

  defp maybe_switch(socket, _sw), do: socket

  # A new choice starts with no model (the old one was the old choice's):
  # an endpoint then answers with its own; a connection waits for one.
  defp switch_choice(sw, current, pending, old_model) do
    picked = if is_binary(sw["source"]), do: sw["source"], else: current
    model = if is_binary(sw["model"]), do: String.trim(sw["model"]), else: old_model
    {picked, if(picked != current and picked != pending, do: "", else: model)}
  end

  defp switch_source("c:" <> uuid), do: {:connection, uuid}
  defp switch_source(uuid), do: uuid

  defp do_switch(socket, chat, r, picked, current, source, model) do
    with true <- picked != "",
         true <- picked != current or model != r.model,
         true <- Lab.may_change?(socket, chat),
         {:ok, chat} <- Experiments.switch_model(chat, source, model) do
      socket |> assign(chat: chat, switch_pending: nil) |> Lab.load_history()
    else
      {:error, :busy} ->
        assign(socket, error: gettext("Wait for the answers to the last message."))

      _ ->
        socket
    end
  end

  defp connection_target?(%{"connection_uuid" => uuid}), do: uuid not in [nil, ""]
  defp connection_target?(_target), do: false

  defp pending_target("c:" <> uuid), do: %{"connection_uuid" => uuid}
  defp pending_target(_pending), do: nil

  # What the chat's one model is asked through, as a picker's target.
  defp chat_target(%{targets: [t | _]}) when is_map(t), do: t

  defp chat_target(%{results: [r | _]}),
    do: %{"endpoint_uuid" => r.endpoint_uuid, "model" => r.model}

  defp chat_target(_chat), do: %{}

  defp model_list(%{"connection_uuid" => uuid}) when is_binary(uuid), do: "lab-models-c-" <> uuid
  defp model_list(%{"endpoint_uuid" => uuid}) when is_binary(uuid), do: "lab-models-" <> uuid
  defp model_list(_target), do: nil

  defp same_model?(a, b), do: String.trim_leading(a, "~") == b or String.ends_with?(a, "/" <> b)

  # Text and Image as the last message asked (the page asks for no speech);
  # Auto keeps them for a change to Choose, with Text on.
  defp switches(outs, reply) do
    outs = Enum.reject(outs, &(&1 == "audio"))
    if reply == "auto" or outs == [], do: Enum.uniq(["text" | outs]), else: outs
  end

  # An open chat's switches start as its last message left them.
  defp setup_from(chat) do
    turns = turns(chat)
    last = List.last(turns) || %{}

    setting = fn key -> last[key] || chat.input[key] end
    reply = setting.("reply") || "fixed"
    outs = switches(Experiments.turn_outputs(chat, length(turns) - 1), reply)

    Map.merge(blank_setup(), %{
      "label" => chat.label || "",
      "reply" => reply,
      "outputs" => outs,
      "picture_model" => setting.("picture_model") || "",
      "voice_model" => setting.("voice_model") || "",
      "voice" => setting.("voice") || ""
    })
  end

  # The first message starts the chat with the models and system prompt set.
  # Only the chat's owner (or a manager) continues it: one who may only see
  # it gets an error rather than turns written into someone else's chat.
  defp ensure_chat(%{assigns: %{chat: %{} = chat}} = socket) do
    if Lab.may_change?(socket, chat), do: {:ok, chat}, else: {:error, :not_yours}
  end

  defp ensure_chat(socket) do
    a = socket.assigns
    # One model per chat (older chats may hold up to four).
    targets = a.targets |> Enum.filter(&Lab.target_set?/1) |> Enum.take(1)

    if String.trim(a.message) == "" and a.attachments == [] do
      {:error, :empty_input}
    else
      Experiments.start_chat(
        %{
          label: a.setup["label"],
          input: %{
            "system" => String.trim(a.setup["system"] || ""),
            "outputs" => sent_outputs(a.setup),
            "reply" => a.setup["reply"],
            "voice_model" => String.trim(a.setup["voice_model"] || ""),
            "voice" => String.trim(a.setup["voice"] || "")
          },
          targets: targets
        },
        user_uuid: PhoenixKitWeb.Actor.uuid(socket)
      )
    end
  end

  # ── messages ─────────────────────────────────────────────────────────

  @impl true
  def handle_info({:experiment_updated, uuid}, socket) do
    socket = Lab.schedule_reload(socket)

    if socket.assigns.chat && socket.assigns.chat.uuid == uuid,
      do: {:noreply, refresh(socket)},
      else: {:noreply, socket}
  end

  def handle_info(:reload_history, socket), do: {:noreply, Lab.reload(socket)}

  def handle_info({:capabilities_refreshed, _base_urls}, socket),
    do: {:noreply, update(socket, :catalogue_rev, &(&1 + 1))}

  def handle_info({:audio_recorded, @recorder, clip}, socket) do
    user = PhoenixKitWeb.Actor.uuid(socket)
    format = to_string(clip[:format] || "wav")
    data = clip[:data]

    name =
      "Recording #{Dates.clock(DateTime.utc_now(), socket.assigns[:phoenix_kit_current_scope])}.#{format}"

    type = "audio/" <> if(format == "mp3", do: "mpeg", else: format)
    store_async(socket, fn -> Files.store_bytes(data, name, type, user) end)
    {:noreply, assign(socket, storing: socket.assigns.storing + 1)}
  end

  def handle_info({:stored, token, result}, socket) do
    socket = assign(socket, storing: max(socket.assigns.storing - 1, 0))

    case result do
      _ when token != socket.assigns.composer ->
        {:noreply, socket}

      {:ok, attachment} ->
        {:noreply, assign(socket, attachments: socket.assigns.attachments ++ [attachment])}

      _ ->
        {:noreply, stored_failed(socket)}
    end
  end

  # An endpoint saved (in another tab, say): the list follows.
  def handle_info({event, _uuid}, socket)
      when event in [:endpoint_created, :endpoint_updated, :endpoint_deleted],
      do:
        {:noreply,
         assign(socket, endpoints: Lab.enabled_endpoints(), connections: Lab.connections())}

  def handle_info(msg, socket) do
    Logger.debug("[PhoenixKitAI.Web.LabChat] unexpected message: #{MessageShape.describe(msg)}")
    {:noreply, socket}
  end

  defp refresh(socket) do
    case socket.assigns.chat do
      %{uuid: uuid} -> assign(socket, chat: Experiments.get(uuid))
      _ -> socket
    end
  end

  # ── files ────────────────────────────────────────────────────────────

  defp drop_uploads(socket) do
    Enum.reduce(socket.assigns.uploads.media.entries, socket, &cancel_upload(&2, :media, &1.ref))
  end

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

        _ ->
          {:noreply, stored_failed(socket)}
      end
    else
      {:noreply, socket}
    end
  end

  defp store_async(socket, fun) do
    lv = self()
    token = socket.assigns.composer

    Task.start(fn ->
      result =
        try do
          fun.()
        catch
          _kind, _ -> {:error, :raised}
        end

      send(lv, {:stored, token, result})
    end)
  end

  defp stored_failed(socket) do
    Logger.warning("[PhoenixKitAI.Web.LabChat] storing a file failed")
    put_flash(socket, :error, gettext("A file could not be stored in the AI Playground library."))
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp strings(map), do: Map.filter(map, fn {k, v} -> is_binary(k) and is_binary(v) end)

  defp delete_at(list, i) when is_binary(i) do
    case Integer.parse(i) do
      {n, ""} when n >= 0 -> List.delete_at(list, n)
      _ -> list
    end
  end

  defp delete_at(list, _i), do: list

  defp parse_targets(rows, current) when is_map(rows) do
    rows
    |> Enum.filter(fn {i, row} -> is_map(row) and match?({_, ""}, Integer.parse(i)) end)
    |> Enum.sort_by(fn {i, _} -> i |> Integer.parse() |> elem(0) end)
    |> Enum.with_index()
    |> Enum.map(fn {{_, row}, i} -> Lab.target_from(row, Enum.at(current, i)) end)
    |> Enum.take(1)
  end

  defp parse_targets(_rows, current), do: current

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

  defp blank_setup,
    do: %{
      "label" => "",
      "system" => "",
      "outputs" => ["text"],
      "reply" => "auto",
      "picture_model" => "",
      "voice_model" => "",
      "voice" => ""
    }

  defp reply_formats do
    [
      {"text", gettext("Text"), "hero-document-text"},
      {"image", gettext("Image"), "hero-photo"}
    ]
  end

  # What a message asks for: in Auto, words (and speech when on); else
  # the switches.
  defp sent_outputs(%{"reply" => "auto"}), do: ["text"]
  defp sent_outputs(%{"outputs" => outs}), do: Enum.reject(outs, &(&1 == "audio"))

  # A reply with something to show: words, pictures or a clip.
  defp reply_shown?(reply),
    do: reply["text"] not in [nil, ""] or (reply["images"] || []) != [] or is_map(reply["audio"])

  defp image_url(%{"file_uuid" => uuid}, size) when is_binary(uuid) do
    URLSigner.signed_url(uuid, size)
  rescue
    _ -> nil
  end

  defp image_url(%{"url" => "https://" <> _ = url}, _size), do: url
  defp image_url(_img, _size), do: nil

  defp clip_url(%{"file_uuid" => uuid}) when is_binary(uuid) do
    URLSigner.signed_url(uuid, "original")
  rescue
    _ -> nil
  end

  defp clip_url(_clip), do: nil

  defp money(nil), do: "—"

  # A reply can cost a fraction of a hundred-thousandth of a dollar.
  defp money(%Decimal{} = d) do
    rounded = Decimal.round(d, 5)

    if Decimal.eq?(rounded, 0) and Decimal.gt?(d, 0),
      do: "< $0.00001",
      else: "$" <> (rounded |> Decimal.normalize() |> Decimal.to_string(:normal))
  end

  defp money(s) when is_binary(s) do
    case Decimal.parse(s) do
      {d, ""} -> money(d)
      _ -> "—"
    end
  end

  defp seconds(nil), do: nil
  defp seconds(ms), do: "#{Float.round(ms / 1000, 1)} s"

  defp turns(%{input: input}), do: input["turns"] || []

  # Whole class names, so Tailwind keeps them.
  defp cols(1), do: "md:grid-cols-1"
  defp cols(2), do: "md:grid-cols-2"
  defp cols(3), do: "md:grid-cols-3"
  defp cols(_), do: "md:grid-cols-2 2xl:grid-cols-4"

  defp busy?(%{status: "running"}), do: true
  defp busy?(_), do: false

  # ── render ───────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <Lab.lab
      viewer={@phoenix_kit_current_scope}
      tab={:chat}
      history={@history}
      history_q={@history_q}
      history_starred={@history_starred}
      history_all={@history_all}
      current_uuid={@chat && @chat.uuid}
    >
      <Lab.conversation_modes live={false} />
      <div id="lab-chat">
        <form
          id="lab-chat-form"
          class="card bg-base-100 border border-base-300 flex flex-col overflow-hidden h-[75vh] xl:h-[calc(100vh-14.75rem)] min-h-[28rem]"
          phx-change="change"
          phx-submit="send"
        >
          <Lab.model_lists endpoints={@endpoints} connections={@connections} rev={@catalogue_rev} />
          <%!-- header: the title, the model, the total --%>
          <div class="shrink-0 flex flex-wrap items-center gap-x-3 gap-y-1 px-4 py-2 border-b border-base-300" id="lab-chat-head">
            <input
              type="text"
              name="s[label]"
              value={@setup["label"]}
              maxlength="200"
              placeholder={if @chat, do: gettext("Untitled chat"), else: gettext("New chat: title (optional)")}
              aria-label={gettext("Title")}
              class="input input-ghost input-sm text-base font-semibold flex-1 min-w-48 px-1"
              phx-debounce="600"
            />
            <div :for={r <- (@chat && @chat.results) || []} :if={@chat && length(@chat.results) == 1} class="flex items-center gap-1 min-w-0" id="lab-chat-switch">
              <Lab.source_select
                name="switch[source]"
                value={@switch_pending || Lab.source_value(chat_target(@chat))}
                endpoints={Lab.answering_endpoints(@endpoints)}
                connections={@connections}
                disabled={busy?(@chat)}
                class="select select-xs max-w-44"
              />
              <input
                :if={!@switch_pending and not connection_target?(chat_target(@chat))}
                type="hidden"
                name="switch[model]"
                value={r.model}
              />
              <span
                :if={!@switch_pending and not connection_target?(chat_target(@chat))}
                class="font-mono text-xs opacity-70 max-w-64 truncate"
                title={r.model}
              >
                {r.model}
              </span>
              <Lab.model_input
                :if={@switch_pending || connection_target?(chat_target(@chat))}
                id="lab-chat-switch-model"
                name="switch[model]"
                value={if @switch_pending, do: "", else: r.model}
                list={model_list(pending_target(@switch_pending) || chat_target(@chat))}
                size="xs"
                class="w-64"
                warn={@switch_pending != nil}
                placeholder={gettext("Pick or type a model")}
                label={gettext("Model: switch it for the next message")}
                title={gettext("Switch the model for the next message")}
                disabled={busy?(@chat)}
                debounce="blur"
              />
            </div>
            <span :if={@chat} class="text-xs opacity-60 tabular-nums" title={gettext("Total")}>
              {money(Enum.reduce(@chat.results, Decimal.new(0), &Decimal.add(&2, &1.cost || Decimal.new(0))))}
            </span>
            <div :if={@chat && @chat.input["system"] not in [nil, ""]} class="dropdown dropdown-end">
              <button type="button" tabindex="0" class="btn btn-ghost btn-xs gap-1" aria-label={gettext("System prompt")}>
                <.icon name="hero-cog-6-tooth" class="w-4 h-4" /> {gettext("System prompt")}
              </button>
              <div tabindex="0" class="dropdown-content z-10 card card-compact bg-base-100 border border-base-300 shadow w-96 max-w-[80vw] p-3 text-sm whitespace-pre-wrap">
                {@chat.input["system"]}
              </div>
            </div>
            <button :if={@chat} type="button" class="btn btn-ghost btn-xs btn-square" phx-click="star" phx-value-uuid={@chat.uuid} aria-label={if @chat.starred, do: gettext("Unstar"), else: gettext("Star")}>
              <.icon name={if @chat.starred, do: "hero-star-solid", else: "hero-star"} class={if @chat.starred, do: "w-4 h-4 text-warning", else: "w-4 h-4"} />
            </button>
            <button :if={@chat} type="button" class="btn btn-ghost btn-xs btn-square text-error" phx-click="delete" aria-label={gettext("Delete")}
              data-confirm={gettext("Delete this chat? Its files stay in the library.")}>
              <.icon name="hero-trash" class="w-4 h-4" />
            </button>
          </div>

          <%!-- the conversation; stays at its latest message as it grows --%>
          <div class="flex-1 min-h-0 overflow-y-auto flex flex-col-reverse" id="lab-chat-scroll">
            <div class="mb-auto px-4 py-4">
              <%!-- before the first message: the model and the system prompt --%>
              <div :if={!@chat} class="max-w-2xl mx-auto space-y-4" id="lab-chat-setup">
                <div class="space-y-2" id="lab-chat-model">
                  <Lab.models_head title={gettext("Model")} />
                  <p :if={@endpoints == []} class="text-sm text-warning">{gettext("No endpoint is set up yet: add one with New endpoint.")}</p>
                  <Lab.model_row :for={t <- Enum.take(@targets, 1)} name="t[0]" target={t} endpoints={@endpoints} connections={@connections} />
                  <p class="text-xs opacity-60">{gettext("One model per chat. To compare models on the same message, use One-shot.")}</p>
                </div>
                <details class="collapse collapse-arrow bg-base-200/40 rounded-box" open={@setup["system"] != ""}>
                  <summary class="collapse-title text-sm py-2 min-h-0">{gettext("System prompt")}</summary>
                  <div class="collapse-content">
                    <textarea name="s[system]" rows="3" class="textarea textarea-bordered w-full text-sm" phx-debounce="400">{@setup["system"]}</textarea>
                  </div>
                </details>
                <p class="text-sm opacity-60 text-center pt-2">{gettext("Write the first message below. The switches beside it say what each reply is made of.")}</p>
              </div>

              <div :if={@chat} class={["grid gap-4", cols(length(@chat.results))]} id="lab-chat-columns">
                <div :for={r <- @chat.results} class="min-w-0 space-y-4" id={"lab-chat-col-#{r.position}"}>
                  <div :if={length(@chat.results) > 1} class="sticky top-0 z-[1] bg-base-100/90 border-b border-base-300 pb-1">
                    <p class="font-mono text-xs font-semibold truncate" title={r.model}>{r.model}</p>
                    <p class="text-xs opacity-60 truncate">{r.endpoint_name} · {money(r.cost)}</p>
                  </div>
                  <p :if={turns(@chat) == []} class="text-sm opacity-60">{gettext("Say something to start.")}</p>
                  <div :for={{turn, i} <- Enum.with_index(turns(@chat))} class="space-y-1">
                    <div class="chat chat-end">
                      <div class="chat-bubble chat-bubble-primary text-sm max-w-[80%]">
                        <div :if={turn_images(turn) != []} class="flex flex-wrap gap-1.5 mb-1.5">
                          <Lab.picture :for={a <- turn_images(turn)} img={a} src={image_url(a, "medium")} href={image_url(a, "large")} max={112} />
                        </div>
                        <audio :for={a <- turn["attachments"] || []} :if={a["kind"] == "audio" and clip_url(a)} controls preload="metadata" src={clip_url(a)} class="w-64 max-w-full block mb-1.5"></audio>
                        <span :for={a <- turn["attachments"] || []} :if={a["kind"] not in ["image", "audio"]} class="inline-flex items-center gap-1 text-xs rounded bg-primary-content/15 px-2 py-0.5 mb-1.5 mr-1">
                          <.icon name={kind_icon(a["kind"])} class="w-3.5 h-3.5" /> {a["name"]}
                        </span>
                        <p :if={turn["text"] not in [nil, ""]} class="whitespace-pre-wrap break-words">{turn["text"]}</p>
                      </div>
                    </div>
                    <% reply = Experiments.reply_to(r, i) %>
                    <% asked = Experiments.turn_outputs(@chat, i) %>
                    <div class="chat chat-start">
                      <div :if={reply && reply_shown?(reply)} class="chat-bubble bg-base-200 text-base-content text-sm max-w-[85%]">
                        <div :if={(reply["images"] || []) != []} class="flex flex-wrap gap-2 mb-1.5">
                          <Lab.picture :for={img <- reply["images"]} :if={image_url(img, "original")} img={img} src={image_url(img, "original")} max={320} />
                        </div>
                        <audio :if={clip_url(reply["audio"])} controls preload="metadata" src={clip_url(reply["audio"])} class="w-72 max-w-full mb-1.5 block"></audio>
                        <p :if={reply["text"] not in [nil, ""]} id={"lab-reply-#{r.position}-#{i}"} class="whitespace-pre-wrap break-words">{String.trim(reply["text"])}</p>
                      </div>
                      <div
                        :if={reply && reply["error"]}
                        class={[
                          "chat-bubble text-sm border flex items-start gap-2 max-w-[85%]",
                          if(reply["skipped"],
                            do: "bg-warning/10 border-warning/40 text-base-content",
                            else: "bg-error/10 border-error/30 text-error"
                          )
                        ]}
                        role="status"
                      >
                        <.icon name={if reply["skipped"], do: "hero-forward", else: "hero-exclamation-triangle"} class="w-4 h-4 shrink-0 mt-0.5" />
                        <span>
                          <span :if={reply["skipped"]} class="font-medium">{gettext("Skipped:")}</span>
                          {reply["error"]}
                        </span>
                      </div>
                      <div :if={!reply && busy?(@chat)} class="chat-bubble bg-base-200"><Lab.answer_skeleton outputs={asked} /></div>
                      <div :if={reply || busy?(@chat)} class="chat-footer text-xs opacity-60 tabular-nums flex flex-wrap items-center gap-1 mt-0.5">
                        <% shown = if reply && reply_shown?(reply), do: came_back(reply), else: asked %>
                        <span class="inline-flex items-center gap-0.5" title={gettext("What the reply is made of")}>
                          <.icon :for={o <- shown} name={output_icon(o)} class="w-3.5 h-3.5" />
                          {Enum.map_join(shown, " + ", &output_label/1)}
                        </span>
                        <span :if={reply && reply["model"] && length(@chat.results) == 1 && !same_model?(reply["model"], r.model)} class="font-mono">· {reply["model"]}</span>
                        <span :if={reply && reply["drawn_by"]}>· {gettext("drawn by %{model}", model: reply["drawn_by"])}</span>
                        <span :if={reply && reply["picture_error"]} class="text-warning">· {gettext("no picture: %{reason}", reason: reply["picture_error"])}</span>
                        <span :if={reply && reply["latency_ms"]}>· {seconds(reply["latency_ms"])}</span>
                        <span :if={reply && reply_shown?(reply)}>· {money(reply["cost"])}</span>
                        <button
                          :if={reply && reply["text"] not in [nil, ""]}
                          type="button"
                          id={"lab-speak-#{r.position}-#{i}"}
                          phx-hook="PhoenixKitAISpeak"
                          data-speak-from={"lab-reply-#{r.position}-#{i}"}
                          class="btn btn-ghost btn-xs btn-square aria-pressed:text-primary"
                          aria-pressed="false"
                          aria-label={gettext("Read aloud (your browser's voice)")}
                          title={gettext("Read aloud (your browser's voice)")}
                        >
                          <.icon name="hero-speaker-wave" class="w-3.5 h-3.5" />
                        </button>
                        <span :if={reply && reply["audio_error"]} class="text-warning">· {gettext("not spoken: %{reason}", reason: reply["audio_error"])}</span>
                      </div>
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <%!-- the message box: what the reply is made of, the message, files --%>
          <div class="shrink-0 border-t border-base-300 bg-base-100 px-4 py-3 space-y-2" id="lab-chat-composer">
            <div class="flex flex-wrap items-center gap-x-3 gap-y-2" id="lab-chat-reply-as">
              <span class="text-xs font-medium opacity-70">{gettext("Reply")}</span>
              <div class="join" role="group" aria-label={gettext("Reply")}>
                <button
                  :for={{mode, label} <- [{"auto", gettext("Auto")}, {"fixed", gettext("Choose")}]}
                  type="button"
                  class={["btn btn-xs join-item", if(@setup["reply"] == mode, do: "btn-primary", else: "btn-outline")]}
                  phx-click="set_reply"
                  phx-value-reply={mode}
                  aria-pressed={to_string(@setup["reply"] == mode)}
                >
                  {label}
                </button>
              </div>
              <div :if={@setup["reply"] == "fixed"} class="join" role="group" aria-label={gettext("Reply with")}>
                <button
                  :for={{out, label, icon} <- reply_formats()}
                  type="button"
                  class={["btn btn-xs join-item gap-1", if(out in @setup["outputs"], do: "btn-primary", else: "btn-outline")]}
                  phx-click="toggle_output"
                  phx-value-output={out}
                  aria-pressed={to_string(out in @setup["outputs"])}
                >
                  <.icon name={if(out in @setup["outputs"], do: "hero-check", else: icon)} class="w-3.5 h-3.5" /> {label}
                </button>
              </div>
              <span class="text-xs opacity-70 basis-full" id="lab-chat-reply-hint">{reply_hint(@setup, @chat)}</span>
            </div>
            <p :for={err <- upload_errors(@uploads.media)} class="text-xs text-error">{Lab.upload_error(err)}</p>
            <div :if={@attachments != [] or @uploads.media.entries != []} class="flex flex-wrap gap-2">
              <div :for={entry <- @uploads.media.entries} class="flex items-center gap-2 text-xs rounded-box border border-base-300 px-2 py-1">
                <progress class="progress progress-primary w-24" value={entry.progress} max="100"></progress>
                <span class="truncate max-w-40">{entry.client_name}</span>
                <span :for={err <- upload_errors(@uploads.media, entry)} class="text-error">{Lab.upload_error(err)}</span>
                <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="cancel_upload" phx-value-ref={entry.ref} aria-label={gettext("Remove")}>×</button>
              </div>
              <div :for={{a, i} <- Enum.with_index(@attachments)} class="flex items-center gap-2 rounded-box border border-base-300 pl-1 pr-1 py-1 bg-base-200/40">
                <img :if={thumb(a)} src={thumb(a)} class="w-10 h-10 rounded object-cover" alt="" />
                <.icon :if={!thumb(a)} name={kind_icon(a["kind"])} class="w-6 h-6 opacity-70 m-2" />
                <span class="text-xs truncate max-w-40">{a["name"]}</span>
                <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="remove_attachment" phx-value-i={i} aria-label={gettext("Remove")}>×</button>
              </div>
            </div>

            <textarea id="lab-chat-message" name="message" rows="2" class="textarea textarea-bordered w-full"
              placeholder={gettext("Your message")} phx-debounce="300">{@message}</textarea>

            <div class="flex flex-wrap items-center gap-2">
              <label class="btn btn-sm btn-ghost gap-1 focus-within:ring-2 focus-within:ring-primary">
                <.icon name="hero-paper-clip" class="w-4 h-4" /> {gettext("Add files")}
                <.live_file_input upload={@uploads.media} class="sr-only" />
              </label>
              <PhoenixKitAI.Web.Components.Dictate.recorder
                id={@recorder_id}
                format={:wav_16k}
                max_seconds={300}
                label={gettext("Record a voice message")}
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
              <p :if={@error} class="text-error text-sm" role="alert">{@error}</p>
              <div class="flex-1"></div>
              <button type="submit" class="btn btn-primary btn-sm" disabled={(@chat == nil and @targets == []) or @storing > 0 or busy?(@chat)}>
                <.icon name="hero-paper-airplane" class="w-4 h-4" /> {gettext("Send")}
              </button>
            </div>
          </div>
        </form>
      </div>
      <Lab.lightbox lightbox={@lightbox} />
    </Lab.lab>
    """
  end

  defp turn_images(turn),
    do: for(a <- turn["attachments"] || [], a["kind"] == "image", image_url(a, "medium"), do: a)

  defp output_icon("image"), do: "hero-photo"
  defp output_icon("audio"), do: "hero-speaker-wave"
  defp output_icon(_), do: "hero-chat-bubble-bottom-center-text"

  defp output_label("image"), do: gettext("Image")
  defp output_label("audio"), do: gettext("Audio")
  defp output_label(_), do: gettext("Text")

  defp came_back(reply) do
    [
      reply["text"] not in [nil, ""] && "text",
      (reply["images"] || []) != [] && "image",
      is_map(reply["audio"]) && "audio"
    ]
    |> Enum.filter(& &1)
  end

  # What the switches mean for the next reply, in words.
  defp reply_hint(%{"reply" => "auto"}, _chat),
    do: gettext("The model answers in words and makes or changes a picture when you ask for one.")

  defp reply_hint(%{"outputs" => outs}, chat) do
    picture =
      cond do
        "image" not in outs ->
          nil

        chat && made_picture?(chat) ->
          gettext("Every reply is a picture: it edits a picture you attach, else its last one.")

        true ->
          gettext(
            "Every reply is a picture: it edits a picture you attach, else draws a new one."
          )
      end

    words = if "image" in outs, do: nil, else: gettext("Replies in words only.")

    [picture, words] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp made_picture?(chat) do
    Enum.any?(chat.results, fn r ->
      Enum.any?(r.output_json["replies"] || [], &((&1["images"] || []) != []))
    end)
  end
end
