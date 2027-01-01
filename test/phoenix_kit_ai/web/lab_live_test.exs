defmodule PhoenixKitAI.Web.LabLiveTest do
  @moduledoc """
  AI → Lab, Conversation, Live: a live voice call with xAI's voice agent
  (mocked), kept in the history as a conversation of both sides' words.
  """
  use PhoenixKitAI.LiveCase, async: false

  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.{Permissions, Roles}

  alias PhoenixKit.Test.Fixtures

  import Mox

  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Test.{RealtimeMock, Repo}

  defmodule ClipFiles do
    @moduledoc false
    def read(_attachment), do: {:error, :none}

    def store_bytes(bytes, name, type, _user) do
      send(Application.get_env(:phoenix_kit_ai, :clip_test_pid), {:stored, name, type, bytes})

      {:ok,
       %{
         "file_uuid" => "clip-" <> name,
         "name" => name,
         "content_type" => type,
         "kind" => "audio"
       }}
    end
  end

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    PhoenixKitAI.enable_system()
    Application.put_env(:phoenix_kit_ai, :realtime_module, RealtimeMock)
    Application.put_env(:phoenix_kit_ai, :experiment_files, ClipFiles)
    Application.put_env(:phoenix_kit_ai, :clip_test_pid, self())
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    # The voice list: none, so the built-in voices stay.
    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 500, "{}") end)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :realtime_module)
      Application.delete_env(:phoenix_kit_ai, :experiment_files)
      Application.delete_env(:phoenix_kit_ai, :clip_test_pid)
      Application.delete_env(:phoenix_kit_ai, :req_options)
    end)

    :ok
  end

  test "without an xAI endpoint the page says what it needs", %{conn: conn} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live")
    assert has_element?(view, "#lab-conversation-modes a[aria-current=page]", "Live")
    assert has_element?(view, "#ai-lab-tabs a[aria-selected=true]", "Conversation")
    talk = find_live_child(view, "live-talk-new")
    assert has_element?(talk, "#live-talk-no-endpoint")
  end

  test "the call panel is in the page's language, connected too", %{conn: conn} do
    fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})
    {:ok, view, _} = live(conn, "/et/admin/ai/lab/live")
    talk = find_live_child(view, "live-talk-new")
    assert render(talk) =~ "Alusta kõnet"
    refute render(talk) =~ "Start the call"
  end

  test "the old Voice address opens the live call", %{conn: conn} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/voice")
    assert has_element?(view, "#live-call-panel")
  end

  test "a call: start, microphone up, speech and words back, kept in the history", %{conn: conn} do
    # A real person: the call and its clips are kept under them.
    user = Fixtures.user_fixture()
    conn = put_test_scope(conn, Scope.for_user(user))
    endpoint = fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})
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

    stub(RealtimeMock, :close, fn ^ws -> :ok end)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live")
    talk = find_live_child(view, "live-talk-new")
    assert has_element?(talk, "#live-talk-call [data-talk-start]")

    talk
    |> form("#live-talk", %{"s" => %{"voice" => "ara", "system" => "Be brief"}})
    |> render_change()

    render_hook(talk, "start", %{})
    assert_receive {:sent, %{"type" => "session.update", "session" => session}}
    assert session["voice"] == "ara"
    assert session["instructions"] == "Be brief"
    assert_receive {:on_event, on_event}

    [item] = Experiments.list(kind: "chat")
    assert item.input["live"] == true
    # The call belongs to the person on the page (its clips are stored under them).
    assert item.user_uuid == user.uuid
    assert assert_patch(view) =~ "/admin/ai/lab/live/#{item.uuid}"

    on_event.(%{"type" => "session.updated"})
    assert_push_event(talk, "talk-ready", %{})
    assert render(talk) =~ "End the call"

    render_hook(talk, "audio", %{"data" => "bWlj"})
    assert_receive {:sent, %{"type" => "input_audio_buffer.append", "audio" => "bWlj"}}

    # What the person says is recorded from speech start to stop.
    on_event.(%{"type" => "input_audio_buffer.speech_started"})
    assert_push_event(talk, "talk-interrupt", %{})
    said = Base.encode64(:binary.copy(<<1, 0>>, 2400))
    render_hook(talk, "audio", %{"data" => said})
    on_event.(%{"type" => "input_audio_buffer.speech_stopped"})

    on_event.(%{
      "type" => "conversation.item.input_audio_transcription.completed",
      "transcript" => "What is in the library?"
    })

    on_event.(%{"type" => "response.output_audio.delta", "delta" => "UENN"})
    assert_push_event(talk, "talk-audio", %{data: "UENN"})

    on_event.(%{"type" => "response.output_audio_transcript.delta", "delta" => "Mostly "})
    assert eventually(fn -> render(talk) =~ "Mostly" end)

    on_event.(%{
      "type" => "response.output_audio_transcript.done",
      "transcript" => "Mostly photos."
    })

    on_event.(%{"type" => "response.done"})

    # Both sides' audio is kept, each clip on its line.
    assert_receive {:stored, "live-" <> _, "audio/wav", <<"RIFF", _::binary>> = you_wav}, 2_000
    assert_receive {:stored, "live-" <> _, "audio/wav", <<"RIFF", _::binary>>}, 2_000
    assert byte_size(you_wav) >= 44 + 4800

    assert eventually(fn ->
             i = Experiments.get(item.uuid)
             r = hd(i.results)

             match?([%{"attachments" => [%{"kind" => "audio"}]}], i.input["turns"]) and
               match?(%{"audio" => %{"kind" => "audio"}}, Experiments.reply_to(r, 0))
           end)

    assert eventually(fn -> render(talk) =~ "<audio" end)

    assert eventually(fn ->
             html = render(talk)
             html =~ "What is in the library?" and html =~ "Mostly photos."
           end)

    assert eventually(fn -> Experiments.get(item.uuid).input["turns"] != [] end)
    item = Experiments.get(item.uuid)
    assert [%{"text" => "What is in the library?", "spoken" => true}] = item.input["turns"]
    # The conversation's total follows the call's minutes (checked after it ends).
    [r] = item.results
    assert %{"text" => "Mostly photos."} = Experiments.reply_to(r, 0)

    render_hook(talk, "stop", %{})
    assert_push_event(talk, "talk-stopped", %{}, 1_000)

    # The call's time is in the journal, priced by the minute, under the
    # conversation's run, so the spend caps count it.
    assert eventually(fn ->
             match?(
               [_ | _],
               PhoenixKitAI.list_requests(run: "experiment:#{item.uuid}") |> requests_of()
             )
           end)

    [row | _] = PhoenixKitAI.list_requests(run: "experiment:#{item.uuid}") |> requests_of()
    assert row.request_type == "realtime"
    assert row.status == "success"
    assert row.metadata["price_per_minute"] == "0.08"
    assert Decimal.equal?(hd(Experiments.get(item.uuid).results).cost, row.cost)

    # Reopened: the transcript, and the chat address sends it here.
    {:ok, again, _} = live(conn, "/en/admin/ai/lab/live/#{item.uuid}")
    assert render(find_live_child(again, "live-talk-#{item.uuid}")) =~ "Mostly photos."

    assert {:error, {:live_redirect, %{to: to}}} =
             live(conn, "/en/admin/ai/lab/chat/#{item.uuid}")

    assert to =~ "/admin/ai/lab/live/#{item.uuid}"
    _ = endpoint
  end

  test "another person's call is shown to an Owner, and can be deleted", %{conn: conn} do
    owner = Fixtures.user_fixture()
    caller = Fixtures.user_fixture()
    endpoint = fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})

    {:ok, item} =
      Experiments.start_live(%{targets: [%{endpoint_uuid: endpoint.uuid}]},
        user_uuid: caller.uuid
      )

    {:ok, _} = Experiments.record_heard(item, "What is in the library?")

    conn = put_test_scope(conn, Scope.for_user(owner))
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live/#{item.uuid}")

    assert render(find_live_child(view, "live-talk-#{item.uuid}")) =~ "What is in the library?"

    assert {:error, {:live_redirect, _}} =
             view |> element("#lab-live-delete-keep") |> render_click()

    assert Experiments.get(item.uuid) == nil
  end

  test "a clean-up that deletes the open conversation leaves its page", %{conn: conn} do
    me = Fixtures.user_fixture()
    endpoint = fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})

    {:ok, item} =
      Experiments.start_live(%{targets: [%{endpoint_uuid: endpoint.uuid}]}, user_uuid: me.uuid)

    conn = put_test_scope(conn, Scope.for_user(me))
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live/#{item.uuid}")

    # Nothing that old: the page stays.
    view |> form("#lab-cleanup-form", %{"days" => "90"}) |> render_submit()
    assert has_element?(view, "#lab-live-delete")

    old =
      NaiveDateTime.utc_now() |> NaiveDateTime.add(-100, :day) |> NaiveDateTime.truncate(:second)

    Repo.update_all(Experiments.Experiment,
      set: [inserted_at: old, updated_at: old]
    )

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> form("#lab-cleanup-form", %{"days" => "90"}) |> render_submit()

    assert to =~ "/admin/ai/lab/live"
    assert Experiments.get(item.uuid) == nil
  end

  test "a reached spend cap refuses the call before it connects", %{conn: conn} do
    endpoint = fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})
    PhoenixKit.Settings.update_setting("ai_daily_cap", "0.01")

    {:ok, _} =
      PhoenixKitAI.create_request(%{
        endpoint_uuid: endpoint.uuid,
        model: "grok-4",
        request_type: "chat",
        status: "success",
        cost: Decimal.new("1.00")
      })

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live")
    talk = find_live_child(view, "live-talk-new")
    render_hook(talk, "start", %{})
    assert_push_event(talk, "talk-stopped", %{})
    assert render(talk) =~ "budget for the last 24 hours"
    assert Experiments.list(kind: "chat") == []
  end

  test "a refused microphone says so and starts nothing", %{conn: conn} do
    fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live")
    talk = find_live_child(view, "live-talk-new")
    render_hook(talk, "mic_error", %{"name" => "NotAllowedError"})
    assert render(talk) =~ "did not allow the microphone"
    assert Experiments.list(kind: "chat") == []
  end

  test "a failed connection says so", %{conn: conn} do
    fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})
    expect(RealtimeMock, :connect_realtime, fn _opts -> {:error, :unauthorized} end)
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live")
    talk = find_live_child(view, "live-talk-new")
    render_hook(talk, "start", %{})
    assert render(talk) =~ "Could not connect"
  end

  # The agent's events reach the page through the session process: the
  # page shows them a moment later.
  defp eventually(check, tries \\ 50) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp requests_of({rows, _total}), do: rows

  test "an unparsable realtime price reads as the default with a warning, not a raise" do
    alias PhoenixKitAI.Web.LiveTalk

    table = PhoenixKitAI.RequestCache.flags_table()

    if :ets.whereis(table) != :undefined,
      do: :ets.delete(table, {LiveTalk, :bad_price_per_minute})

    Application.put_env(:phoenix_kit_ai, :realtime_price_per_minute, "0,08")
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :realtime_price_per_minute) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # Decimal.new/1 would raise on "0,08" — inside the call's billing
        # stretch, that crashed the page every fifteen seconds.
        assert Decimal.equal?(LiveTalk.price_per_minute(), Decimal.new("0.08"))
        assert Decimal.equal?(LiveTalk.price_per_minute(), Decimal.new("0.08"))
      end)

    assert [_one] =
             Regex.scan(~r/realtime_price_per_minute is set but is not a positive dollar/, log)

    Application.put_env(:phoenix_kit_ai, :realtime_price_per_minute, "0.10")
    assert Decimal.equal?(LiveTalk.price_per_minute(), Decimal.new("0.10"))
  end

  test "a reader of everyone's history may not rename or continue another's call", %{conn: conn} do
    # Its permission keys are known only while the module is registered
    # (another test unregisters it when it ends).
    :ok = PhoenixKit.ModuleRegistry.register(PhoenixKitAI)
    _first = Fixtures.user_fixture()
    caller = Fixtures.user_fixture()
    reader = Fixtures.user_fixture()

    {:ok, role} =
      Roles.create_role(%{name: "Reader #{System.unique_integer([:positive])}"})

    {:ok, _} = Roles.assign_role(reader, role.name)
    :ok = Permissions.set_permissions(role.uuid, ["ai", "ai.view_usage"])
    endpoint = fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})

    {:ok, item} =
      Experiments.start_live(%{targets: [%{endpoint_uuid: endpoint.uuid}], label: "Theirs"},
        user_uuid: caller.uuid
      )

    conn = put_test_scope(conn, Scope.for_user(reader))
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live/#{item.uuid}")
    talk = find_live_child(view, "live-talk-#{item.uuid}")

    talk |> element("#live-talk") |> render_change(%{"s" => %{"label" => "Mine now"}})
    assert Experiments.get(item.uuid).label == "Theirs"

    assert render_click(talk, "start", %{}) =~ "Only the person who started this chat"
  end
end
