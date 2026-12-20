defmodule PhoenixKitAI.Web.LabChatTest do
  @moduledoc """
  AI → Lab, the Conversation tab, turn by turn: starting a chat with two
  models, the conversation side by side, going on from the history, the
  title, and replies read aloud.
  """
  use PhoenixKitAI.LiveCase, async: false

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitAI.Experiments

  defmodule MarkupFiles do
    @moduledoc false
    def read(%{"name" => "big.png"}), do: {:ok, :binary.copy("x", 15_000_001), "image/png"}
    def read(_attachment), do: {:ok, "png-bytes", "image/png"}

    def store_bytes(bytes, name, type, _user) do
      send(Application.get_env(:phoenix_kit_ai, :markup_test_pid), {:stored, name, type, bytes})

      {:ok,
       %{"file_uuid" => "marked-1", "name" => name, "content_type" => type, "kind" => "image"}}
    end
  end

  setup %{conn: conn} do
    PhoenixKitAI.enable_system()
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      last = List.last(body["messages"])
      said = last["content"] |> List.wrap() |> Enum.map_join(&((is_map(&1) && &1["text"]) || &1))

      Req.Test.json(conn, %{
        "model" => body["model"],
        "choices" => [
          %{"message" => %{"role" => "assistant", "content" => "#{body["model"]}: #{said}"}}
        ],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "cost" => 0.0001}
      })
    end)

    owner = Fixtures.user_fixture()
    e = fixture_endpoint(%{name: "Talker", provider: "openrouter", model: "x/model-a"})
    {:ok, conn: put_test_scope(conn, Scope.for_user(owner)), endpoint: e}
  end

  # Answers come from a task: wait until the chat is done again.
  defp settled(uuid, tries \\ 50) do
    case Experiments.get(uuid) do
      %{status: "done"} = chat ->
        chat

      _ when tries > 0 ->
        Process.sleep(40)
        settled(uuid, tries - 1)

      chat ->
        chat
    end
  end

  test "a chat has one model; it answers, and the chat goes on", %{conn: conn, endpoint: e} do
    {:ok, view, html} = live(conn, "/en/admin/ai/lab/chat")
    assert html =~ "New chat"
    assert has_element?(view, "#ai-lab-tabs a[aria-selected=true]", "Conversation")
    refute has_element?(view, "button", "Add a model")
    assert has_element?(view, "#lab-chat-model select[name='t[0][endpoint_uuid]']")
    assert has_element?(view, "#lab-chat-model input[name='t[0][model]'][list]")

    # A second row in the form is not a second model.
    view
    |> form("#lab-chat-form", %{
      "s" => %{"label" => "One talker", "system" => "Be brief."},
      "t" => %{"0" => %{"endpoint_uuid" => e.uuid, "model" => "y/model-b"}},
      "message" => "Hello"
    })
    |> render_submit()

    [chat] = Experiments.list(kind: "chat")
    assert chat.label == "One talker"
    assert [%{model: "y/model-b"}] = chat.results
    assert_patch(view, PhoenixKit.Utils.Routes.path("/admin/ai/lab/chat/#{chat.uuid}"))

    settled(chat.uuid)
    assert render(view) =~ "y/model-b: Hello"

    view |> form("#lab-chat-form", %{"message" => "Again"}) |> render_submit()
    chat = settled(chat.uuid)
    assert length(chat.input["turns"]) == 2
    assert render(view) =~ "y/model-b: Again"
    assert has_element?(view, "#lab-item-#{chat.uuid}", "y/model-b")
  end

  test "an older chat with two models still shows both and goes on", %{conn: conn, endpoint: e} do
    {:ok, chat} =
      Experiments.start_chat(%{
        targets: [%{endpoint_uuid: e.uuid}, %{endpoint_uuid: e.uuid, model: "y/model-b"}]
      })

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    view |> form("#lab-chat-form", %{"message" => "Hello"}) |> render_submit()
    settled(chat.uuid)
    html = render(view)
    assert html =~ "x/model-a: Hello"
    assert html =~ "y/model-b: Hello"
    assert has_element?(view, "#lab-chat-col-1")
  end

  test "nothing to send says so; the title is saved", %{conn: conn, endpoint: e} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")
    html = view |> form("#lab-chat-form", %{"message" => " "}) |> render_submit()
    assert html =~ "Write a message or add a file."

    {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")

    view
    |> form("#lab-chat form[phx-submit=save_title]", %{"label" => "Named"})
    |> render_submit()

    assert Experiments.get(chat.uuid).label == "Named"
  end

  test "a run's address on the Chat tab goes to Compare; junk does not crash", %{
    conn: conn,
    endpoint: e
  } do
    {:ok, run} =
      Experiments.run(%{input: %{"message" => "x"}, targets: [%{endpoint_uuid: e.uuid}]},
        sync: true,
        call: fn _e, _r, _m -> {:ok, %{output: "ok"}} end
      )

    assert {:error, {:live_redirect, %{to: to}}} = live(conn, "/en/admin/ai/lab/chat/#{run.uuid}")
    assert to =~ "/admin/ai/lab/#{run.uuid}"

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")
    render_click(view, "remove_target", %{"i" => "junk"})
    render_change(view, "change", %{"s" => "x", "t" => "y", "message" => 5})
    render_click(view, "save_title", %{"label" => "no chat"})
    render_click(view, "delete", %{})
    render_click(view, "whatever", %{})
    assert render(view) =~ "New chat"
  end

  test "replies read aloud: each answer is spoken and kept with it", %{conn: conn, endpoint: e} do
    Application.put_env(:phoenix_kit_ai, :experiment_files, MarkupFiles)
    Application.put_env(:phoenix_kit_ai, :markup_test_pid, self())
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :experiment_files) end)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      if body["stream"] do
        send(
          test_pid,
          {:spoken, body["model"], body["audio"]["voice"], List.last(body["messages"])["content"]}
        )

        audio = %{"data" => Base.encode64(<<1, 2, 3, 4>>)}

        Plug.Conn.send_resp(
          conn,
          200,
          "data: " <>
            Jason.encode!(%{"choices" => [%{"delta" => %{"audio" => audio}}]}) <>
            "\n\ndata: [DONE]\n\n"
        )
      else
        Req.Test.json(conn, %{
          "model" => body["model"],
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hello there"}}],
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2}
        })
      end
    end)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")
    assert has_element?(view, "#lab-conversation-modes a[aria-current=page]", "Turn by turn")
    assert has_element?(view, "button", "Record a voice message")

    view |> form("#lab-chat-form", %{"s" => %{"reply_as" => "voice"}}) |> render_change()
    assert has_element?(view, "select[name='s[voice_model]']", "openai/gpt-audio-mini")
    assert has_element?(view, "select[name='s[voice]'] option[value=coral]")

    view
    |> form("#lab-chat-form", %{
      "s" => %{"reply_as" => "voice", "voice" => "coral"},
      "t" => %{"0" => %{"endpoint_uuid" => e.uuid, "model" => ""}},
      "message" => "Hi"
    })
    |> render_change()

    view |> form("#lab-chat-form") |> render_submit()

    assert_receive {:spoken, "openai/gpt-audio-mini", "coral", "Hello there"}, 2_000
    assert_receive {:stored, _name, "audio/wav", <<"RIFF", _::binary>>}, 2_000

    [chat] = Experiments.list(kind: "chat")
    chat = wait_done(chat.uuid)
    assert chat.input["reply_as"] == "voice"
    [r] = chat.results

    assert %{"text" => "Hello there", "audio" => %{"kind" => "audio"}} =
             Experiments.reply_to(r, 0)
  end

  defp wait_done(uuid, tries \\ 40) do
    chat = Experiments.get(uuid)

    if chat.status == "done" or tries == 0 do
      chat
    else
      Process.sleep(50)
      wait_done(uuid, tries - 1)
    end
  end

  test "an attached image is marked up and the marked copy takes its place", %{conn: conn} do
    Application.put_env(:phoenix_kit_ai, :experiment_files, MarkupFiles)
    Application.put_env(:phoenix_kit_ai, :markup_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :experiment_files)
      Application.delete_env(:phoenix_kit_ai, :markup_test_pid)
    end)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab")

    photo = %{
      "file_uuid" => "orig-1",
      "name" => "photo.png",
      "content_type" => "image/png",
      "kind" => "image",
      "bytes" => 9
    }

    send(view.pid, {:stored, 0, {:ok, photo}})

    send(
      view.pid,
      {:stored, 0, {:ok, Map.merge(photo, %{"name" => "big.png", "file_uuid" => "big-1"})}}
    )

    view |> element("button[phx-click=markup][phx-value-i='1']") |> render_click()
    assert render(view) =~ "too large to mark up"

    view |> element("button[phx-click=markup][phx-value-i='0']") |> render_click()

    assert has_element?(
             view,
             "[phx-hook=PhoenixKitAIImageMarkup][data-src^='data:image/png;base64,']"
           )

    view
    |> element("[phx-hook=PhoenixKitAIImageMarkup]")
    |> render_hook("markup_save", %{"data" => "data:image/png;base64," <> Base.encode64("drawn")})

    assert_receive {:stored, "photo (marked).png", "image/png", "drawn"}
    html = render(view)
    assert html =~ "photo (marked).png"
    assert html =~ "marked"
    refute has_element?(view, "[phx-hook=PhoenixKitAIImageMarkup]")

    # Junk from the editor closes it and changes nothing.
    view |> element("button[phx-click=markup][phx-value-i='0']") |> render_click()

    view
    |> element("[phx-hook=PhoenixKitAIImageMarkup]")
    |> render_hook("markup_save", %{"data" => "javascript:x"})

    refute has_element?(view, "[phx-hook=PhoenixKitAIImageMarkup]")
  end
end
