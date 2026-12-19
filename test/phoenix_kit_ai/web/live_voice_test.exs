defmodule PhoenixKitAI.Web.LiveVoiceTest do
  @moduledoc """
  Streaming voice (xAI realtime) panel, `PhoenixKitAI.Web.LiveVoice`.

  `Xai.RealtimeBehaviour.connect_tts/1` is invoked from inside
  `PhoenixKitAI.Realtime.Session.init/1`, which runs in a process spawned
  by the LiveView process — not this test process — so Mox's global mode
  is used (see `PhoenixKitAI.Realtime.SessionTest` for the same rationale),
  hence no `async: true`.
  """

  use PhoenixKitAI.LiveCase

  import Mox

  alias PhoenixKitAI.Test.RealtimeMock

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Application.put_env(:phoenix_kit_ai, :realtime_module, RealtimeMock)

    # Picking xAI also requests the voice catalogue over HTTP, independently
    # of the mock WebSocket. The voice-list tests supply their own responses.
    Application.put_env(:phoenix_kit_ai, :req_options,
      plug: fn conn -> Req.Test.json(conn, %{"voices" => []}) end,
      retry: false
    )

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :realtime_module)
      Application.delete_env(:phoenix_kit_ai, :req_options)
    end)

    :ok
  end

  # Session.close/1 is a cast. Finish it while this test still owns Mox.
  defp disconnect(view) do
    ws_pid = self()
    expect(RealtimeMock, :close, fn ^ws_pid -> :ok end)
    render_click(view, "stop_voice")
    wait_until(fn -> render(view) =~ "Not connected" end)
  end

  defp select_endpoint(view, endpoint) do
    render_change(view, "change", %{"endpoint_uuid" => endpoint.uuid})
  end

  defp wait_until(fun, attempts \\ 20)

  defp wait_until(fun, 0), do: assert(fun.())

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end

  describe "panel visibility" do
    test "offers only xAI endpoints, and the voice form once one is picked", %{conn: conn} do
      openrouter = fixture_endpoint(provider: "openrouter", name: "OR Endpoint")
      xai = fixture_endpoint(provider: "xai", model: "grok-4.5", name: "xAI Endpoint")

      {:ok, view, html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      assert html =~ "xAI Endpoint"
      refute html =~ "OR Endpoint"
      refute has_element?(view, "#ai-playground-voice-form")

      select_endpoint(view, openrouter)
      refute has_element?(view, "#ai-playground-voice-form")

      select_endpoint(view, xai)
      assert has_element?(view, "#ai-playground-voice-form")
    end

    test "without an xAI endpoint it says what is needed", %{conn: conn} do
      fixture_endpoint(provider: "openrouter", name: "OR Endpoint")
      {:ok, _view, html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      assert html =~ "Live voice needs an xAI endpoint."
    end
  end

  describe "the voice list" do
    @api_key "xai-canary-key-0123456789abcdef"

    setup do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:voices_requested, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, %{"voices" => [%{"voice_id" => "cloned-1", "name" => "My Clone"}]})
      end)

      Application.put_env(:phoenix_kit_ai, :req_options,
        plug: {Req.Test, __MODULE__},
        retry: false
      )

      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)
    end

    test "is fetched with the endpoint's key, which never reaches the log", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5", api_key: @api_key)
      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      Req.Test.allow(__MODULE__, self(), view.pid)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          select_endpoint(view, endpoint)
          assert render(view) =~ "My Clone"
        end)

      assert_received {:voices_requested, ["Bearer " <> @api_key]}
      refute log =~ @api_key
    end

    test "a fetch for an endpoint no longer selected is dropped", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5", api_key: @api_key)
      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      Req.Test.allow(__MODULE__, self(), view.pid)

      send(view.pid, {:fetch_xai_voices, endpoint.uuid})

      refute render(view) =~ "My Clone"
      refute_received {:voices_requested, _}
    end

    test "a message carrying a key is logged by shape only", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          send(view.pid, {:fetch_xai_voices, Ecto.UUID.generate(), @api_key})
          render(view)
        end)

      assert log =~
               "[PhoenixKitAI.Web.LiveVoice] unhandled handle_info: {:fetch_xai_voices, …}/3"

      refute log =~ @api_key
    end
  end

  describe "start_voice" do
    test "connects through the realtime module and shows Connected", %{conn: conn} do
      endpoint =
        fixture_endpoint(provider: "xai", model: "grok-4.5", api_key: "xai-test-key")

      ws_pid = self()

      expect(RealtimeMock, :connect_tts, fn opts ->
        assert opts[:api_key] == "xai-test-key"
        assert opts[:voice] == "eve"
        assert opts[:codec] == "pcm"
        {:ok, ws_pid}
      end)

      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      select_endpoint(view, endpoint)

      html = render_click(view, "start_voice")
      assert html =~ "Connected"
      disconnect(view)
    end

    test "says so when no endpoint is selected", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      html = render_click(view, "start_voice")
      assert html =~ "Please select an endpoint"
    end
  end

  describe "speak_voice" do
    test "sends text and signals done through the realtime module", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5")
      ws_pid = self()

      # `Session.send_text/2` and `finish/1` are GenServer CASTS: the LiveView
      # handler returns before the session process has consumed them, so
      # bare expectations race `verify_on_exit!` and intermittently report
      # "invoked 0 times". The mocks signal this process instead, and the
      # assert_receive both synchronizes and asserts.
      expect(RealtimeMock, :connect_tts, fn _opts -> {:ok, ws_pid} end)

      expect(RealtimeMock, :send_text, fn ^ws_pid, "Hello there" ->
        send(ws_pid, :text_sent)
        :ok
      end)

      expect(RealtimeMock, :send_text_done, fn ^ws_pid ->
        send(ws_pid, :text_done)
        :ok
      end)

      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      select_endpoint(view, endpoint)
      render_click(view, "start_voice")

      render_submit(view, "speak_voice", %{"text" => "Hello there"})

      assert_receive :text_sent, 1_000
      assert_receive :text_done, 1_000
      disconnect(view)
    end
  end

  describe "the AI module switch" do
    test "starting voice is refused while the AI module is off", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5")

      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      select_endpoint(view, endpoint)
      PhoenixKitAI.disable_system()

      # No connect_tts expectation: Mox fails the test if it is called.
      html = render_click(view, "start_voice")
      assert html =~ "The AI module is switched off."
      refute html =~ "Connected"
    end

    test "speaking after the module is switched off ends the session", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5")
      ws_pid = self()

      expect(RealtimeMock, :connect_tts, fn _opts -> {:ok, ws_pid} end)
      expect(RealtimeMock, :close, fn ^ws_pid -> :ok end)

      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      select_endpoint(view, endpoint)
      render_click(view, "start_voice")

      PhoenixKitAI.disable_system()

      html = render_submit(view, "speak_voice", %{"text" => "Hello there"})
      assert html =~ "The AI module is switched off."
      wait_until(fn -> render(view) =~ "Not connected" end)
    end
  end

  describe "audio streaming" do
    test "pushes each audio chunk to the client as base64", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5")

      ws_pid = self()

      expect(RealtimeMock, :connect_tts, fn opts ->
        opts[:on_audio].(<<1, 2, 3>>)
        {:ok, ws_pid}
      end)

      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      select_endpoint(view, endpoint)
      render_click(view, "start_voice")

      assert_push_event(view, "xai-audio-chunk", %{data: "AQID"})
      disconnect(view)
    end
  end

  describe "stop_voice" do
    test "resets to idle once the session closes", %{conn: conn} do
      endpoint = fixture_endpoint(provider: "xai", model: "grok-4.5")
      ws_pid = self()

      expect(RealtimeMock, :connect_tts, fn _opts -> {:ok, ws_pid} end)

      {:ok, view, _html} = live_isolated(conn, PhoenixKitAI.Web.LiveVoice)
      select_endpoint(view, endpoint)
      render_click(view, "start_voice")

      disconnect(view)
    end
  end
end
