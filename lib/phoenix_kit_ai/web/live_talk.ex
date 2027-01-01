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
  `record_said/2`), with the audio of both sides: the microphone is kept
  from a little before the agent heard speech start until it stopped, one
  clip per message, and the agent's speech one clip per answer
  (`Experiments.store_clip/3`, stored off this process; the clip is put on
  the message or answer here, so every write to the conversation is made
  by this one process). The parent page is told of the conversation
  (`{:live_item, uuid}`). `"item_uuid"` shows an earlier call; Start then
  begins a new one.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Modules.Storage.URLSigner
  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.Errors
  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Money
  alias PhoenixKitAI.OpenRouterClient
  alias PhoenixKitAI.Realtime.Talk
  alias PhoenixKitAI.Web.MessageShape

  @default_voices [{"Eve", "eve"}, {"Ara", "ara"}, {"Leo", "leo"}, {"Rex", "rex"}, {"Sal", "sal"}]
  @default_model "grok-voice-latest"
  # The journal and the caps are checked this often during a call: a call
  # can run at most this long past a reached cap.
  @bill_every_ms 15_000
  # A live call is the Lab's, like its other calls.
  @task "ai.playground"
  # 24 kHz 16-bit mono: bytes a second.
  @bytes_per_second 48_000
  # Kept from before the agent heard speech start (its detection lags).
  @pre_roll 14_400

  @impl true
  def mount(_params, session, socket) do
    put_locale(PhoenixKitWeb.Gettext, value(session, "core_locale"))
    put_locale(PhoenixKitAI.Gettext, value(session, "locale"))
    {endpoints, _} = AI.list_endpoints(enabled: true, page: 1, page_size: 100)
    endpoints = Enum.filter(endpoints, &Endpoint.realtime_voice_capable?(&1.provider))
    user = value(session, "user_uuid")
    item = load_item(value(session, "item_uuid"))
    input = (item && item.input) || %{}
    endpoint = pick_endpoint(endpoints, item)

    {:ok,
     socket
     |> PhoenixKitAI.Web.Access.assign_session(session)
     |> assign(
       endpoints: endpoints,
       endpoint: endpoint,
       voices: @default_voices,
       setup: %{
         "voice" => input["voice"] || "eve",
         "system" => input["system"] || "",
         "model" => (item && first_model(item)) || @default_model,
         "label" => (item && item.label) || ""
       },
       status: :idle,
       error: nil,
       talk_pid: nil,
       talk_ref: nil,
       call_started: nil,
       billed_ms: 0,
       user_uuid: user,
       item: item,
       # Another person's call, opened by a reader of everyone's history:
       # shown, never renamed or continued.
       read_only: read_only?(item, session),
       partial: "",
       mic: <<>>,
       mic_start: nil,
       mic_segments: [],
       agent_pcm: [],
       said_turn: nil,
       storing: %{}
     )
     |> fetch_voices()}
  end

  # Core's `on_mount` sets the page's language in the page's process only; a nested
  # view gets it from its parent, or its texts turn English once it connects.
  defp put_locale(backend, locale) when is_binary(locale), do: Gettext.put_locale(backend, locale)
  defp put_locale(_backend, _none), do: :ok

  # ── events ───────────────────────────────────────────────────────────

  @impl true
  def handle_event("change", %{"s" => s}, socket) when is_map(s) do
    socket =
      case s["endpoint_uuid"] do
        # A running call stays with the endpoint it is billed to.
        uuid when is_binary(uuid) and uuid != "" and is_nil(socket.assigns.talk_pid) ->
          if socket.assigns.endpoint && socket.assigns.endpoint.uuid == uuid,
            do: socket,
            else:
              socket
              |> assign(endpoint: Enum.find(socket.assigns.endpoints, &(&1.uuid == uuid)))
              |> fetch_voices()

        _ ->
          socket
      end

    setup = Map.merge(socket.assigns.setup, Map.take(s, ~w(voice system model label)))
    {:noreply, socket |> assign(setup: setup) |> save_label(s["label"])}
  end

  def handle_event("start", _params, socket) do
    cond do
      not AI.enabled?() ->
        {:noreply,
         socket |> assign(error: gettext("The AI module is switched off.")) |> stopped()}

      socket.assigns.talk_pid ->
        {:noreply, socket}

      not may_write?(socket) ->
        {:noreply,
         socket
         |> assign(error: gettext("Only the person who started this chat can continue it."))
         |> stopped()}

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
    {:noreply, keep_mic(socket, data)}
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
  # The session can be updated again mid-call: the call and its bill go on.
  def handle_info({:talk, :ready}, %{assigns: %{call_started: started}} = socket)
      when is_integer(started),
      do: {:noreply, socket}

  def handle_info({:talk, :ready}, socket) do
    Process.send_after(self(), {:bill, socket.assigns.talk_ref}, @bill_every_ms)

    {:noreply,
     socket
     |> assign(status: :live, call_started: System.monotonic_time(:millisecond), billed_ms: 0)
     |> push_event("talk-ready", %{})}
  end

  # Every 15 seconds of a call: the stretch is written to the journal and
  # the spend caps are asked again; a reached cap ends the call.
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

  def handle_info({:talk, {:audio, data}}, socket) do
    socket =
      case Base.decode64(data) do
        {:ok, pcm} -> assign(socket, agent_pcm: [socket.assigns.agent_pcm, pcm])
        :error -> socket
      end

    {:noreply, push_event(socket, "talk-audio", %{data: data})}
  end

  def handle_info({:talk, {:reply_delta, text}}, socket),
    do: {:noreply, assign(socket, partial: socket.assigns.partial <> text)}

  def handle_info({:talk, {:reply_done, text}}, socket) do
    socket =
      with %{} = item <- socket.assigns.item,
           {:ok, item} <- Experiments.record_said(item, text) do
        assign(socket, item: item, said_turn: last_turn(item))
      else
        _ -> socket
      end

    {:noreply, assign(socket, partial: "")}
  end

  # Speech without words: its stretch of the microphone is dropped, or every
  # later message would get the clip of the one before it.
  def handle_info({:talk, {:heard, ""}}, socket),
    do: {:noreply, assign(socket, mic_segments: Enum.drop(socket.assigns.mic_segments, 1))}

  def handle_info({:talk, {:heard, text}}, socket) do
    {clip, socket} = take_mic_segment(socket)

    socket =
      with %{} = item <- socket.assigns.item,
           {:ok, item} <- Experiments.record_heard(item, text) do
        socket
        |> assign(item: item)
        |> store(clip, {:turn, last_turn(item)}, "you")
      else
        _ -> socket
      end

    {:noreply, socket}
  end

  # The person started speaking: their clip starts here (with a little
  # before), and the agent's speech stops playing.
  def handle_info({:talk, :speech_started}, socket) do
    start = max(byte_size(socket.assigns.mic) - @pre_roll, 0)

    {:noreply,
     socket
     |> assign(mic_start: start - rem(start, 2))
     |> push_event("talk-interrupt", %{})}
  end

  def handle_info({:talk, :speech_stopped}, socket) do
    a = socket.assigns

    case a.mic_start do
      start when is_integer(start) ->
        segment = binary_part(a.mic, start, byte_size(a.mic) - start)
        {:noreply, assign(socket, mic_segments: a.mic_segments ++ [segment], mic_start: nil)}

      _ ->
        {:noreply, socket}
    end
  end

  # An answer is over (or was cut off): its speech is kept as one clip.
  def handle_info({:talk, :response_done}, socket) do
    a = socket.assigns
    pcm = IO.iodata_to_binary(a.agent_pcm)
    turn = a.said_turn || (a.item && last_turn(a.item))

    socket =
      socket
      |> assign(agent_pcm: [], said_turn: nil)
      |> store(if(pcm != "", do: pcm), {:reply, turn}, "agent")

    {:noreply, socket}
  end

  # A clip was stored: it goes on its message or answer.
  def handle_info({ref, result}, %{assigns: %{storing: storing}} = socket)
      when is_reference(ref) and is_map_key(storing, ref) do
    Process.demonitor(ref, [:flush])
    {where, storing} = Map.pop(storing, ref)
    socket = assign(socket, storing: storing)

    socket =
      with {:ok, clip} <- result,
           %{} = item <- socket.assigns.item,
           {:ok, item} <- put_clip(item, where, clip) do
        assign(socket, item: item)
      else
        other ->
          Logger.warning(
            "[PhoenixKitAI.Web.LiveTalk] a clip was not kept: " <> MessageShape.describe(other)
          )

          socket
      end

    {:noreply, socket}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{assigns: %{storing: storing}} = socket)
      when is_map_key(storing, ref) do
    Logger.warning("[PhoenixKitAI.Web.LiveTalk] storing a clip crashed")
    {:noreply, assign(socket, storing: Map.delete(storing, ref))}
  end

  def handle_info({:talk, {:error, message}}, socket),
    do: {:noreply, assign(socket, error: message)}

  def handle_info({:fetch_voices, uuid}, socket) do
    with %Endpoint{uuid: ^uuid} = endpoint <- socket.assigns.endpoint,
         key when is_binary(key) and key != "" <- OpenRouterClient.resolve_api_key(endpoint),
         {:ok, [_ | _] = voices} <-
           OpenRouterClient.fetch_xai_voices(key, PhoenixKitAI.own_base_url(endpoint)) do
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
          partial: "",
          mic: <<>>,
          mic_start: nil,
          mic_segments: [],
          agent_pcm: [],
          said_turn: nil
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

    {:ok, item} =
      Experiments.start_live(
        %{
          endpoint_uuid: a.endpoint.uuid,
          model: model,
          voice: a.setup["voice"],
          system: a.setup["system"],
          label: blank_nil(a.setup["label"])
        },
        user_uuid: a.user_uuid
      )

    if socket.parent_pid, do: send(socket.parent_pid, {:live_item, item.uuid})
    socket = assign(socket, item: item)
    billing = billing(socket.assigns)
    Talk.on_orphan(a.talk_pid, fn ms -> bill_stretch(billing, ms) end)
    socket
  end

  defp stopped(socket) do
    socket
    |> bill()
    |> assign(status: :idle, talk_pid: nil, talk_ref: nil, partial: "", call_started: nil)
    |> push_event("talk-stopped", %{})
  end

  # The call is priced by the minute (xAI's price, `:realtime_price_per_minute`),
  # in one journal row per 15-second stretch since the last one, so the spend caps see
  # a call while it lasts. The row has no task (a call is not a task) and is
  # tagged with the conversation's run.
  defp live_run(nil), do: nil
  defp live_run(item), do: "experiment:" <> item.uuid

  defp live_model(a), do: (a.item && first_model(a.item)) || a.setup["model"] || @default_model

  defp bill(%{assigns: %{call_started: started, endpoint: %Endpoint{}}} = socket)
       when is_integer(started) do
    a = socket.assigns
    total = System.monotonic_time(:millisecond) - started
    ms = total - a.billed_ms

    bill_stretch(billing(a), ms)
    if a.talk_pid, do: Talk.billed(a.talk_pid, started + total)

    socket = assign(socket, billed_ms: total)

    case a.item && Experiments.get(a.item.uuid) do
      %{} = item -> assign(socket, item: item)
      _ -> socket
    end
  end

  defp bill(socket), do: socket

  # What a stretch's row says, apart from its length: also handed to the
  # session, which bills the last stretch when the page is gone.
  defp billing(a) do
    %{
      endpoint_uuid: a.endpoint.uuid,
      endpoint_name: a.endpoint.name,
      model: live_model(a),
      user_uuid: a.user_uuid,
      item: a.item
    }
  end

  defp bill_stretch(_billing, ms) when ms <= 0, do: :ok

  defp bill_stretch(%{item: item} = billing, ms) do
    rate = price_per_minute()
    cost = rate |> Decimal.mult(Decimal.new(ms)) |> Decimal.div(60_000) |> Decimal.round(6)

    billing
    |> Map.delete(:item)
    |> Map.merge(%{
      request_type: "realtime",
      status: "success",
      latency_ms: ms,
      cost: cost,
      metadata: %{
        "task" => @task,
        "run" => live_run(item),
        "step" => "live",
        "call_seconds" => Float.round(ms / 1000, 1),
        "price_per_minute" => Decimal.to_string(rate),
        "cost_source" => "rate"
      }
    })
    |> AI.log_usage()

    if item, do: Experiments.add_live_cost(item, cost)
    :ok
  end

  # Everything a call that spends is held to: the Lab's task (its blocks and
  # per-person limits, which the call's minutes count toward), the spend
  # caps and the host's call policy.
  defp budget_check(%{assigns: %{endpoint: %Endpoint{} = endpoint, user_uuid: user} = a}) do
    AI.check_spend(endpoint,
      user_uuid: user,
      task: @task,
      run: a.item && "experiment:" <> a.item.uuid,
      step: "live",
      model: a.setup["model"]
    )
  end

  defp budget_check(_socket), do: :ok

  @default_price_per_minute Decimal.new("0.08")

  @doc false
  # Dollars per minute of a live call; xAI's price when this was written.
  # Read through `Money.to_decimal/1`: a value that is not a positive dollar
  # amount (a typo in the config) reads as the default, with a warning once
  # per node — `Decimal.new/1` would raise on it, and this read happens inside
  # the call's billing stretch, every fifteen seconds, in the page's process.
  def price_per_minute do
    value = Application.get_env(:phoenix_kit_ai, :realtime_price_per_minute, "0.08")

    case Money.to_decimal(value) do
      {:ok, rate} ->
        if Decimal.negative?(rate) do
          warn_bad_price()
          @default_price_per_minute
        else
          rate
        end

      :error ->
        warn_bad_price()
        @default_price_per_minute
    end
  end

  # Once per node, as the budget's warning for an unparsable cap (the value
  # itself is not logged); without the module's supervisor tree there is no
  # flags table and the warning is simply skipped.
  defp warn_bad_price do
    table = PhoenixKitAI.RequestCache.flags_table()
    key = {__MODULE__, :bad_price_per_minute}

    if :ets.whereis(table) != :undefined and :ets.lookup(table, key) == [] do
      :ets.insert(table, {key, true})

      Logger.warning(
        "[PhoenixKitAI] :realtime_price_per_minute is set but is not a positive dollar " <>
          "amount: live calls are billed at the default " <>
          "#{Decimal.to_string(@default_price_per_minute)} per minute until it is fixed"
      )
    end

    :ok
  end

  # The microphone as it came, kept while it may become a message's clip:
  # all of it from the start of speech, else the last second or so.
  defp keep_mic(socket, data) do
    case Base.decode64(data) do
      {:ok, pcm} ->
        mic = socket.assigns.mic <> pcm

        if is_nil(socket.assigns.mic_start) and byte_size(mic) > 3 * @bytes_per_second do
          keep = @bytes_per_second
          assign(socket, mic: binary_part(mic, byte_size(mic) - keep, keep))
        else
          assign(socket, mic: mic)
        end

      :error ->
        socket
    end
  end

  # What the person said, for the message just heard: the oldest finished
  # stretch of speech, else what has come since speech started.
  defp take_mic_segment(%{assigns: %{mic_segments: [segment | rest]}} = socket),
    do: {segment, assign(socket, mic_segments: rest)}

  defp take_mic_segment(%{assigns: %{mic_start: start, mic: mic}} = socket)
       when is_integer(start) do
    {binary_part(mic, start, byte_size(mic) - start), assign(socket, mic_start: nil)}
  end

  defp take_mic_segment(socket), do: {nil, socket}

  defp store(socket, nil, _where, _who), do: socket
  defp store(socket, _pcm, {_, nil}, _who), do: socket

  defp store(%{assigns: %{item: %{uuid: uuid}}} = socket, pcm, where, who) do
    user = socket.assigns.user_uuid
    name = "live-#{String.slice(uuid, -6, 6)}-#{who}-#{System.unique_integer([:positive])}.wav"

    task =
      Task.Supervisor.async_nolink(PhoenixKit.TaskSupervisor, fn ->
        Experiments.store_clip(pcm, name, user)
      end)

    assign(socket, storing: Map.put(socket.assigns.storing, task.ref, where))
  end

  defp store(socket, _pcm, _where, _who), do: socket

  defp put_clip(item, {:turn, i}, clip), do: Experiments.put_turn_audio(item, i, clip)
  defp put_clip(item, {:reply, i}, clip), do: Experiments.put_reply_audio(item, i, clip)

  defp last_turn(item), do: length(item.input["turns"] || []) - 1

  defp read_only?(nil, _session), do: false
  defp read_only?(_item, session), do: session["may_change"] != true

  # Writing to the call shown: a new one, or one's own, always; another
  # person's only for someone the parent page let change it (`read_only`)
  # who may still manage AI now, in the session's scope as it is now
  # (`Access.session_may_manage?/1`): a right taken away while the page is
  # open stops the next write.
  defp may_write?(%{assigns: %{read_only: true}}), do: false
  defp may_write?(%{assigns: %{item: nil}}), do: true

  defp may_write?(%{assigns: %{item: %{user_uuid: owner}, user_uuid: owner}})
       when is_binary(owner),
       do: true

  defp may_write?(socket), do: PhoenixKitAI.Web.Access.session_may_manage?(socket)

  defp save_label(%{assigns: %{item: %{} = item}} = socket, label) when is_binary(label) do
    if may_write?(socket), do: put_label(socket, item, label), else: socket
  end

  defp save_label(socket, _label), do: socket

  defp put_label(socket, item, label) do
    case Experiments.update_meta(item, %{"label" => String.trim(label)}) do
      {:ok, item} -> assign(socket, item: item)
      _ -> socket
    end
  end

  defp blank_nil(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
  defp blank_nil(_), do: nil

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

  defp load_item(nil), do: nil

  # Who may see it was decided by the page that renders this one
  # (`Lab.visible/2`; the session is signed): its owner, an Owner, or a
  # holder of `ai.view_usage`.
  defp load_item(uuid) do
    case Experiments.get(uuid) do
      %{kind: "chat", input: %{"live" => true}} = item -> item
      _ -> nil
    end
  end

  defp pick_endpoint(endpoints, item) do
    wanted = item && item.results |> List.first() |> then(&(&1 && &1.endpoint_uuid))
    Enum.find(endpoints, &(&1.uuid == wanted)) || List.first(endpoints)
  end

  defp first_model(%{results: [%{model: m} | _]}) when is_binary(m) and m != "", do: m
  defp first_model(_item), do: nil

  # The call so far, in the order it was spoken: each line with its words
  # and the clips kept of it.
  defp agent_line(reply) do
    %{
      who: :agent,
      text: reply["text"] || "",
      clips: Enum.reject([reply["audio"] | reply["more_audio"] || []], &is_nil/1)
    }
  end

  defp you_line(turn) do
    %{
      who: :you,
      text: turn["text"] || "",
      clips: for(%{"kind" => "audio"} = a <- turn["attachments"] || [], do: a)
    }
  end

  defp lines_of(nil), do: []

  defp lines_of(item) do
    turns = item.input["turns"] || []
    r = List.first(item.results)
    said = fn i -> r && Experiments.reply_to(r, i) end
    greeting = for %{} = reply <- [said.(-1)], do: agent_line(reply)

    greeting ++
      Enum.flat_map(Enum.with_index(turns), fn {turn, i} ->
        [you_line(turn) | for(%{} = reply <- [said.(i)], do: agent_line(reply))]
      end)
  end

  defp clip_url(%{"file_uuid" => uuid}) when is_binary(uuid) do
    URLSigner.signed_url(uuid, "original")
  rescue
    _ -> nil
  end

  defp clip_url(_clip), do: nil

  defp total(%{results: [%{cost: %Decimal{} = c} | _]}), do: money(c)
  defp total(_item), do: nil

  defp money(%Decimal{} = d) do
    rounded = Decimal.round(d, 5)

    if Decimal.eq?(rounded, 0) and Decimal.gt?(d, 0),
      do: "< $0.00001",
      else: "$" <> (rounded |> Decimal.normalize() |> Decimal.to_string(:normal))
  end

  # ── render ───────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :lines, lines_of(assigns.item))

    ~H"""
    <form
      id="live-talk"
      phx-change="change"
      class="card bg-base-100 border border-base-300 flex flex-col overflow-hidden h-[75vh] xl:h-[calc(100vh-14.75rem)] min-h-[28rem]"
    >
      <%!-- header: the title, who answers, the total --%>
      <div class="shrink-0 flex flex-wrap items-center gap-x-3 gap-y-1 px-4 py-2 border-b border-base-300" id="live-talk-head">
        <input
          type="text"
          name="s[label]"
          value={@setup["label"]}
          maxlength="200"
          placeholder={if @item, do: gettext("Untitled call"), else: gettext("New call: title (optional)")}
          aria-label={gettext("Title")}
          class="input input-ghost input-sm text-base font-semibold flex-1 min-w-48 px-1"
          phx-debounce="600"
        />
        <label :if={@endpoints != []} class="select select-xs max-w-40">
          <select name="s[endpoint_uuid]" disabled={@status != :idle} aria-label={gettext("Endpoint")}>
            <option :for={e <- @endpoints} value={e.uuid} selected={@endpoint && @endpoint.uuid == e.uuid}>{e.name}</option>
          </select>
        </label>
        <label :if={@endpoints != []} class="select select-xs max-w-32">
          <select name="s[voice]" disabled={@status != :idle} aria-label={gettext("Voice")} title={gettext("Voice")}>
            <option :for={{label, v} <- @voices} value={v} selected={@setup["voice"] == v}>{label}</option>
          </select>
        </label>
        <input
          :if={@endpoints != []}
          type="text"
          name="s[model]"
          value={@setup["model"]}
          class="input input-xs input-bordered font-mono w-40"
          disabled={@status != :idle}
          phx-debounce="400"
          aria-label={gettext("Model")}
          title={gettext("Model")}
        />
        <span :if={total(@item)} class="text-xs opacity-60 tabular-nums" title={gettext("Total")}>{total(@item)}</span>
        <div :if={@item && @item.input["system"] not in [nil, ""]} class="dropdown dropdown-end">
          <button type="button" tabindex="0" class="btn btn-ghost btn-xs gap-1" aria-label={gettext("System prompt")}>
            <.icon name="hero-cog-6-tooth" class="w-4 h-4" /> {gettext("System prompt")}
          </button>
          <div tabindex="0" class="dropdown-content z-10 card card-compact bg-base-100 border border-base-300 shadow w-96 max-w-[80vw] p-3 text-sm whitespace-pre-wrap">
            {@item.input["system"]}
          </div>
        </div>
      </div>

      <%!-- the conversation; stays at its latest line as it grows --%>
      <div class="flex-1 min-h-0 overflow-y-auto flex flex-col-reverse" id="live-talk-scroll">
        <div class="mb-auto px-4 py-4">
          <p :if={@endpoints == []} class="text-sm opacity-70 text-center" id="live-talk-no-endpoint">
            {gettext("A live call needs an xAI endpoint (xAI's voice agent, Grok voice). Add one on the Endpoints tab.")}
          </p>

          <div :if={@endpoints != [] and @lines == [] and @partial == ""} class="max-w-2xl mx-auto space-y-4" id="live-talk-setup">
            <details class="collapse collapse-arrow bg-base-200/40 rounded-box" open={@setup["system"] != ""}>
              <summary class="collapse-title text-sm py-2 min-h-0">{gettext("System prompt")}</summary>
              <div class="collapse-content">
                <textarea name="s[system]" rows="3" class="textarea textarea-bordered w-full text-sm" disabled={@status != :idle} phx-debounce="400"
                  placeholder={gettext("Who the agent is and how it talks, e.g. A friendly guide to our photo library. Keep answers short.")}>{@setup["system"]}</textarea>
              </div>
            </details>
            <p class="text-sm opacity-60 text-center pt-2">
              {gettext("Start the call below, allow the microphone, and talk. Speak over the agent to interrupt it.")}
            </p>
          </div>

          <div :if={@lines != [] or @partial != ""} class="space-y-1" id="live-talk-transcript">
            <div :for={line <- @lines} class={["chat", if(line.who == :you, do: "chat-end", else: "chat-start")]}>
              <div class={[
                "chat-bubble text-sm max-w-[85%]",
                if(line.who == :you, do: "chat-bubble-primary", else: "bg-base-200 text-base-content")
              ]}>
                <audio :for={c <- line.clips} :if={clip_url(c)} controls preload="metadata" src={clip_url(c)} class="w-64 max-w-full block mb-1.5"></audio>
                <p :if={line.text != ""} class="whitespace-pre-wrap break-words">{line.text}</p>
              </div>
            </div>
            <div :if={@partial != ""} class="chat chat-start">
              <div class="chat-bubble bg-base-200 text-base-content text-sm max-w-[85%] opacity-70 whitespace-pre-wrap break-words">{@partial}</div>
            </div>
          </div>
        </div>
      </div>

      <%!-- the call --%>
      <div
        :if={@endpoints != []}
        id="live-talk-call"
        phx-hook="PhoenixKitAILiveTalk"
        data-label-listening={gettext("Listening…")}
        data-label-speaking={gettext("Speaking…")}
        class="shrink-0 border-t border-base-300 px-4 py-3 space-y-1"
      >
        <div class="flex flex-wrap items-center gap-3">
          <button :if={@status == :idle} type="button" class="btn btn-primary btn-sm gap-1" data-talk-start>
            <.icon name="hero-phone" class="w-4 h-4" /> {if @item, do: gettext("Start a new call"), else: gettext("Start the call")}
          </button>
          <button :if={@status != :idle} type="button" class="btn btn-error btn-sm gap-1" data-talk-stop>
            <.icon name="hero-phone-x-mark" class="w-4 h-4" /> {gettext("End the call")}
          </button>
          <span class="text-sm opacity-70" id="live-talk-status">
            <%= case @status do %>
              <% :idle -> %>
                {if @item, do: gettext("Call ended."), else: gettext("Not in a call.")}
              <% :connecting -> %>
                {gettext("Connecting…")}
              <% :live -> %>
                <span class="text-success">●</span> <span data-talk-state>{gettext("Listening…")}</span>
            <% end %>
          </span>
        </div>
        <p :if={@error} class="text-sm text-error" id="live-talk-error">{@error}</p>
        <p class="text-xs opacity-60">
          {gettext("xAI bills a live call by the minute. Both sides are kept in the history: the words, and the audio of each message and answer.")}
        </p>
      </div>
    </form>
    """
  end
end
