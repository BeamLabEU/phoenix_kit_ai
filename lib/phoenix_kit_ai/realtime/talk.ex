defmodule PhoenixKitAI.Realtime.Talk do
  @moduledoc """
  One live voice conversation with xAI's voice agent (Grok voice,
  `Xai.Realtime.connect_realtime/1`, `wss://…/v1/realtime`) on behalf of a
  single LiveView (`PhoenixKitAI.Web.LiveTalk`): the person's microphone in,
  the agent's speech out, both transcribed.

  The protocol is xAI's, close to OpenAI's Realtime API: after connecting,
  `session.update` sets the instructions, the voice, server-side turn
  detection (the agent answers when the person stops; speaking over it
  interrupts it) and 24 kHz 16-bit mono PCM both ways. The microphone goes
  in as `input_audio_buffer.append` (base64), and the agent's events come
  back to the LiveView as plain messages:

    * `{:talk, :ready}` — the session is configured
    * `{:talk, :audio, base64}` — a piece of the agent's speech
    * `{:talk, :reply_delta, text}` / `{:talk, :reply_done, text}` — what it says
    * `{:talk, :heard, text}` — what the person said, transcribed; `""` when
      a stretch of speech held no words (a cough) or could not be transcribed
    * `{:talk, :speech_started}` — the person started speaking (stop playback)
    * `{:talk, :speech_stopped}` — the person stopped speaking
    * `{:talk, :response_done}`
    * `{:talk, :error, message}`

  The words are what the page asked for and go only to the owning
  LiveView's process (the same exception as `Dictate`'s `{:dictated, …}`);
  nothing is logged but event types.

  Runs under `PhoenixKitAI.Realtime.Supervisor`, `restart: :temporary`,
  like `PhoenixKitAI.Realtime.Session`: the WebSocket links to this
  process, and the LiveView is monitored, so the connection closes when the
  page goes. A connection xAI drops ends the call: the client library would
  connect again, but to a new session without the instructions, the voice or
  anything said so far. This process itself runs no task and writes no usage row: the
  page (`Web.LiveTalk`) bills each stretch as the `ai.playground` task and
  checks the spend there, while the module switch is checked on every piece
  of audio sent here (`enabled?:`).
  """

  use GenServer

  require Logger

  alias PhoenixKitAI.Web.MessageShape

  @default_realtime_module Xai.Realtime
  @rate 24_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def child_spec(opts), do: super(opts) |> Map.put(:restart, :temporary)

  @doc "A piece of the microphone's audio: base64 of 24 kHz 16-bit mono PCM."
  @spec append_audio(pid(), String.t()) :: :ok
  def append_audio(pid, base64) when is_binary(base64),
    do: GenServer.cast(pid, {:append, base64})

  @doc "Stops the agent's current answer."
  @spec interrupt(pid()) :: :ok
  def interrupt(pid), do: GenServer.cast(pid, :interrupt)

  @doc """
  Says what to do when the page goes away mid-call (a closed tab): `fun` is
  given the milliseconds since `billed/2`, else since the session was ready.
  The page bills a call in stretches and cannot bill the last one when it is
  gone, so the session does.
  """
  @spec on_orphan(pid(), (non_neg_integer() -> any())) :: :ok
  def on_orphan(pid, fun) when is_function(fun, 1), do: GenServer.cast(pid, {:on_orphan, fun})

  @doc "The page billed the call up to `at` (`System.monotonic_time(:millisecond)`)."
  @spec billed(pid(), integer()) :: :ok
  def billed(pid, at) when is_integer(at), do: GenServer.cast(pid, {:billed, at})

  @doc "Ends the call."
  @spec close(pid()) :: :ok
  def close(pid), do: GenServer.cast(pid, :close)

  @doc """
  The `session.update` event a call starts with (public for tests).
  """
  @spec session_update(keyword()) :: map()
  def session_update(opts) do
    format = %{"type" => "audio/pcm", "rate" => @rate}

    session =
      %{
        "voice" => Keyword.get(opts, :voice) || "eve",
        "turn_detection" => %{"type" => "server_vad"},
        "audio" => %{"input" => %{"format" => format}, "output" => %{"format" => format}}
      }
      |> put_present("instructions", Keyword.get(opts, :instructions))

    %{"type" => "session.update", "session" => session}
  end

  @doc """
  What a server event means to the page: a `{:talk, …}` message's payload,
  or nil for events the page does not need (public for tests).
  """
  @spec translate(map()) :: tuple() | atom() | nil
  @audio_events ["response.output_audio.delta", "response.audio.delta"]
  @reply_deltas ["response.output_audio_transcript.delta", "response.audio_transcript.delta"]
  @reply_done ["response.output_audio_transcript.done", "response.audio_transcript.done"]
  @plain %{
    "input_audio_buffer.speech_started" => :speech_started,
    "input_audio_buffer.speech_stopped" => :speech_stopped,
    "session.updated" => :ready,
    "response.done" => :response_done
  }

  def translate(%{"type" => type} = event) when type in @audio_events,
    do: delta(event, &{:audio, &1})

  def translate(%{"type" => type} = event) when type in @reply_deltas,
    do: delta(event, &{:reply_delta, &1})

  def translate(%{"type" => type} = event) when type in @reply_done,
    do: text(event["transcript"], &{:reply_done, &1})

  def translate(%{"type" => "conversation.item.input_audio_transcription.completed"} = event),
    do: text(event["transcript"], &{:heard, &1}) || {:heard, ""}

  def translate(%{"type" => "conversation.item.input_audio_transcription.failed"}),
    do: {:heard, ""}

  def translate(%{"type" => "error"} = event), do: {:error, error_message(event)}
  def translate(%{"type" => type}) when is_map_key(@plain, type), do: Map.fetch!(@plain, type)
  def translate(_event), do: nil

  @impl true
  def init(opts) do
    live_view_pid = Keyword.fetch!(opts, :live_view_pid)
    realtime_module = Keyword.get(opts, :realtime_module, @default_realtime_module)
    me = self()

    Process.monitor(live_view_pid)

    connect_opts = [
      api_key: Keyword.fetch!(opts, :api_key),
      model: Keyword.get(opts, :model) || "grok-voice-latest",
      on_event: fn event -> send(me, {:event, event}) end
    ]

    with {:ok, ws_pid} <- realtime_module.connect_realtime(connect_opts),
         :ok <- send_event(realtime_module, ws_pid, session_update(opts)) do
      # Linked, but a link says nothing when the socket ends normally.
      Process.monitor(ws_pid)

      {:ok,
       %{
         live_view_pid: live_view_pid,
         realtime_module: realtime_module,
         ws_pid: ws_pid,
         opened: MapSet.new(),
         on_orphan: nil,
         billed_at: nil,
         enabled?: Keyword.get(opts, :enabled?, &PhoenixKitAI.enabled?/0)
       }}
    else
      {:error, reason} -> {:stop, reason}
      other -> {:stop, other}
    end
  end

  @impl true
  def handle_cast({:append, base64}, state) do
    if ai_on?(state) do
      send_event(state.realtime_module, state.ws_pid, %{
        "type" => "input_audio_buffer.append",
        "audio" => base64
      })

      {:noreply, state}
    else
      stop(state)
    end
  end

  def handle_cast(:interrupt, state) do
    send_event(state.realtime_module, state.ws_pid, %{"type" => "response.cancel"})
    {:noreply, state}
  end

  def handle_cast({:on_orphan, fun}, state), do: {:noreply, %{state | on_orphan: fun}}
  def handle_cast({:billed, at}, state), do: {:noreply, %{state | billed_at: at}}
  def handle_cast(:close, state), do: stop(state)

  @impl true
  def handle_info({:event, %{"type" => type} = event}, state)
      when type in ["session.created", "conversation.created"] do
    # A second one is a second session: the socket was dropped and opened again.
    if MapSet.member?(state.opened, type) do
      close_socket(state)
      {:stop, {:shutdown, :reconnected}, state}
    else
      relay(event, %{state | opened: MapSet.put(state.opened, type)})
    end
  end

  def handle_info({:event, event}, state), do: relay(event, state)

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{live_view_pid: pid} = state) do
    if state.on_orphan && state.billed_at, do: orphaned(state)
    stop(state)
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{ws_pid: pid} = state),
    do: {:stop, {:shutdown, :disconnected}, state}

  def handle_info(msg, state) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Realtime.Talk] unhandled handle_info: #{MessageShape.describe(msg)}"
    end)

    {:noreply, state}
  end

  defp relay(event, state) do
    case translate(event) do
      nil ->
        Logger.debug(fn -> "[PhoenixKitAI.Realtime.Talk] event #{event_type(event)}" end)

      message ->
        send(state.live_view_pid, {:talk, message})
    end

    # The call's minutes count from here.
    ready? = event["type"] == "session.updated" and is_nil(state.billed_at)
    {:noreply, if(ready?, do: %{state | billed_at: now()}, else: state)}
  end

  # A failed write must not keep the connection open.
  defp orphaned(state) do
    state.on_orphan.(max(now() - state.billed_at, 0))
  catch
    kind, _reason ->
      Logger.error("[PhoenixKitAI.Realtime.Talk] billing a call left open failed: #{kind}")
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp stop(state) do
    close_socket(state)
    {:stop, :normal, state}
  end

  defp close_socket(state) do
    state.realtime_module.close(state.ws_pid)
  catch
    :exit, _already_gone -> :ok
  end

  defp ai_on?(%{enabled?: enabled?}), do: enabled?.() == true

  defp send_event(module, ws_pid, event) do
    case module.send_event(ws_pid, event) do
      :ok ->
        :ok

      other ->
        Logger.warning(
          "[PhoenixKitAI.Realtime.Talk] sending #{event["type"]} failed: #{MessageShape.describe(other)}"
        )

        {:error, :send_failed}
    end
  catch
    # The socket is gone. Its exit carries the frame (the person's voice), and
    # uncaught it would be printed in this process's crash report.
    :exit, _reason -> {:error, :send_failed}
  end

  defp delta(%{"delta" => d}, fun) when is_binary(d) and d != "", do: fun.(d)
  defp delta(_event, _fun), do: nil

  defp text(t, fun) when is_binary(t) do
    case String.trim(t) do
      "" -> nil
      trimmed -> fun.(trimmed)
    end
  end

  defp text(_t, _fun), do: nil

  defp error_message(%{"error" => %{"message" => m}}) when is_binary(m), do: m
  defp error_message(%{"message" => m}) when is_binary(m), do: m
  defp error_message(_event), do: "The voice agent reported an error"

  defp event_type(%{"type" => t}) when is_binary(t), do: inspect(t)
  defp event_type(event), do: MessageShape.describe(event)

  defp put_present(map, key, value) when is_binary(value) do
    if String.trim(value) == "", do: map, else: Map.put(map, key, value)
  end

  defp put_present(map, _key, _value), do: map
end
