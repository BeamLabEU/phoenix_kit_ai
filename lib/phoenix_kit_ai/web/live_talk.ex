defmodule PhoenixKitAI.Web.LiveTalk do
  @moduledoc """
  The live voice call of the Lab's Conversation tab (`live_render/3` from
  `PhoenixKitAI.Web.LabLive`, its own process, so the audio stays out of the
  page): the person talks, xAI's voice agent answers in speech, and both
  sides are transcribed on the page as the call goes.

  The `PhoenixKitAILiveTalk` hook owns the microphone and the speaker: Start
  asks for the microphone inside the click (browsers need the gesture), then
  pushes `start`; once the session is configured (`talk-ready`) it streams
  the microphone as `audio` (24 kHz 16-bit mono PCM, base64, about ten
  pieces a second), plays the agent's `talk-audio` pieces, and stops playing
  on `talk-interrupt` (the person spoke over it).

  The session is `PhoenixKitAI.Realtime.Talk` under the realtime supervisor.
  Each call is kept in the Lab's history, as `"user_uuid"`'s
  conversation (`Experiments.start_live/2`, `record_heard/2`,
  `record_said/2`: the words, not the audio), and the parent page is told
  of it (`{:live_item, uuid}`). `"item_uuid"` shows an earlier call's
  transcript; Start then begins a new one.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.Errors
  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.OpenRouterClient
  alias PhoenixKitAI.Realtime.Talk
  alias PhoenixKitAI.Web.MessageShape

  @default_voices [{"Eve", "eve"}, {"Ara", "ara"}, {"Leo", "leo"}, {"Rex", "rex"}, {"Sal", "sal"}]
  @default_model "grok-voice-latest"
  @bill_every_ms 60_000

  @impl true
  def mount(_params, session, socket) do
    {endpoints, _} = AI.list_endpoints(enabled: true, page: 1, page_size: 100)
    endpoints = Enum.filter(endpoints, &Endpoint.realtime_voice_capable?(&1.provider))
    user = value(session, "user_uuid")
    item = load_item(value(session, "item_uuid"), user)
    input = (item && item.input) || %{}
    endpoint = pick_endpoint(endpoints, item)

    {:ok,
     socket
     |> assign(
       endpoints: endpoints,
       endpoint: endpoint,
       voices: @default_voices,
       setup: %{
         "voice" => input["voice"] || "eve",
         "system" => input["system"] || "",
         "model" => (item && first_model(item)) || @default_model
       },
       status: :idle,
       error: nil,
       talk_pid: nil,
       talk_ref: nil,
       call_started: nil,
       billed_ms: 0,
       user_uuid: user,
       item: item,
       lines: lines_of(item),
       partial: ""
     )
     |> fetch_voices()}
  end

  # ── events ───────────────────────────────────────────────────────────

  @impl true
  def handle_event("change", %{"s" => s}, socket) when is_map(s) do
    socket =
      case s["endpoint_uuid"] do
        uuid when is_binary(uuid) and uuid != "" ->
          if socket.assigns.endpoint && socket.assigns.endpoint.uuid == uuid,
            do: socket,
            else:
              socket
              |> assign(endpoint: Enum.find(socket.assigns.endpoints, &(&1.uuid == uuid)))
              |> fetch_voices()

        _ ->
          socket
      end

    setup = Map.merge(socket.assigns.setup, Map.take(s, ~w(voice system model)))
    {:noreply, assign(socket, setup: setup)}
  end

  def handle_event("start", _params, socket) do
    cond do
      not AI.enabled?() ->
        {:noreply,
         socket |> assign(error: gettext("The AI module is switched off.")) |> stopped()}

      socket.assigns.talk_pid ->
        {:noreply, socket}

      is_nil(socket.assigns.endpoint) ->
        {:noreply, socket |> assign(error: gettext("Pick an xAI endpoint first.")) |> stopped()}

      true ->
        case budget_check(socket) do
          :ok ->
            {:noreply, start_call(socket)}

          {:error, reason} ->
            {:noreply, socket |> assign(error: Errors.message(reason)) |> stopped()}
        end
    end
  end

  def handle_event("audio", %{"data" => data}, socket) when is_binary(data) do
    if pid = socket.assigns.talk_pid, do: Talk.append_audio(pid, data)
    {:noreply, socket}
  end

  def handle_event("stop", _params, socket) do
    if pid = socket.assigns.talk_pid, do: Talk.close(pid)
    {:noreply, socket}
  end

  # The microphone was refused or is missing: nothing was started.
  def handle_event("mic_error", params, socket) do
    message =
      case params["name"] do
        "NotAllowedError" -> gettext("The browser did not allow the microphone.")
        "NotFoundError" -> gettext("No microphone was found.")
        _ -> gettext("The microphone could not be opened.")
      end

    {:noreply, socket |> assign(error: message) |> stopped()}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # ── the session's messages ───────────────────────────────────────────

  @impl true
  def handle_info({:talk, :ready}, socket) do
    Process.send_after(self(), {:bill, socket.assigns.talk_ref}, @bill_every_ms)

    {:noreply,
     socket
     |> assign(status: :live, call_started: System.monotonic_time(:millisecond), billed_ms: 0)
     |> push_event("talk-ready", %{})}
  end

  # Every minute of a call: the minute is written to the journal and the
  # spend caps are asked again; a reached cap ends the call.
  def handle_info({:bill, ref}, %{assigns: %{talk_ref: ref, talk_pid: pid}} = socket)
      when not is_nil(ref) do
    socket = bill(socket)

    case budget_check(socket) do
      :ok ->
        Process.send_after(self(), {:bill, ref}, @bill_every_ms)
        {:noreply, socket}

      {:error, reason} ->
        Talk.close(pid)
        {:noreply, assign(socket, error: Errors.message(reason))}
    end
  end

  def handle_info({:bill, _old_ref}, socket), do: {:noreply, socket}

  def handle_info({:talk, {:audio, data}}, socket),
    do: {:noreply, push_event(socket, "talk-audio", %{data: data})}

  def handle_info({:talk, {:reply_delta, text}}, socket),
    do: {:noreply, assign(socket, partial: socket.assigns.partial <> text)}

  def handle_info({:talk, {:reply_done, text}}, socket) do
    if item = socket.assigns.item, do: Experiments.record_said(item, text)
    {:noreply, socket |> add_line(:agent, text) |> assign(partial: "")}
  end

  def handle_info({:talk, {:heard, text}}, socket) do
    if item = socket.assigns.item, do: Experiments.record_heard(item, text)
    {:noreply, add_line(socket, :you, text)}
  end

  def handle_info({:talk, :speech_started}, socket),
    do: {:noreply, push_event(socket, "talk-interrupt", %{})}

  def handle_info({:talk, :response_done}, socket), do: {:noreply, socket}

  def handle_info({:talk, {:error, message}}, socket),
    do: {:noreply, assign(socket, error: message)}

  def handle_info({:fetch_voices, uuid}, socket) do
    with %Endpoint{uuid: ^uuid} = endpoint <- socket.assigns.endpoint,
         key when is_binary(key) and key != "" <- OpenRouterClient.resolve_api_key(endpoint),
         {:ok, [_ | _] = voices} <- OpenRouterClient.fetch_xai_voices(key) do
      {:noreply, assign(socket, voices: Enum.map(voices, &{&1.name, &1.voice_id}))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{assigns: %{talk_ref: ref}} = socket) do
    socket =
      if reason == :normal, do: socket, else: assign(socket, error: gettext("The call ended."))

    {:noreply, stopped(socket)}
  end

  def handle_info(msg, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.LiveTalk] unhandled handle_info: #{MessageShape.describe(msg)}"
    end)

    {:noreply, socket}
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp start_call(socket) do
    a = socket.assigns
    model = String.trim(a.setup["model"] || "")
    model = if model == "", do: @default_model, else: model

    spec =
      {Talk,
       live_view_pid: self(),
       api_key: OpenRouterClient.resolve_api_key(a.endpoint),
       model: model,
       voice: a.setup["voice"],
       instructions: a.setup["system"],
       realtime_module: Application.get_env(:phoenix_kit_ai, :realtime_module, Xai.Realtime)}

    case DynamicSupervisor.start_child(PhoenixKitAI.Realtime.Supervisor, spec) do
      {:ok, pid} ->
        socket
        |> assign(
          talk_pid: pid,
          talk_ref: Process.monitor(pid),
          status: :connecting,
          error: nil,
          lines: [],
          partial: ""
        )
        |> new_item(model)

      {:error, reason} ->
        Logger.warning(
          "[PhoenixKitAI.Web.LiveTalk] the voice agent did not connect: " <>
            MessageShape.describe(reason)
        )

        socket
        |> assign(error: gettext("Could not connect to xAI's voice agent."))
        |> stopped()
    end
  end

  # Each call is its own conversation in the history.
  defp new_item(socket, model) do
    a = socket.assigns

    case Experiments.start_live(
           %{
             endpoint_uuid: a.endpoint.uuid,
             model: model,
             voice: a.setup["voice"],
             system: a.setup["system"]
           },
           user_uuid: a.user_uuid
         ) do
      {:ok, item} ->
        if socket.parent_pid, do: send(socket.parent_pid, {:live_item, item.uuid})
        assign(socket, item: item)

      _ ->
        assign(socket, item: nil)
    end
  end

  defp stopped(socket) do
    socket
    |> bill()
    |> assign(status: :idle, talk_pid: nil, talk_ref: nil, partial: "", call_started: nil)
    |> push_event("talk-stopped", %{})
  end

  # The call is billed by the minute (xAI's price, `:realtime_price_per_minute`),
  # in one journal row per stretch since the last one, so the spend caps see
  # a call while it lasts. The row has no task (a call is not a task) and is
  # tagged with the conversation's run.
  defp bill(%{assigns: %{call_started: started, endpoint: %Endpoint{} = endpoint}} = socket)
       when is_integer(started) do
    a = socket.assigns
    total = System.monotonic_time(:millisecond) - started
    ms = total - a.billed_ms

    if ms > 0 do
      rate = price_per_minute()
      cost = rate |> Decimal.mult(Decimal.new(ms)) |> Decimal.div(60_000) |> Decimal.round(6)

      AI.log_usage(%{
        endpoint_uuid: endpoint.uuid,
        endpoint_name: endpoint.name,
        model: (a.item && first_model(a.item)) || a.setup["model"] || @default_model,
        request_type: "realtime",
        status: "success",
        latency_ms: ms,
        user_uuid: a.user_uuid,
        cost: cost,
        metadata: %{
          "run" => a.item && "experiment:" <> a.item.uuid,
          "step" => "live",
          "call_seconds" => Float.round(ms / 1000, 1),
          "price_per_minute" => Decimal.to_string(rate),
          "cost_source" => "rate"
        }
      })
    end

    assign(socket, billed_ms: total)
  end

  defp bill(socket), do: socket

  defp budget_check(%{assigns: %{endpoint: %Endpoint{} = endpoint, user_uuid: user}}),
    do: PhoenixKitAI.Budget.check(endpoint, user_uuid: user)

  defp budget_check(_socket), do: :ok

  @doc false
  # Dollars per minute of a live call; xAI's price when this was written.
  def price_per_minute do
    case Application.get_env(:phoenix_kit_ai, :realtime_price_per_minute, "0.08") do
      %Decimal{} = d -> d
      v when is_binary(v) -> Decimal.new(v)
      _ -> Decimal.new("0.08")
    end
  end

  defp add_line(socket, who, text),
    do: assign(socket, lines: socket.assigns.lines ++ [%{who: who, text: text}])

  defp fetch_voices(%{assigns: %{endpoint: %Endpoint{uuid: uuid}}} = socket) do
    if connected?(socket), do: send(self(), {:fetch_voices, uuid})
    socket
  end

  defp fetch_voices(socket), do: socket

  defp value(session, key) do
    case session[key] do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end

  defp load_item(nil, _user), do: nil

  defp load_item(uuid, user) do
    case Experiments.get(uuid) do
      %{kind: "chat", input: %{"live" => true}, user_uuid: owner} = item
      when owner == user or is_nil(owner) ->
        item

      _ ->
        nil
    end
  end

  defp pick_endpoint(endpoints, item) do
    wanted = item && item.results |> List.first() |> then(&(&1 && &1.endpoint_uuid))
    Enum.find(endpoints, &(&1.uuid == wanted)) || List.first(endpoints)
  end

  defp first_model(%{results: [%{model: m} | _]}) when is_binary(m) and m != "", do: m
  defp first_model(_item), do: nil

  # An earlier call's transcript, in the order it was spoken.
  defp lines_of(nil), do: []

  defp lines_of(item) do
    turns = item.input["turns"] || []
    r = List.first(item.results)
    said = fn i -> r && Experiments.reply_to(r, i) end

    greeting = for %{"text" => t} <- [said.(-1)], do: %{who: :agent, text: t}

    greeting ++
      Enum.flat_map(Enum.with_index(turns), fn {turn, i} ->
        [%{who: :you, text: turn["text"] || ""}] ++
          for(%{"text" => t} <- [said.(i)], do: %{who: :agent, text: t})
      end)
  end

  # ── render ───────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-3" id="live-talk">
      <p :if={@endpoints == []} class="text-sm opacity-70" id="live-talk-no-endpoint">
        {gettext("A live call needs an xAI endpoint (xAI's voice agent, Grok voice). Add one on the Endpoints tab.")}
      </p>

      <form :if={@endpoints != []} id="live-talk-setup" phx-change="change" class="grid gap-2 sm:grid-cols-3">
        <label class="flex flex-col gap-1">
          <span class="text-xs">{gettext("Endpoint")}</span>
          <select name="s[endpoint_uuid]" class="select select-sm select-bordered w-full" disabled={@status != :idle}>
            <option :for={e <- @endpoints} value={e.uuid} selected={@endpoint && @endpoint.uuid == e.uuid}>{e.name}</option>
          </select>
        </label>
        <label class="flex flex-col gap-1">
          <span class="text-xs">{gettext("Voice")}</span>
          <select name="s[voice]" class="select select-sm select-bordered w-full" disabled={@status != :idle}>
            <option :for={{label, v} <- @voices} value={v} selected={@setup["voice"] == v}>{label}</option>
          </select>
        </label>
        <label class="flex flex-col gap-1">
          <span class="text-xs">{gettext("Model")}</span>
          <input type="text" name="s[model]" value={@setup["model"]} class="input input-sm input-bordered w-full font-mono" disabled={@status != :idle} phx-debounce="400" />
        </label>
        <label class="flex flex-col gap-1 sm:col-span-3">
          <span class="text-xs">{gettext("System prompt (optional)")}</span>
          <textarea name="s[system]" rows="2" class="textarea textarea-bordered textarea-sm w-full" disabled={@status != :idle} phx-debounce="400"
            placeholder={gettext("Who the agent is and how it talks, e.g. A friendly guide to our photo library. Keep answers short.")}>{@setup["system"]}</textarea>
        </label>
      </form>

      <div
        :if={@endpoints != []}
        id="live-talk-call"
        phx-hook="PhoenixKitAILiveTalk"
        data-label-listening={gettext("Listening…")}
        data-label-speaking={gettext("Speaking…")}
        class="rounded-box border border-base-300 p-3 space-y-3"
      >
        <div class="flex flex-wrap items-center gap-3">
          <button :if={@status == :idle} type="button" class="btn btn-primary btn-sm gap-1" data-talk-start>
            <.icon name="hero-microphone" class="w-4 h-4" /> {gettext("Start the call")}
          </button>
          <button :if={@status != :idle} type="button" class="btn btn-error btn-sm gap-1" data-talk-stop>
            <.icon name="hero-phone-x-mark" class="w-4 h-4" /> {gettext("End the call")}
          </button>
          <span class="text-sm opacity-70" id="live-talk-status">
            <%= case @status do %>
              <% :idle -> %>
                {gettext("Not in a call. Start, allow the microphone, and talk; speak over the agent to interrupt it.")}
              <% :connecting -> %>
                {gettext("Connecting…")}
              <% :live -> %>
                <span class="text-success">●</span> <span data-talk-state>{gettext("Listening…")}</span>
            <% end %>
          </span>
        </div>
        <p :if={@error} class="text-sm text-error" id="live-talk-error">{@error}</p>
        <p class="text-xs opacity-60">
          {gettext("xAI bills a live call by the minute. The words of both sides are kept in the history; the audio is not.")}
        </p>
      </div>

      <div :if={@lines != [] or @partial != ""} class="space-y-2" id="live-talk-transcript">
        <div :for={line <- @lines} class={["flex", line.who == :you && "justify-end"]}>
          <p class={[
            "rounded-box px-3 py-2 text-sm max-w-[85%] whitespace-pre-wrap break-words",
            if(line.who == :you, do: "bg-primary text-primary-content", else: "bg-base-200")
          ]}>{line.text}</p>
        </div>
        <div :if={@partial != ""} class="flex">
          <p class="rounded-box px-3 py-2 text-sm max-w-[85%] bg-base-200 opacity-70 whitespace-pre-wrap break-words">{@partial}</p>
        </div>
      </div>
    </div>
    """
  end
end
