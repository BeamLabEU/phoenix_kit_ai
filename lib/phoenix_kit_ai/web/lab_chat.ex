defmodule PhoenixKitAI.Web.LabChat do
  @moduledoc """
  AI → Lab, Conversation turn by turn: a conversation with one model
  (comparing models is One-shot's job). Each message (text, files, a
  recording) goes to the model with the conversation so far. Chats made
  when a chat could hold up to four models still show a column each and go
  on with all of them. Kept as a *chat* in the history (`PhoenixKitAI.Experiments`,
  `kind: "chat"`): reopen it and go on, from any device.
  """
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
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Experiments.subscribe()
      AI.subscribe_endpoints()
      Experiments.finish_abandoned()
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
       chat: nil,
       watching: nil,
       targets: default_targets(endpoints),
       setup: blank_setup(),
       message: "",
       attachments: [],
       storing: 0,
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

  defp default_targets([e | _]), do: [%{"endpoint_uuid" => e.uuid, "model" => ""}]
  defp default_targets([]), do: []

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

  # Each reply format switches on and off; one stays on.
  def handle_event("toggle_output", %{"output" => out}, socket)
      when out in ~w(text image audio) do
    outs = socket.assigns.setup["outputs"]

    outs =
      cond do
        out not in outs -> Enum.filter(~w(text image audio), &(&1 in [out | outs]))
        length(outs) > 1 -> List.delete(outs, out)
        true -> outs
      end

    {:noreply, assign(socket, setup: Map.put(socket.assigns.setup, "outputs", outs))}
  end

  def handle_event("toggle_output", _params, socket), do: {:noreply, socket}

  def handle_event("change", params, socket) do
    setup =
      case params["s"] do
        %{} = s ->
          Map.merge(
            socket.assigns.setup,
            Map.take(strings(s), ~w(label system voice_model voice))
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

    turn = %{"text" => String.trim(a.message), "attachments" => a.attachments}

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

      {:error, _} ->
        {:noreply, assign(socket, error: gettext("The message could not be sent."))}
    end
  end

  def handle_event("save_title", %{"label" => label}, socket) when is_binary(label) do
    with %{} = chat <- socket.assigns.chat,
         true <- Lab.may_see?(socket, chat),
         {:ok, chat} <- Experiments.update_meta(chat, %{"label" => label}) do
      {:noreply, socket |> assign(chat: chat) |> Lab.load_history()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("delete", _params, socket) do
    with %{} = chat <- socket.assigns.chat,
         true <- Lab.may_see?(socket, chat),
         :ok <- Experiments.delete(chat) do
      {:noreply,
       socket |> assign(chat: nil) |> Lab.load_history() |> push_patch(to: Lab.path(:chat))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The first message starts the chat with the models and system prompt set.
  defp ensure_chat(%{assigns: %{chat: %{} = chat}}), do: {:ok, chat}

  defp ensure_chat(socket) do
    a = socket.assigns
    # One model per chat (older chats may hold up to four).
    targets = a.targets |> Enum.filter(&(&1["endpoint_uuid"] not in [nil, ""])) |> Enum.take(1)

    if String.trim(a.message) == "" and a.attachments == [] do
      {:error, :empty_input}
    else
      Experiments.start_chat(
        %{
          label: a.setup["label"],
          input: %{
            "system" => String.trim(a.setup["system"] || ""),
            "outputs" => a.setup["outputs"],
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

  def handle_info({:audio_recorded, @recorder, clip}, socket) do
    user = PhoenixKitWeb.Actor.uuid(socket)
    format = to_string(clip[:format] || "wav")
    data = clip[:data]
    name = "Recording #{Calendar.strftime(DateTime.utc_now(), "%H:%M:%S")}.#{format}"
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
      do: {:noreply, assign(socket, endpoints: Lab.enabled_endpoints())}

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

  defp parse_targets(rows, _current) when is_map(rows) do
    rows
    |> Enum.filter(fn {i, row} -> is_map(row) and match?({_, ""}, Integer.parse(i)) end)
    |> Enum.sort_by(fn {i, _} -> i |> Integer.parse() |> elem(0) end)
    |> Enum.map(fn {_, row} ->
      %{"endpoint_uuid" => text(row["endpoint_uuid"]), "model" => String.trim(text(row["model"]))}
    end)
    |> Enum.take(1)
  end

  defp parse_targets(_rows, current), do: current

  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""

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
      "voice_model" => "",
      "voice" => ""
    }

  defp reply_formats do
    [
      {"text", gettext("Text"), "hero-document-text"},
      {"image", gettext("Image"), "hero-photo"},
      {"audio", gettext("Audio"), "hero-speaker-wave"}
    ]
  end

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
      tab={:chat}
      history={@history}
      history_q={@history_q}
      history_starred={@history_starred}
      history_all={@history_all}
      current_uuid={@chat && @chat.uuid}
    >
      <Lab.conversation_modes live={false} />
      <%!-- an open chat --%>
      <div :if={@chat} class="card bg-base-100 border border-base-300" id="lab-chat">
        <div class="card-body p-4 gap-3">
          <div class="flex flex-wrap items-center gap-2">
            <form phx-submit="save_title" phx-change="save_title" class="flex-1 min-w-48">
              <input
                type="text"
                name="label"
                value={@chat.label}
                maxlength="200"
                placeholder={gettext("Title (optional)")}
                aria-label={gettext("Title")}
                class="input input-ghost text-lg font-semibold w-full px-1"
                phx-debounce="600"
              />
            </form>
            <span class="text-xs opacity-60">
              {gettext("Total")} {money(Enum.reduce(@chat.results, Decimal.new(0), &Decimal.add(&2, &1.cost || Decimal.new(0))))}
            </span>
            <button type="button" class="btn btn-ghost btn-xs" phx-click="star" phx-value-uuid={@chat.uuid} aria-label={gettext("Star")}>
              <.icon name={if @chat.starred, do: "hero-star-solid", else: "hero-star"} class={if @chat.starred, do: "w-4 h-4 text-warning", else: "w-4 h-4"} />
            </button>
            <button type="button" class="btn btn-ghost btn-xs text-error" phx-click="delete" aria-label={gettext("Delete")}
              data-confirm={gettext("Delete this chat? Its files stay in the library.")}>
              <.icon name="hero-trash" class="w-4 h-4" />
            </button>
          </div>
          <details :if={@chat.input["system"] not in [nil, ""]} class="text-xs">
            <summary class="cursor-pointer opacity-70">{gettext("System prompt")}</summary>
            <p class="whitespace-pre-wrap mt-1 opacity-80">{@chat.input["system"]}</p>
          </details>

          <div class={["grid gap-3", cols(length(@chat.results))]} id="lab-chat-columns">
            <div :for={r <- @chat.results} class="rounded-box border border-base-300 flex flex-col min-w-0" id={"lab-chat-col-#{r.position}"}>
              <div class="px-3 py-2 border-b border-base-300 bg-base-200/40">
                <p class="font-mono text-xs font-semibold truncate" title={r.model}>{r.model}</p>
                <p class="text-xs opacity-60 truncate">{r.endpoint_name} · {money(r.cost)}</p>
              </div>
              <div class="max-h-[60vh] overflow-y-auto flex-1 flex flex-col-reverse">
              <div class="p-3 space-y-3">
                <p :if={turns(@chat) == []} class="text-sm opacity-60">{gettext("Say something to start.")}</p>
                <div :for={{turn, i} <- Enum.with_index(turns(@chat))} class="space-y-2">
                  <div class="chat chat-end">
                    <div class="chat-bubble chat-bubble-primary text-sm">
                      <p class="whitespace-pre-wrap break-words">{turn["text"]}</p>
                      <span :for={a <- turn["attachments"] || []} class="flex items-center gap-1 text-xs opacity-80 mt-1">
                        <.icon name={kind_icon(a["kind"])} class="w-3.5 h-3.5" /> {a["name"]}
                      </span>
                    </div>
                  </div>
                  <% reply = Experiments.reply_to(r, i) %>
                  <div class="chat chat-start">
                    <div :if={reply && reply_shown?(reply)} class="chat-bubble text-sm">
                      <div :if={(reply["images"] || []) != []} class="flex flex-wrap gap-2 mb-1">
                        <a :for={img <- reply["images"]} :if={image_url(img, "original")} href={image_url(img, "original")} target="_blank" rel="noopener">
                          <img src={image_url(img, "original")} alt={img["name"]} class="max-h-64 max-w-full rounded" />
                        </a>
                      </div>
                      <audio :if={clip_url(reply["audio"])} controls preload="none" src={clip_url(reply["audio"])} class="w-56 max-w-full mb-1 block"></audio>
                      <p :if={reply["text"] not in [nil, ""]} class="whitespace-pre-wrap break-words">{String.trim(reply["text"])}</p>
                    </div>
                    <div :if={reply && reply["error"]} class={["chat-bubble text-sm", if(reply["skipped"], do: "chat-bubble-warning", else: "chat-bubble-error")]}>
                      {reply["error"]}
                    </div>
                    <div :if={!reply && busy?(@chat)} class="chat-bubble"><span class="loading loading-dots loading-sm"></span></div>
                    <div :if={reply && reply_shown?(reply)} class="chat-footer text-xs opacity-50">
                      {seconds(reply["latency_ms"])} · {money(reply["cost"])}
                      <span :if={reply["audio_error"]} class="text-warning">· {gettext("not spoken: %{reason}", reason: reply["audio_error"])}</span>
                    </div>
                  </div>
                </div>
              </div>
              </div>
            </div>
          </div>
        </div>
      </div>

      <%!-- the message box; before the first message also the models and system prompt --%>
      <div class="card bg-base-100 border border-base-300">
        <form id="lab-chat-form" class="card-body p-4 gap-3" phx-change="change" phx-submit="send">
          <div :if={!@chat} class="space-y-3">
            <input
              type="text"
              name="s[label]"
              value={@setup["label"]}
              maxlength="200"
              placeholder={gettext("Title (optional)")}
              aria-label={gettext("Title")}
              class="input input-ghost text-lg font-semibold w-full px-1"
              phx-debounce="400"
            />
            <details class="collapse collapse-arrow bg-base-200/40 rounded-box" open={@setup["system"] != ""}>
              <summary class="collapse-title text-sm py-2 min-h-0">{gettext("System prompt")}</summary>
              <div class="collapse-content">
                <textarea name="s[system]" rows="3" class="textarea textarea-bordered w-full text-sm" phx-debounce="400">{@setup["system"]}</textarea>
              </div>
            </details>
            <div class="space-y-2" id="lab-chat-reply-as">
              <div class="flex flex-wrap items-center gap-2">
                <span class="text-sm font-medium">{gettext("Reply with")}</span>
                <div class="flex flex-wrap gap-1" role="group" aria-label={gettext("Reply with")}>
                  <button
                    :for={{out, label, icon} <- reply_formats()}
                    type="button"
                    class={["btn btn-sm gap-1", if(out in @setup["outputs"], do: "btn-primary", else: "btn-outline")]}
                    phx-click="toggle_output"
                    phx-value-output={out}
                    aria-pressed={to_string(out in @setup["outputs"])}
                  >
                    <.icon name={if(out in @setup["outputs"], do: "hero-check", else: icon)} class="w-4 h-4" /> {label}
                  </button>
                </div>
                <span class="text-xs opacity-60">{gettext("Switch on any mix.")}</span>
              </div>
              <p :if={"image" in @setup["outputs"]} class="text-xs opacity-70">
                {gettext("Pick an image model (e.g. google/gemini-2.5-flash-image). Pictures attached to a message are what it edits; the conversation so far goes with it as text.")}
              </p>
              <Lab.speech_fields
                :if={"audio" in @setup["outputs"]}
                prefix="s"
                form={@setup}
                endpoint={Enum.find(@endpoints, &(&1.uuid == (List.first(@targets) || %{})["endpoint_uuid"]))}
                model_label={gettext("Speaking model (reads each answer aloud)")}
              />
            </div>
            <div class="space-y-2" id="lab-chat-model">
              <Lab.models_head title={gettext("Model")} />
              <p :if={@endpoints == []} class="text-sm text-warning">{gettext("No endpoint is set up yet: add one with New endpoint.")}</p>
              <Lab.model_lists endpoints={@endpoints} />
              <Lab.model_row :for={t <- Enum.take(@targets, 1)} name="t[0]" target={t} endpoints={@endpoints} />
              <p class="text-xs opacity-60">{gettext("One model per chat. To compare models on the same message, use One-shot.")}</p>
            </div>
          </div>

          <div class="relative">
            <textarea id="lab-chat-message" name="message" rows="3" class="textarea textarea-bordered w-full"
              placeholder={gettext("Your message")} phx-debounce="300">{@message}</textarea>

          </div>

          <div class="flex flex-wrap items-center gap-2">
            <label class="btn btn-sm btn-outline focus-within:ring-2 focus-within:ring-primary">
              <.icon name="hero-arrow-up-tray" class="w-4 h-4" /> {gettext("Add files")}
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
            <div class="flex-1"></div>
            <button type="submit" class="btn btn-primary" disabled={(@chat == nil and @targets == []) or @storing > 0 or busy?(@chat)}>
              <.icon name="hero-paper-airplane" class="w-4 h-4" /> {gettext("Send")}
            </button>
          </div>
          <div :for={entry <- @uploads.media.entries} class="flex items-center gap-2 text-xs">
            <progress class="progress progress-primary w-32" value={entry.progress} max="100"></progress>
            <span class="truncate">{entry.client_name}</span>
            <button type="button" class="btn btn-ghost btn-xs" phx-click="cancel_upload" phx-value-ref={entry.ref}>×</button>
          </div>
          <div :if={@attachments != []} class="flex flex-wrap gap-2">
            <div :for={{a, i} <- Enum.with_index(@attachments)} class="flex items-center gap-2 rounded-box border border-base-300 pl-1 pr-2 py-1 bg-base-200/40">
              <img :if={thumb(a)} src={thumb(a)} class="w-10 h-10 rounded object-cover" alt="" />
              <.icon :if={!thumb(a)} name={kind_icon(a["kind"])} class="w-6 h-6 opacity-70 m-2" />
              <span class="text-xs truncate max-w-40">{a["name"]}</span>
              <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="remove_attachment" phx-value-i={i} aria-label={gettext("Remove")}>×</button>
            </div>
          </div>
          <p :if={@error} class="text-error text-sm" role="alert">{@error}</p>
        </form>
      </div>
    </Lab.lab>
    """
  end
end
