defmodule PhoenixKitAI.Realtime.TalkTest do
  # The connection is made inside the session process: Mox global mode.
  use ExUnit.Case, async: false

  import Mox

  alias PhoenixKitAI.Realtime.Talk
  alias PhoenixKitAI.Test.RealtimeMock

  setup :set_mox_global
  setup :verify_on_exit!

  test "the session asks for 24 kHz PCM both ways, server turn detection, the voice and instructions" do
    event = Talk.session_update(voice: "ara", instructions: "Be brief")

    assert %{
             "type" => "session.update",
             "session" => %{
               "voice" => "ara",
               "instructions" => "Be brief",
               "turn_detection" => %{"type" => "server_vad"},
               "audio" => %{
                 "input" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}},
                 "output" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}}
               }
             }
           } = event

    refute Map.has_key?(Talk.session_update(instructions: "  ")["session"], "instructions")
    assert Talk.session_update([])["session"]["voice"] == "eve"
  end

  test "server events become what the page needs" do
    assert Talk.translate(%{"type" => "response.output_audio.delta", "delta" => "QUJD"}) ==
             {:audio, "QUJD"}

    assert Talk.translate(%{"type" => "response.audio.delta", "delta" => "QUJD"}) ==
             {:audio, "QUJD"}

    assert Talk.translate(%{"type" => "response.output_audio_transcript.delta", "delta" => "Hel"}) ==
             {:reply_delta, "Hel"}

    assert Talk.translate(%{
             "type" => "response.output_audio_transcript.done",
             "transcript" => " Hello! "
           }) == {:reply_done, "Hello!"}

    assert Talk.translate(%{
             "type" => "conversation.item.input_audio_transcription.completed",
             "transcript" => "What time is it?"
           }) == {:heard, "What time is it?"}

    assert Talk.translate(%{"type" => "input_audio_buffer.speech_started"}) == :speech_started
    assert Talk.translate(%{"type" => "session.updated"}) == :ready
    assert Talk.translate(%{"type" => "response.done"}) == :response_done

    assert Talk.translate(%{"type" => "error", "error" => %{"message" => "Bad audio"}}) ==
             {:error, "Bad audio"}

    assert Talk.translate(%{"type" => "error", "message" => "Quota"}) == {:error, "Quota"}
    assert Talk.translate(%{"type" => "response.created"}) == nil

    assert Talk.translate(%{
             "type" => "conversation.item.input_audio_transcription.completed",
             "transcript" => " "
           }) == {:heard, ""}

    assert Talk.translate(%{"type" => "conversation.item.input_audio_transcription.failed"}) ==
             {:heard, ""}

    assert Talk.translate(:junk) == nil
  end

  test "connects, configures the session, relays the microphone and the agent's events" do
    ws = spawn(fn -> Process.sleep(:infinity) end)
    test_pid = self()

    expect(RealtimeMock, :connect_realtime, fn opts ->
      assert opts[:api_key] == "xai-key"
      assert opts[:model] == "grok-voice-latest"
      send(test_pid, {:on_event, opts[:on_event]})
      {:ok, ws}
    end)

    stub(RealtimeMock, :send_event, fn ^ws, event ->
      send(test_pid, {:sent, event})
      :ok
    end)

    {:ok, talk} =
      Talk.start_link(
        live_view_pid: self(),
        api_key: "xai-key",
        voice: "eve",
        realtime_module: RealtimeMock,
        enabled?: fn -> true end
      )

    assert_receive {:sent, %{"type" => "session.update"}}
    assert_receive {:on_event, on_event}

    on_event.(%{"type" => "session.updated"})
    assert_receive {:talk, :ready}

    on_event.(%{"type" => "response.output_audio.delta", "delta" => "UENN"})
    assert_receive {:talk, {:audio, "UENN"}}

    on_event.(%{"type" => "response.created"})
    refute_receive {:talk, _}, 50

    Talk.append_audio(talk, "bWlj")
    assert_receive {:sent, %{"type" => "input_audio_buffer.append", "audio" => "bWlj"}}

    Talk.interrupt(talk)
    assert_receive {:sent, %{"type" => "response.cancel"}}

    expect(RealtimeMock, :close, fn ^ws -> :ok end)
    ref = Process.monitor(talk)
    Talk.close(talk)
    assert_receive {:DOWN, ^ref, :process, ^talk, :normal}, 1_000
  end

  test "with the AI module off, audio is not sent and the call ends" do
    ws = spawn(fn -> Process.sleep(:infinity) end)
    expect(RealtimeMock, :connect_realtime, fn _opts -> {:ok, ws} end)
    stub(RealtimeMock, :send_event, fn _ws, _event -> :ok end)
    expect(RealtimeMock, :close, fn ^ws -> :ok end)

    {:ok, talk} =
      Talk.start_link(
        live_view_pid: self(),
        api_key: "k",
        realtime_module: RealtimeMock,
        enabled?: fn -> false end
      )

    ref = Process.monitor(talk)
    Talk.append_audio(talk, "bWlj")
    assert_receive {:DOWN, ^ref, :process, ^talk, :normal}, 1_000
  end

  test "a refused connection does not start" do
    Process.flag(:trap_exit, true)
    expect(RealtimeMock, :connect_realtime, fn _opts -> {:error, :unauthorized} end)

    assert {:error, :unauthorized} =
             Talk.start_link(live_view_pid: self(), api_key: "k", realtime_module: RealtimeMock)
  end

  test "a page that goes away mid-call leaves the last stretch to the session to bill" do
    test = self()
    page = spawn(fn -> Process.sleep(:infinity) end)

    expect(RealtimeMock, :connect_realtime, fn opts ->
      send(test, {:on_event, opts[:on_event]})
      {:ok, test}
    end)

    stub(RealtimeMock, :send_event, fn _ws, _event -> :ok end)
    stub(RealtimeMock, :close, fn _ws -> :ok end)

    {:ok, talk} =
      GenServer.start(Talk, live_view_pid: page, api_key: "k", realtime_module: RealtimeMock)

    assert_receive {:on_event, on_event}
    Talk.on_orphan(talk, fn ms -> send(test, {:billed, ms}) end)
    on_event.(%{"type" => "session.updated"})
    Talk.billed(talk, System.monotonic_time(:millisecond) - 5_000)
    _ = :sys.get_state(talk)

    Process.exit(page, :kill)
    assert_receive {:billed, ms} when ms >= 5_000 and ms < 10_000
  end

  # A socket that the test can end, and the session's `on_event`.
  defp connected do
    ws = spawn(fn -> receive do: (:end -> :ok) end)
    test_pid = self()

    expect(RealtimeMock, :connect_realtime, fn opts ->
      send(test_pid, {:on_event, opts[:on_event]})
      {:ok, ws}
    end)

    stub(RealtimeMock, :close, fn ^ws -> :ok end)

    {:ok, talk} =
      GenServer.start(Talk,
        live_view_pid: self(),
        api_key: "k",
        realtime_module: RealtimeMock,
        enabled?: fn -> true end
      )

    assert_receive {:on_event, on_event}
    {talk, ws, on_event, Process.monitor(talk)}
  end

  test "a connection dropped and opened again is another session: the call ends" do
    stub(RealtimeMock, :send_event, fn _ws, _event -> :ok end)
    {talk, _ws, on_event, ref} = connected()

    on_event.(%{"type" => "session.created"})
    on_event.(%{"type" => "conversation.created"})
    _ = :sys.get_state(talk)
    refute_received {:DOWN, ^ref, _, _, _}

    on_event.(%{"type" => "session.created"})
    assert_receive {:DOWN, ^ref, :process, ^talk, {:shutdown, :reconnected}}, 1_000
  end

  test "a socket that ends normally ends the call" do
    stub(RealtimeMock, :send_event, fn _ws, _event -> :ok end)
    {talk, ws, _on_event, ref} = connected()
    send(ws, :end)
    assert_receive {:DOWN, ^ref, :process, ^talk, {:shutdown, :disconnected}}, 1_000
  end

  test "audio sent to a socket that is gone never reaches the exit reason" do
    stub(RealtimeMock, :send_event, fn _ws, event ->
      if event["audio"], do: exit({:noproc, {:send_frame, event}}), else: :ok
    end)

    {talk, _ws, _on_event, ref} = connected()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Talk.append_audio(talk, "c2VjcmV0LXZvaWNl")
        _ = :sys.get_state(talk)
      end)

    refute log =~ "c2VjcmV0LXZvaWNl"

    refute_received {:DOWN, ^ref, _, _, _}
    Process.exit(talk, :kill)
  end
end
