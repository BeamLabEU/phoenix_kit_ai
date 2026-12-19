defmodule PhoenixKitAI.Web.LiveVoice do
  @moduledoc """
  xAI's realtime voice (streaming text to speech), the panel of the Lab's
  Voice tab (`live_render/3`, its own process, so the WebSocket session and
  its audio chunks stay out of the page). Only endpoints whose provider
  declares realtime voice are offered. With `"user_uuid"` in its session
  each line spoken is kept (`Experiments.record_voice_line/4`) in the item
  of `"item_uuid"`, or in a new one, which the parent is told of
  (`{:voice_item, uuid}`).
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.OpenRouterClient
  alias PhoenixKitAI.Realtime.Session
  alias PhoenixKitAI.Web.MessageShape

  # Fallback shown until the live `GET /v1/tts/voices` fetch resolves (or
  # if it fails) — xAI's 5 built-in voices. Any custom/cloned voices on
  # the account only show up once the live fetch succeeds.
  @default_voice_options [
    {"Ara", "ara"},
    {"Eve", "eve"},
    {"Leo", "leo"},
    {"Rex", "rex"},
    {"Sal", "sal"}
  ]

  @impl true
  def mount(_params, session, socket) do
    {endpoints, _} = AI.list_endpoints(enabled: true, page: 1, page_size: 100)
    endpoints = Enum.filter(endpoints, &Endpoint.realtime_voice_capable?(&1.provider))

    socket =
      socket
      |> assign(
        endpoints: endpoints,
        selected_endpoint_uuid: nil,
        selected_endpoint: nil,
        voice_text: "",
        voice_status: :idle,
        voice_error: nil,
        voice_session_pid: nil,
        voice_monitor_ref: nil,
        voice_options: @default_voice_options,
        voice_selected: "eve",
        user_uuid: session_value(session, "user_uuid"),
        item: load_item(session_value(session, "item_uuid"), session_value(session, "user_uuid"))
      )

    {:ok, socket}
  end

  # ── events ───────────────────────────────────────────────────────────

  @impl true
  def handle_event("change", %{"endpoint_uuid" => uuid}, socket) when is_binary(uuid),
    do: {:noreply, select_endpoint(socket, uuid)}

  def handle_event("change", _params, socket), do: {:noreply, socket}

  def handle_event("voice_change", params, socket) do
    socket =
      socket
      |> maybe_update_voice_text(params)
      |> maybe_update_voice_selected(params)

    {:noreply, socket}
  end

  def handle_event("start_voice", _params, socket) do
    if AI.enabled?(),
      do: start_voice(socket),
      else: {:noreply, ai_off(socket)}
  end

  def handle_event("speak_voice", %{"text" => text}, socket) when is_binary(text) do
    {:noreply, socket} = speak_voice(socket, text)
    {:noreply, keep_line(socket, text)}
  end

  # A line of the item spoken again: not added a second time.
  def handle_event("speak_line", %{"i" => i}, socket) do
    with %{} = item <- socket.assigns.item,
         {n, ""} <- Integer.parse(to_string(i)),
         line when is_binary(line) <- Enum.at(item.input["lines"] || [], n) do
      speak_voice(socket, line)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("speak_voice", _params, socket), do: {:noreply, socket}

  def handle_event("stop_voice", _params, socket) do
    if pid = socket.assigns.voice_session_pid, do: Session.close(pid)
    {:noreply, socket}
  end

  defp session_value(session, key) do
    case session[key] do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end

  # The item to add to, when it is a voice item of this person.
  defp load_item(nil, _user), do: nil

  defp load_item(uuid, user) do
    case PhoenixKitAI.Experiments.get(uuid) do
      %{kind: "voice", user_uuid: owner} = item when owner == user or is_nil(owner) -> item
      _ -> nil
    end
  end

  # Only a line actually sent is kept: connected, not blank.
  defp keep_line(%{assigns: %{user_uuid: nil}} = socket, _text), do: socket

  defp keep_line(socket, text) do
    a = socket.assigns

    if a.voice_status == :connected and is_pid(a.voice_session_pid) and String.trim(text) != "",
      do: record_line(socket, text),
      else: socket
  end

  defp record_line(socket, text) do
    a = socket.assigns
    attrs = %{voice: a.voice_selected, endpoint_uuid: a.selected_endpoint_uuid}

    case PhoenixKitAI.Experiments.record_voice_line(a.item, text, attrs, user_uuid: a.user_uuid) do
      {:ok, item} ->
        if is_nil(a.item) and socket.parent_pid,
          do: send(socket.parent_pid, {:voice_item, item.uuid})

        assign(socket, item: item, voice_text: "")

      _ ->
        socket
    end
  end

  defp select_endpoint(socket, uuid) do
    uuid = if uuid == "", do: nil, else: uuid

    if uuid == socket.assigns.selected_endpoint_uuid do
      socket
    else
      endpoint = Enum.find(socket.assigns.endpoints, &(&1.uuid == uuid))

      socket
      |> maybe_close_voice_session()
      |> assign(:selected_endpoint_uuid, endpoint && endpoint.uuid)
      |> assign(:selected_endpoint, endpoint)
      |> assign(:voice_options, @default_voice_options)
      |> assign(:voice_selected, "eve")
      |> maybe_fetch_xai_voices(endpoint)
    end
  end

  defp start_voice(socket) do
    case socket.assigns.selected_endpoint do
      nil ->
        {:noreply, assign(socket, :voice_error, gettext("Please select an endpoint"))}

      endpoint ->
        {:noreply, start_voice_session(socket, endpoint)}
    end
  end

  defp speak_voice(socket, text) do
    cond do
      not AI.enabled?() ->
        {:noreply, ai_off(socket)}

      socket.assigns.voice_status == :connected and socket.assigns.voice_session_pid ->
        Session.send_text(socket.assigns.voice_session_pid, text)
        Session.finish(socket.assigns.voice_session_pid)
        {:noreply, socket}

      true ->
        {:noreply, socket}
    end
  end

  # Off is off: the realtime voice session runs no AI task, so the module
  # switch is checked here (and again by the session on every send). An
  # open session is closed; its `:DOWN` resets the panel to idle.
  defp ai_off(socket) do
    if pid = socket.assigns.voice_session_pid, do: Session.close(pid)
    assign(socket, :voice_error, gettext("The AI module is switched off."))
  end

  defp start_voice_session(socket, endpoint) do
    api_key = OpenRouterClient.resolve_api_key(endpoint)

    # sample_rate is explicit (not left to Xai.Realtime's own default) since
    # the XaiVoiceStream JS hook decodes raw PCM and must agree with it.
    # `:realtime_module` is only set in tests.
    spec = {
      Session,
      live_view_pid: self(),
      api_key: api_key,
      voice: socket.assigns.voice_selected,
      codec: "pcm",
      sample_rate: 24_000,
      realtime_module: Application.get_env(:phoenix_kit_ai, :realtime_module, Xai.Realtime)
    }

    case DynamicSupervisor.start_child(PhoenixKitAI.Realtime.Supervisor, spec) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        socket
        |> assign(:voice_session_pid, pid)
        |> assign(:voice_monitor_ref, ref)
        |> assign(:voice_status, :connected)
        |> assign(:voice_error, nil)

      {:error, reason} ->
        Logger.warning(
          "[PhoenixKitAI.Web.LiveVoice] failed to start xAI realtime voice session: " <>
            MessageShape.describe(reason)
        )

        socket
        |> assign(:voice_status, :error)
        |> assign(:voice_error, gettext("Could not connect to xAI realtime voice"))
    end
  end

  defp maybe_update_voice_text(socket, %{"text" => text}) when is_binary(text),
    do: assign(socket, :voice_text, text)

  defp maybe_update_voice_text(socket, _params), do: socket

  # The voice is fixed for a connection (it is in the WebSocket URL), so
  # it changes only while not connected; the select is disabled meanwhile.
  defp maybe_update_voice_selected(socket, %{"voice" => voice})
       when is_binary(voice) and voice != "",
       do: assign(socket, :voice_selected, voice)

  defp maybe_update_voice_selected(socket, _params), do: socket

  # Switching endpoint mid-stream would otherwise leak the WebSocket.
  defp maybe_close_voice_session(%{assigns: %{voice_session_pid: pid}} = socket)
       when is_pid(pid) do
    Session.close(pid)
    socket
  end

  defp maybe_close_voice_session(socket), do: socket

  # The voice list is fetched outside the event: an HTTP round trip has no
  # business blocking the select's change.
  defp maybe_fetch_xai_voices(socket, %Endpoint{uuid: uuid}) do
    send(self(), {:fetch_xai_voices, uuid})
    socket
  end

  defp maybe_fetch_xai_voices(socket, _endpoint), do: socket

  # ── messages ─────────────────────────────────────────────────────────

  @impl true
  def handle_info({:xai_audio_chunk, chunk}, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.LiveVoice] xai audio chunk received: #{byte_size(chunk)} bytes"
    end)

    {:noreply, push_event(socket, "xai-audio-chunk", %{data: Base.encode64(chunk)})}
  end

  def handle_info({:xai_realtime_event, %{"type" => "error", "message" => message}}, socket) do
    {:noreply, socket |> assign(:voice_status, :error) |> assign(:voice_error, message)}
  end

  # Every other realtime event, by its type only: a "text.done" echo
  # carries the words typed to speak.
  def handle_info({:xai_realtime_event, event}, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.LiveVoice] xai realtime event: #{realtime_event_type(event)}"
    end)

    {:noreply, socket}
  end

  # The message names the endpoint only; the key is resolved here so a
  # credential never sits in the mailbox. A list for an endpoint no longer
  # selected is dropped.
  def handle_info({:fetch_xai_voices, uuid}, socket) do
    with true <- socket.assigns.selected_endpoint_uuid == uuid,
         %Endpoint{} = endpoint <- AI.get_endpoint(uuid),
         api_key when is_binary(api_key) and api_key != "" <-
           OpenRouterClient.resolve_api_key(endpoint),
         {:ok, [_ | _] = voices} <- OpenRouterClient.fetch_xai_voices(api_key) do
      {:noreply, assign(socket, :voice_options, Enum.map(voices, &{&1.name, &1.voice_id}))}
    else
      _ -> {:noreply, socket}
    end
  end

  # The session ended: closed by Disconnect (`:normal`) or on its own.
  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %{assigns: %{voice_monitor_ref: ref, voice_session_pid: pid}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:voice_session_pid, nil)
     |> assign(:voice_monitor_ref, nil)
     |> assign(:voice_status, if(reason == :normal, do: :idle, else: :error))}
  end

  def handle_info(msg, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.LiveVoice] unhandled handle_info: #{MessageShape.describe(msg)}"
    end)

    {:noreply, socket}
  end

  defp realtime_event_type(%{"type" => type}) when is_binary(type), do: inspect(type)
  defp realtime_event_type(event), do: MessageShape.describe(event)

  # ── render ───────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-3" id="live-voice">
      <p :if={@endpoints == []} class="text-sm opacity-70">
        {gettext("Live voice needs an xAI endpoint. Add one on the Endpoints tab.")}
      </p>

      <form :if={@endpoints != []} id="live-voice-endpoint" phx-change="change">
        <.select
          name="endpoint_uuid"
          label={gettext("Endpoint")}
          prompt={gettext("Select an endpoint...")}
          value={@selected_endpoint_uuid}
          options={Enum.map(@endpoints, &{&1.name, &1.uuid})}
        />
      </form>

      <p :if={@voice_error} class="text-sm text-error">{@voice_error}</p>

      <form
        :if={@selected_endpoint}
        id="ai-playground-voice-form"
        phx-change="voice_change"
        phx-submit="speak_voice"
        class="space-y-3"
      >
        <.select
          name="voice"
          label={gettext("Voice")}
          value={@voice_selected}
          options={@voice_options}
          disabled={@voice_status == :connected}
        />

        <.textarea
          name="text"
          value={@voice_text}
          rows="3"
          placeholder={gettext("Type text to speak...")}
          phx-debounce="300"
          disabled={@voice_status != :connected}
        />

        <div class="flex flex-wrap justify-between items-center gap-2">
          <span class="text-sm text-base-content/60">
            <%= case @voice_status do %>
              <% :idle -> %>
                {gettext("Not connected")}
              <% :connecting -> %>
                {gettext("Connecting…")}
              <% :connected -> %>
                <.icon name="hero-signal" class="w-4 h-4 inline text-success" />
                {gettext("Connected")}
              <% :error -> %>
                {gettext("Disconnected")}
            <% end %>
          </span>

          <div class="flex gap-2">
            <.button
              type="button"
              size="sm"
              variant="neutral"
              phx-click="start_voice"
              phx-disable-with={gettext("Connecting…")}
              disabled={@voice_status == :connected}
            >
              {gettext("Connect")}
            </.button>
            <.button
              type="button"
              size="sm"
              variant="ghost"
              phx-click="stop_voice"
              disabled={@voice_status != :connected}
            >
              {gettext("Disconnect")}
            </.button>
            <.button
              type="submit"
              size="sm"
              phx-disable-with={gettext("Speaking…")}
              disabled={@voice_status != :connected || @voice_text == ""}
            >
              <.icon name="hero-speaker-wave" class="w-4 h-4 mr-1" /> {gettext("Speak")}
            </.button>
          </div>
        </div>
      </form>

      <div :if={@item && (@item.input["lines"] || []) != []} class="space-y-1" id="live-voice-lines">
        <p class="text-xs opacity-60">{gettext("Spoken in this session")}</p>
        <div :for={{line, i} <- Enum.with_index(@item.input["lines"] || [])} class="flex items-start gap-2 rounded-box bg-base-200/50 px-2 py-1">
          <p class="text-sm flex-1 whitespace-pre-wrap break-words">{line}</p>
          <button
            type="button"
            class="btn btn-ghost btn-xs"
            phx-click="speak_line"
            phx-value-i={i}
            disabled={@voice_status != :connected}
            title={gettext("Speak it again")}
          >
            <.icon name="hero-speaker-wave" class="w-3.5 h-3.5" />
          </button>
        </div>
      </div>

      <div :if={@selected_endpoint} id="xai-voice-stream" phx-hook="XaiVoiceStream" phx-update="ignore"></div>
    </div>
    """
  end
end
