defmodule PhoenixKitAI.Web.LabChatTest do
  @moduledoc """
  AI → Lab, the Chat and Voice tabs: starting a chat with two models, the
  conversation side by side, going on from the history, the title, and the
  Voice tab in the same frame.
  """
  use PhoenixKitAI.LiveCase, async: false

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitAI.Experiments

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

  test "a chat with two models: each answers in its own column, and it goes on", %{
    conn: conn,
    endpoint: e
  } do
    {:ok, view, html} = live(conn, "/en/admin/ai/lab/chat")
    assert html =~ "New chat"
    assert has_element?(view, "#ai-lab-tabs a[aria-selected=true]", "Chat")

    view |> element("button", "Add a model") |> render_click()

    view
    |> form("#lab-chat-form", %{
      "s" => %{"label" => "Two talkers", "system" => "Be brief."},
      "t" => %{
        "0" => %{"endpoint_uuid" => e.uuid, "model" => ""},
        "1" => %{"endpoint_uuid" => e.uuid, "model" => "y/model-b"}
      },
      "message" => "Hello"
    })
    |> render_submit()

    [chat] = Experiments.list(kind: "chat")
    assert chat.label == "Two talkers"
    assert_patch(view, PhoenixKit.Utils.Routes.path("/admin/ai/lab/chat/#{chat.uuid}"))

    settled(chat.uuid)
    html = render(view)
    assert html =~ "x/model-a: Hello"
    assert html =~ "y/model-b: Hello"
    assert has_element?(view, "#lab-chat-col-1")

    view |> form("#lab-chat-form", %{"message" => "Again"}) |> render_submit()
    chat = settled(chat.uuid)
    assert length(chat.input["turns"]) == 2
    assert render(view) =~ "y/model-b: Again"

    # Reopened from its address, it carries on.
    {:ok, view2, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    assert has_element?(view2, "#lab-item-#{chat.uuid}")
    assert render(view2) =~ "x/model-a: Again"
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

  test "the Voice tab holds the live voice panel and the history", %{conn: conn, endpoint: e} do
    {:ok, chat} =
      Experiments.start_chat(%{label: "Kept chat", targets: [%{endpoint_uuid: e.uuid}]})

    {:ok, view, html} = live(conn, "/en/admin/ai/lab/voice")
    assert has_element?(view, "#live-voice-panel")
    assert has_element?(view, "#ai-lab-tabs a[aria-selected=true]", "Voice")
    assert html =~ "Kept chat"
    assert has_element?(view, "#lab-item-#{chat.uuid}")
  end
end
