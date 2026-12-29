defmodule PhoenixKitAI.Web.LabChatTest do
  @moduledoc """
  AI → Lab, the Conversation tab, turn by turn: starting a chat with two
  models, the conversation side by side, going on from the history, the
  title, and replies read aloud.
  """
  use PhoenixKitAI.LiveCase, async: false

  alias PhoenixKit.Utils.Routes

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
      body = JSON.decode!(raw)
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
    assert has_element?(view, "#lab-chat-model select[name='t[0][source]']")

    # An endpoint's model is its own, shown, not typed.
    assert has_element?(view, "#lab-chat-model", "x/model-a")
    refute has_element?(view, "#lab-chat-model input[type=text][name='t[0][model]']")
    b = fixture_endpoint(%{name: "Talker B", provider: "openrouter", model: "y/model-b"})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")

    # A second row in the form is not a second model.
    view
    |> form("#lab-chat-form", %{
      "s" => %{"label" => "One talker", "system" => "Be brief."},
      "t" => %{"0" => %{"source" => b.uuid}},
      "message" => "Hello"
    })
    |> render_submit()

    [chat] = Experiments.list(kind: "chat")
    assert chat.label == "One talker"
    assert [%{model: "y/model-b"}] = chat.results
    assert_patch(view, Routes.path("/admin/ai/lab/chat/#{chat.uuid}"))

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

  test "each message carries its own reply formats; the reply says what was asked", %{
    conn: conn,
    endpoint: e
  } do
    {:ok, chat} =
      Experiments.start_chat(%{
        input: %{"outputs" => ["text"]},
        targets: [%{endpoint_uuid: e.uuid}]
      })

    {:ok, chat} =
      Experiments.send_turn(
        chat,
        %{"text" => "Hi", "outputs" => ["text", "image"], "voice" => "nova"},
        sync: true,
        call: fn _e, _r, _t, _m -> {:ok, %{output: "Hello"}} end
      )

    assert [%{"outputs" => ["text", "image"], "voice" => "nova"}] = chat.input["turns"]
    assert Experiments.turn_outputs(chat, 0) == ["text", "image"]

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    # The switches start as the last message left them, beside the message box.
    assert has_element?(view, "#lab-chat-composer button[aria-pressed=true]", "Image")
    # The footer names what came back: words only here.
    assert has_element?(view, "#lab-chat-columns .chat-footer", "Text")
    refute has_element?(view, "#lab-chat-columns .chat-footer", "Image")
  end

  test "nothing to send says so; the title is saved", %{conn: conn, endpoint: e} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")
    html = view |> form("#lab-chat-form", %{"message" => " "}) |> render_submit()
    assert html =~ "Write a message or add a file."

    {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")

    view |> form("#lab-chat-form", %{"s" => %{"label" => "Named"}}) |> render_change()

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

  test "an older chat's spoken replies keep their clip; any reply can be read aloud by the browser",
       %{conn: conn, endpoint: e} do
    Application.put_env(:phoenix_kit_ai, :experiment_files, MarkupFiles)
    Application.put_env(:phoenix_kit_ai, :markup_test_pid, self())
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :experiment_files) end)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)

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
            JSON.encode!(%{"choices" => [%{"delta" => %{"audio" => audio}}]}) <>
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
    # A new chat starts in Auto; no AI voice switch on the page any more.
    assert has_element?(view, "#lab-chat-reply-as button[aria-pressed=true]", "Auto")
    refute has_element?(view, "#lab-chat-reply-as", "Speak replies")

    # A chat saved with spoken replies still has them read by a speaking model.
    {:ok, chat} =
      Experiments.start_chat(%{
        input: %{"outputs" => ["text", "audio"], "voice" => "coral"},
        targets: [%{endpoint_uuid: e.uuid}]
      })

    {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Hi"}, sync: true)

    assert_receive {:spoken, "openai/gpt-audio-mini", "coral", "Hello there"}, 2_000
    assert_receive {:stored, _name, "audio/wav", <<"RIFF", _::binary>>}, 2_000
    [r] = chat.results

    assert %{"text" => "Hello there", "audio" => %{"kind" => "audio"}} =
             Experiments.reply_to(r, 0)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    assert has_element?(view, "#lab-chat-columns audio")
    # Each reply with words has the browser's own voice on a button.
    assert has_element?(
             view,
             "#lab-speak-0-0[phx-hook=PhoenixKitAISpeak][data-speak-from=lab-reply-0-0]"
           )

    assert has_element?(view, "#lab-reply-0-0", "Hello there")
  end

  test "any model straight from a connection, no endpoint: picked, asked, and switched to", %{
    conn: conn,
    endpoint: e
  } do
    c = seed_openrouter_connection("Lab key", data: %{"api_key" => "sk-or-v1-test"})
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test_pid, {:asked_model, body["model"]})

      Req.Test.json(conn, %{
        "model" => body["model"],
        "choices" => [
          %{"message" => %{"role" => "assistant", "content" => "Hi from " <> body["model"]}}
        ],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2}
      })
    end)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")

    assert has_element?(
             view,
             "#lab-chat-model select[name='t[0][source]'] option[value='c:#{c.uuid}']",
             "Any model, no endpoint (Lab key)"
           )

    # Grouped by key: the connection's own group; the test endpoint keeps its own key.
    assert has_element?(
             view,
             "#lab-chat-model optgroup[label='Key: Lab key'] option[value='c:#{c.uuid}']"
           )

    assert has_element?(
             view,
             "#lab-chat-model optgroup[label='Other endpoints'] option[value='#{e.uuid}']"
           )

    # The model box starts empty for a new choice; then a model is picked.
    view
    |> form("#lab-chat-form", %{
      "t" => %{"0" => %{"source" => "c:" <> c.uuid}}
    })
    |> render_change()

    assert has_element?(view, "#lab-chat-model input[name='t[0][model]'][value='']")

    view
    |> form("#lab-chat-form", %{
      "t" => %{"0" => %{"source" => "c:" <> c.uuid, "model" => "z/free-pick"}},
      "message" => "Hi"
    })
    |> render_change()

    view |> form("#lab-chat-form") |> render_submit()
    assert_receive {:asked_model, "z/free-pick"}, 2_000

    [chat] = Experiments.list(kind: "chat")
    chat = wait_done(chat.uuid)
    assert [%{"connection_uuid" => cu, "model" => "z/free-pick"}] = chat.targets
    assert cu == c.uuid

    assert [%{endpoint_uuid: nil, endpoint_name: "Lab key", model: "z/free-pick"} = r] =
             chat.results

    assert %{"text" => "Hi from z/free-pick"} = Experiments.reply_to(r, 0)
    eu0 = e.uuid

    # In the header: picking an endpoint switches at once (its own model);
    # picking a connection waits, its model box empty, until a model is given.
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")

    view
    |> form("#lab-chat-form", %{"switch" => %{"source" => e.uuid, "model" => "z/free-pick"}})
    |> render_change()

    assert [%{endpoint_uuid: ^eu0, model: "x/model-a"}] = Experiments.get(chat.uuid).results

    view
    |> form("#lab-chat-form", %{"switch" => %{"source" => "c:" <> c.uuid, "model" => "x/model-a"}})
    |> render_change()

    assert has_element?(view, "#lab-chat-switch select option[value='c:#{c.uuid}'][selected]")
    assert has_element?(view, "#lab-chat-switch input[name='switch[model]'][value='']")
    assert [%{endpoint_uuid: ^eu0}] = Experiments.get(chat.uuid).results

    view
    |> form("#lab-chat-form", %{"switch" => %{"source" => "c:" <> c.uuid, "model" => "z/other"}})
    |> render_change()

    assert [%{endpoint_uuid: nil, model: "z/other"}] = Experiments.get(chat.uuid).results
    chat = Experiments.get(chat.uuid)

    # A connection without a model is not a choice yet; then back to an endpoint.
    assert {:error, :model_required} = Experiments.switch_model(chat, {:connection, c.uuid}, "")
    assert {:ok, chat} = Experiments.switch_model(chat, e.uuid, "")
    assert [%{endpoint_uuid: eu, model: "x/model-a"}] = chat.results
    assert eu == e.uuid
  end

  test "the header's model picker moves the chat to another model from the next message", %{
    conn: conn,
    endpoint: e
  } do
    {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})

    {:ok, chat} =
      Experiments.send_turn(chat, %{"text" => "One"},
        sync: true,
        call: fn _e, r, _t, _m -> {:ok, %{output: "from " <> r.model, model: r.model}} end
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    assert has_element?(view, "#lab-chat-switch", "x/model-a")
    b = fixture_endpoint(%{name: "Talker B", provider: "openrouter", model: "y/model-b"})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")

    view
    |> form("#lab-chat-form", %{"switch" => %{"source" => b.uuid}})
    |> render_change()

    chat = Experiments.get(chat.uuid)
    assert [%{model: "y/model-b"}] = chat.results
    assert [%{"model" => "y/model-b", "endpoint_uuid" => bu}] = chat.targets
    assert bu == b.uuid

    {:ok, chat} =
      Experiments.send_turn(chat, %{"text" => "Two"},
        sync: true,
        call: fn _e, r, _t, _m -> {:ok, %{output: "from " <> r.model, model: r.model}} end
      )

    [r] = chat.results
    assert %{"text" => "from x/model-a", "model" => "x/model-a"} = Experiments.reply_to(r, 0)
    assert %{"text" => "from y/model-b"} = Experiments.reply_to(r, 1)

    # The footer names the model of an earlier reply that differs.
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    assert has_element?(view, "#lab-chat-columns .chat-footer", "x/model-a")

    # Not while a message is being answered.
    Experiments.Experiment
    |> PhoenixKit.RepoHelper.repo().get(chat.uuid)
    |> Ecto.Changeset.change(status: "running")
    |> PhoenixKit.RepoHelper.repo().update!()

    assert {:error, :busy} = Experiments.switch_model(chat, e.uuid, "z/model-c")
  end

  test "typing does not move the chat off an endpoint that is no longer listed", %{
    conn: conn,
    endpoint: e
  } do
    fixture_endpoint(%{name: "Another", provider: "openrouter", model: "y/model-b"})
    {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})
    {:ok, _} = PhoenixKitAI.update_endpoint(e, %{enabled: false})

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")

    assert has_element?(
             view,
             "#lab-chat-switch option[selected][value='#{e.uuid}']",
             "No longer available"
           )

    # What the browser sends: the form with its selected options.
    view |> form("#lab-chat-form", %{"message" => "Hel"}) |> render_change()
    assert [%{model: "x/model-a", endpoint_uuid: uuid}] = Experiments.get(chat.uuid).results
    assert uuid == e.uuid
  end

  test "a title renamed elsewhere is not put back by typing a message", %{
    conn: conn,
    endpoint: e
  } do
    {:ok, chat} =
      Experiments.start_chat(%{label: "Old", targets: [%{endpoint_uuid: e.uuid}]})

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    {:ok, _} = Experiments.update_meta(chat, %{label: "Renamed"})

    view |> form("#lab-chat-form", %{"message" => "Hel"}) |> render_change()
    assert Experiments.get(chat.uuid).label == "Renamed"
  end

  test "New chat and back to the same chat keeps its title", %{conn: conn, endpoint: e} do
    {:ok, chat} =
      Experiments.start_chat(%{label: "Kept", targets: [%{endpoint_uuid: e.uuid}]})

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    render_click(view, "new", %{})
    render_patch(view, "/en/admin/ai/lab/chat/#{chat.uuid}")
    assert has_element?(view, "#lab-chat-head input[name='s[label]'][value='Kept']")

    view |> form("#lab-chat-form", %{"message" => "Hel"}) |> render_change()
    assert Experiments.get(chat.uuid).label == "Kept"
  end

  test "too many files at once says so", %{conn: conn} do
    # Nothing here may reach the real storage: it writes into priv/media.
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")

    files = for i <- 1..11, do: %{name: "#{i}.png", content: "x", type: "image/png"}
    file = file_input(view, "#lab-chat-form", :media, files)

    assert view |> form("#lab-chat-form") |> render_change(file) =~ "Too many files at once"
  end

  test "Auto: a text model asks for a picture with its tool and the picture model draws", %{
    conn: conn,
    endpoint: e
  } do
    Application.put_env(:phoenix_kit_ai, :experiment_files, MarkupFiles)
    Application.put_env(:phoenix_kit_ai, :markup_test_pid, self())
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :experiment_files) end)
    test_pid = self()
    png = Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 64::32, 32::32>>)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test_pid, {:asked, body})
      said = inspect(body["messages"])

      message =
        cond do
          # The picture model, asked on the chat path.
          body["modalities"] ->
            %{
              "role" => "assistant",
              "content" => "",
              "images" => [
                %{
                  "type" => "image_url",
                  "image_url" => %{"url" => "data:image/png;base64," <> png}
                }
              ]
            }

          said =~ "draw" ->
            %{
              "role" => "assistant",
              "content" => "Here you go.",
              "tool_calls" => [
                %{
                  "id" => "call_1",
                  "type" => "function",
                  "function" => %{
                    "name" => "make_picture",
                    "arguments" => JSON.encode!(%{"prompt" => "A red apple"})
                  }
                }
              ]
            }

          true ->
            %{"role" => "assistant", "content" => "Four."}
        end

      Req.Test.json(conn, %{
        "model" => body["model"],
        "choices" => [%{"message" => message}],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "cost" => 0.01}
      })
    end)

    {:ok, chat} =
      Experiments.start_chat(%{
        input: %{"reply" => "auto", "outputs" => ["text"]},
        targets: [%{endpoint_uuid: e.uuid}]
      })

    {:ok, chat} = Experiments.send_turn(chat, %{"text" => "What is 2+2?"}, sync: true)
    assert_receive {:asked, first}, 2_000
    assert [%{"function" => %{"name" => "make_picture"}}] = first["tools"]

    {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Please draw an apple"}, sync: true)
    assert_receive {:asked, _chat_call}, 2_000
    assert_receive {:asked, %{"model" => "google/gemini-2.5-flash-image"} = drawing}, 2_000
    assert drawing["modalities"] == ["image", "text"]

    [r] = chat.results
    assert %{"text" => "Four."} = Experiments.reply_to(r, 0)
    refute Map.has_key?(Experiments.reply_to(r, 0), "images")

    assert %{
             "text" => "Here you go.",
             "images" => [%{"kind" => "image"}],
             "drawn_by" => "google/gemini-2.5-flash-image"
           } = Experiments.reply_to(r, 1)

    # The model's side of the conversation keeps a note of what it drew,
    # and the picture's cost is the reply's too.
    assert Decimal.equal?(Decimal.new(Experiments.reply_to(r, 1)["cost"]), Decimal.new("0.02"))
    {:ok, _chat} = Experiments.send_turn(chat, %{"text" => "What colour was it?"}, sync: true)
    assert_receive {:asked, third}, 2_000
    assert inspect(third["messages"]) =~ "(I made a picture: A red apple)"

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat/#{chat.uuid}")
    assert has_element?(view, "#lab-chat-columns .chat-footer", "Text + Image")

    assert has_element?(
             view,
             "#lab-chat-columns .chat-footer",
             "drawn by google/gemini-2.5-flash-image"
           )
  end

  test "Auto: a picture model that answers in words, not a picture, has its cost on the reply", %{
    endpoint: e
  } do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test_pid, {:asked, body})

      message =
        if body["modalities"] do
          %{"role" => "assistant", "content" => "I would rather describe it: a red apple."}
        else
          %{
            "role" => "assistant",
            "content" => "",
            "tool_calls" => [
              %{
                "id" => "call_1",
                "type" => "function",
                "function" => %{
                  "name" => "make_picture",
                  "arguments" => JSON.encode!(%{"prompt" => "A red apple"})
                }
              }
            ]
          }
        end

      Req.Test.json(conn, %{
        "model" => body["model"],
        "choices" => [%{"message" => message}],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "cost" => 0.01}
      })
    end)

    {:ok, chat} =
      Experiments.start_chat(%{
        input: %{"reply" => "auto", "outputs" => ["text"]},
        targets: [%{endpoint_uuid: e.uuid}]
      })

    {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Please draw an apple"}, sync: true)
    assert_receive {:asked, _chat_call}, 2_000
    assert_receive {:asked, %{"modalities" => _}}, 2_000

    [r] = chat.results
    reply = Experiments.reply_to(r, 0)
    assert reply["picture_error"] == "The model returned no image"
    # The words were billed (the row is unparsed, with its cost): the chat
    # call's cost and the picture model's are the reply's.
    assert Decimal.equal?(Decimal.new(reply["cost"]), Decimal.new("0.02"))
  end

  test "a reply can be a picture, with words, from the conversation so far", %{conn: conn} do
    e = fixture_endpoint(%{name: "Painter", provider: "openrouter", model: "g/image-model"})
    Application.put_env(:phoenix_kit_ai, :experiment_files, MarkupFiles)
    Application.put_env(:phoenix_kit_ai, :markup_test_pid, self())
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :experiment_files) end)
    test_pid = self()

    # A PNG header of 640 × 480: enough for its size to be read.
    png =
      Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 640::32, 480::32>>)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test_pid, {:asked, conn.request_path, body})

      Req.Test.json(conn, %{
        "model" => body["model"],
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => "A red boat.",
              "images" => [
                %{
                  "type" => "image_url",
                  "image_url" => %{"url" => "data:image/png;base64," <> png}
                }
              ]
            }
          }
        ],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "cost" => 0.04}
      })
    end)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/chat")
    view |> element("#lab-chat-reply-as button", "Choose") |> render_click()
    view |> element("#lab-chat-reply-as button", "Image") |> render_click()
    assert render(view) =~ "Every reply is a picture"

    view
    |> form("#lab-chat-form", %{
      "t" => %{"0" => %{"source" => e.uuid}},
      "message" => "Paint a boat"
    })
    |> render_change()

    view |> form("#lab-chat-form") |> render_submit()

    # Text and Image on, on OpenRouter: the chat path, which answers with both.
    assert_receive {:asked, "/api/v1/chat/completions", body}, 2_000
    assert body["modalities"] == ["image", "text"]
    assert_receive {:stored, _name, "image/png", _bytes}, 2_000

    [chat] = Experiments.list(kind: "chat")
    chat = wait_done(chat.uuid)
    [r] = chat.results

    assert %{"text" => "A red boat.", "images" => [%{"kind" => "image"} = img]} =
             Experiments.reply_to(r, 0)

    # Its size is kept, so the page holds its place before it loads.
    assert %{"width" => 640, "height" => 480} = img
    assert has_element?(view, "#lab-chat-columns img.skeleton[width='427'][height='320']")

    # A click enlarges it over the page; Escape closes it.
    view |> element("#lab-chat-columns button[phx-click=lightbox]") |> render_click()
    assert has_element?(view, "#lab-lightbox img")
    assert has_element?(view, "#lab-lightbox a[download]")
    render_keydown(view, "lightbox_close", %{"key" => "Escape"})
    refute has_element?(view, "#lab-lightbox")

    # Only this site's addresses (or https) are shown in it.
    render_click(view, "lightbox", %{"src" => "javascript:alert(1)"})
    refute has_element?(view, "#lab-lightbox")

    # The second message carries the conversation so far.
    view |> form("#lab-chat-form", %{"message" => "Now make it blue"}) |> render_submit()
    assert_receive {:asked, _path, body2}, 2_000
    prompt = body2 |> inspect()
    assert prompt =~ "Person: Paint a boat"
    assert prompt =~ "You: A red boat."
    assert prompt =~ "Now make it blue"
    # No picture with it: the model's last picture is what it changes.
    assert [_text, %{"type" => "image_url"}] = List.last(body2["messages"])["content"]
    chat = wait_done(chat.uuid)

    # A message answered in words comes between: the picture is still found.
    {:ok, chat} =
      Experiments.send_turn(chat, %{"text" => "Nice"},
        sync: true,
        call: fn _e, _r, _t, _m -> {:ok, %{output: "Thanks."}} end
      )

    {:ok, _} = Experiments.send_turn(chat, %{"text" => "Make it green"}, sync: true)
    assert_receive {:asked, _path, body4}, 2_000
    assert [_text, %{"type" => "image_url"}] = List.last(body4["messages"])["content"]
  end

  test "a speaking model answers in its own voice, in one call" do
    exp_files = Application.get_env(:phoenix_kit_ai, :experiment_files)
    Application.put_env(:phoenix_kit_ai, :experiment_files, MarkupFiles)
    Application.put_env(:phoenix_kit_ai, :markup_test_pid, self())

    on_exit(fn ->
      if exp_files,
        do: Application.put_env(:phoenix_kit_ai, :experiment_files, exp_files),
        else: Application.delete_env(:phoenix_kit_ai, :experiment_files)
    end)

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test_pid, {:asked, body})
      audio = %{"data" => Base.encode64(<<1, 2, 3, 4>>), "transcript" => "Hi!"}

      Plug.Conn.send_resp(
        conn,
        200,
        "data: " <>
          JSON.encode!(%{"choices" => [%{"delta" => %{"audio" => audio}}]}) <>
          "\n\ndata: [DONE]\n\n"
      )
    end)

    e = fixture_endpoint(%{name: "Voice", provider: "openrouter", model: "openai/gpt-audio-mini"})

    {:ok, chat} =
      Experiments.start_chat(%{
        input: %{"outputs" => ["audio"], "system" => "Be cheerful."},
        targets: [%{"endpoint_uuid" => e.uuid, "model" => ""}]
      })

    {:ok, _} = Experiments.send_turn(chat, %{"text" => "Say hi"}, sync: true)

    assert_receive {:asked, body}, 2_000
    assert body["stream"] == true
    assert body["model"] == "openai/gpt-audio-mini"
    # Only one call: the model answers itself, nobody reads its words.
    refute_receive {:asked, _}, 200

    [r] = Experiments.get(chat.uuid).results
    assert %{"text" => "Hi!", "audio" => %{"kind" => "audio"}} = Experiments.reply_to(r, 0)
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
