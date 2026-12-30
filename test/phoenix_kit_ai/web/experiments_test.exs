defmodule PhoenixKitAI.Web.ExperimentsTest do
  @moduledoc """
  AI → Lab, the Compare tab: the composer, prompt templates, the history (open, star, search, delete),
  answers side by side with the JSON table, and an edited rerun showing the
  earlier answer.
  """
  use PhoenixKitAI.LiveCase

  alias PhoenixKit.Users.Roles

  alias PhoenixKit.Utils.Routes

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Experiments.Experiment
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  setup %{conn: conn} do
    owner = Fixtures.user_fixture()
    e = fixture_endpoint(%{name: "Rater"})
    {:ok, conn: put_test_scope(conn, Scope.for_user(owner)), endpoint: e, owner: owner}
  end

  defp fake(exp, r, _media) do
    {:ok,
     %{
       output: "#{r.model} says #{exp.input["message"]}",
       json: %{"artistic_value" => 7, "style" => "street"}
     }}
  end

  defp kept(e, attrs \\ %{}) do
    {:ok, exp} =
      Experiments.run(
        Map.merge(
          %{
            input: %{"message" => "Rate this", "mode" => "json"},
            targets: [%{endpoint_uuid: e.uuid}, %{endpoint_uuid: e.uuid, model: "g/other"}]
          },
          attrs
        ),
        sync: true,
        call: &fake/3
      )

    exp
  end

  test "a new page has the composer, the endpoint and an empty history", %{conn: conn} do
    {:ok, view, html} = live(conn, "/en/admin/ai/lab")
    assert html =~ "New run"
    assert html =~ "Nothing kept yet."
    assert has_element?(view, "#ai-lab-tabs a[aria-selected=true]", "One-shot")
    assert has_element?(view, "#experiment-title")
    assert has_element?(view, "select[name='t[0][source]'] option", "Rater")
  end

  test "running without a message or a file says so", %{conn: conn} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")
    html = view |> form("#experiment-form", %{"f" => %{"message" => ""}}) |> render_submit()
    assert html =~ "Write a message or add a file."
  end

  test "adding and removing models", %{conn: conn} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")
    view |> element("button", "Add a model") |> render_click()
    assert has_element?(view, "select[name='t[1][source]']")
    view |> element("button[phx-click=remove_target][phx-value-i='1']") |> render_click()
    refute has_element?(view, "select[name='t[1][source]']")
  end

  test "an experiment opens with its answers, the table and its settings", %{
    conn: conn,
    endpoint: e
  } do
    exp = kept(e, %{label: "Street shots"})
    {:ok, view, html} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")

    assert html =~ "Street shots"
    assert html =~ "g/other says Rate this"
    assert has_element?(view, "#experiment-results table th", "artistic_value")
    assert has_element?(view, "#experiment-results td", "street")
    assert has_element?(view, "input[name='t[1][model]'][value='g/other']")
    assert html =~ "Run again"
  end

  test "an edited rerun is a child that shows the earlier answer", %{conn: conn, endpoint: e} do
    exp = kept(e)

    {:ok, child} =
      Experiments.rerun(exp, %{"input" => %{"message" => "Rate again"}},
        sync: true,
        call: &fake/3
      )

    {:ok, view, html} = live(conn, "/en/admin/ai/lab/#{child.uuid}")

    assert html =~ "Open the earlier run"
    assert has_element?(view, "details summary", "Earlier answer")
    assert html =~ "says Rate this"
  end

  test "star, label, search and delete from the history", %{conn: conn, endpoint: e} do
    exp = kept(e)
    kept(e, %{input: %{"message" => "Something else"}})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")

    view |> element("#lab-item-#{exp.uuid} button[phx-click=star]") |> render_click()
    assert Experiments.get(exp.uuid).starred

    view
    |> form("#experiment-results form", %{"label" => "Keeper", "note" => "best"})
    |> render_submit()

    assert Experiments.get(exp.uuid).label == "Keeper"

    html = view |> form("form[phx-change=history_search]", %{"q" => "Keeper"}) |> render_change()
    assert html =~ "Keeper"
    refute html =~ "Something else"

    view |> element("#experiment-delete-keep") |> render_click()
    assert Experiments.get(exp.uuid) == nil
    assert_patch(view, Routes.path("/admin/ai/lab"))
  end

  test "an unknown experiment goes back to a new one", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
             live(conn, "/en/admin/ai/lab/#{UUIDv7.generate()}")

    assert to =~ "/admin/ai/lab"
    assert flash["error"] =~ "no longer exists"
  end

  test "Clean up deletes the person's own old unstarred items, when clicked", %{
    conn: conn,
    owner: owner
  } do
    old_at =
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(-100 * 86_400)
      |> NaiveDateTime.truncate(:second)

    insert = fn starred ->
      TestRepo.insert!(%Experiment{
        kind: "compose",
        user_uuid: owner.uuid,
        starred: starred,
        input: %{"message" => "old"},
        status: "done",
        inserted_at: old_at,
        updated_at: old_at
      })
    end

    old = insert.(false)
    starred = insert.(true)

    {:ok, view, _} = live(conn, "/en/admin/ai/lab")
    assert has_element?(view, "#lab-cleanup-form")
    # Opening the page deleted nothing.
    assert Experiments.get(old.uuid)

    html = view |> form("#lab-cleanup-form", %{"days" => "90"}) |> render_submit()
    assert html =~ "Deleted 1 item older than 90 days."

    refute Experiments.get(old.uuid)
    assert Experiments.get(starred.uuid)
  end

  test "an item's Delete menu offers keeping or trashing its files", %{conn: conn, endpoint: e} do
    exp = kept(e)
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert has_element?(view, "#experiment-delete-keep", "Delete, keep its files")

    assert has_element?(
             view,
             "#experiment-delete-files[phx-value-files=true]",
             "Delete with its files"
           )

    view |> element("#experiment-delete-files") |> render_click()
    refute Experiments.get(exp.uuid)
  end

  test "junk event parameters do not crash the page", %{conn: conn} do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")
    render_click(view, "remove_target", %{"i" => "junk"})
    render_click(view, "remove_attachment", %{"i" => "-1x"})
    render_change(view, "change", %{"f" => "42", "t" => "x"})
    render_change(view, "change", %{"t" => %{"abc" => %{"model" => 1}}})
    render_click(view, "star", %{"uuid" => "bad"})
    render_click(view, "delete", %{"uuid" => "bad"})
    render_click(view, "cancel_upload", %{"ref" => "nope"})
    render_click(view, "remove_attachment", %{"i" => %{}})
    render_change(view, "change", %{"f" => %{"system" => %{"x" => 1}, "message" => ["a"]}})
    render_click(view, "set_mode", %{"mode" => "nonsense"})
    assert render(view) =~ "New run"
  end

  test "the submitted model is used even when the change event has not arrived", %{conn: conn} do
    # A model is typed only for a connection: an endpoint's is its own.
    c = seed_openrouter_connection("Lab key")
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")

    view
    |> form("#experiment-form", %{"t" => %{"0" => %{"source" => "c:" <> c.uuid}}})
    |> render_change()

    # The stand-in call is the page's own default; only check what is saved.
    view
    |> form("#experiment-form", %{
      "f" => %{"message" => "hi"},
      "t" => %{"0" => %{"source" => "c:" <> c.uuid, "model" => "typed/at-the-last-moment"}}
    })
    |> render_submit()

    [exp | _] = Experiments.list()
    assert [%{"model" => "typed/at-the-last-moment"}] = exp.targets
  end

  test "someone without ai.view_usage sees only their own experiments", %{endpoint: e} do
    other = Fixtures.user_fixture()
    mine = kept(e, %{label: "Owner's"})

    {:ok, _} = Roles.assign_role(other, "Admin")
    conn = build_conn() |> put_test_scope(Scope.for_user(other))
    {:ok, _view, html} = live(conn, "/en/admin/ai/lab")
    refute html =~ "Owner's"

    assert {:error, {:live_redirect, _}} = live(conn, "/en/admin/ai/lab/#{mine.uuid}")
  end

  test "a saved prompt fills the message, asks for its variables, and is kept to edit", %{
    conn: conn,
    endpoint: e
  } do
    prompt =
      fixture_prompt(%{
        content: "Rate {{Subject}} for {{Use}}",
        system_prompt: "You judge {{Use}}."
      })

    {:ok, view, _} = live(conn, "/en/admin/ai/lab")

    view |> form("#experiment-form", %{"f" => %{"prompt_uuid" => prompt.uuid}}) |> render_change()
    assert view |> element("#experiment-message") |> render() =~ "Rate {{Subject}} for {{Use}}"
    assert has_element?(view, "#experiment-variables input[name='v[Subject]']")
    assert has_element?(view, "#experiment-variables input[name='v[Use]']")

    view
    |> form("#experiment-form", %{
      "f" => %{"prompt_uuid" => prompt.uuid},
      "v" => %{"Subject" => "this photo", "Use" => "a magazine"},
      "t" => %{"0" => %{"source" => e.uuid, "model" => ""}}
    })
    |> render_submit()

    [exp | _] = Experiments.list()
    assert exp.input["message"] == "Rate this photo for a magazine"
    assert exp.input["system"] == "You judge a magazine."

    assert %{
             "prompt_uuid" => uuid,
             "message" => "Rate {{Subject}} for {{Use}}",
             "variables" => %{"Subject" => "this photo", "Use" => "a magazine"}
           } = exp.input["template"]

    assert uuid == prompt.uuid
    assert PhoenixKitAI.get_prompt(prompt.uuid).usage_count == 1

    # Reopened, it is the template and its values again, ready to edit.
    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert view |> element("#experiment-message") |> render() =~ "Rate {{Subject}} for {{Use}}"
    assert view |> element("input[name='v[Subject]']") |> render() =~ ~s(value="this photo")
  end

  test "the message box has no dictation button (the system's own dictation does that)", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")
    refute has_element?(view, ~s([phx-hook="PhoenixKitAIDictate"]))
    assert has_element?(view, "button", "Attach a recording")
  end

  test "the old addresses still open the composer", %{conn: conn} do
    for path <- ["/en/admin/ai/experiments", "/en/admin/ai/playground"] do
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#experiment-form")
    end
  end

  test "outputs switch on in any mix; JSON and scores are text alone", %{conn: conn} do
    e = fixture_endpoint(%{name: "Speaker", model: "openai/gpt-audio-mini"})
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")

    for out <- ~w(text image audio),
        do: assert(has_element?(view, "#experiment-answer-as button[phx-value-output=#{out}]"))

    assert has_element?(view, "button[phx-value-output=text][aria-pressed=true]")
    refute has_element?(view, "button[phx-value-mode=transcript]")

    # All three at once.
    view |> element("button[phx-value-output=image]") |> render_click()
    view |> element("button[phx-value-output=audio]") |> render_click()

    for out <- ~w(text image audio),
        do: assert(has_element?(view, "button[phx-value-output=#{out}][aria-pressed=true]"))

    assert render(view) =~ "without, it makes a new one"
    assert has_element?(view, "select[name='f[voice_model]']")

    # JSON does not mix with them: it is greyed out, and choosing nothing changes.
    assert has_element?(view, "button[phx-value-mode=json][disabled]")
    render_click(view, "set_mode", %{"mode" => "json"})
    assert has_element?(view, "button[phx-value-mode=text][aria-pressed=true]")
    assert has_element?(view, "button[phx-value-output=image][aria-pressed=true]")

    # With them off, JSON may be chosen, and then they are greyed out instead.
    view |> element("button[phx-value-output=image]") |> render_click()
    view |> element("button[phx-value-output=audio]") |> render_click()
    view |> element("button[phx-value-mode=json]") |> render_click()
    assert has_element?(view, "button[phx-value-output=image][disabled]")
    render_click(view, "toggle_output", %{"output" => "image"})
    assert has_element?(view, "button[phx-value-mode=json][aria-pressed=true]")
    view |> element("button[phx-value-mode=text]") |> render_click()

    view |> element("button[phx-value-output=audio]") |> render_click()

    # The last one on stays on.
    view |> element("button[phx-value-output=text]") |> render_click()
    view |> element("button[phx-value-output=audio]") |> render_click()
    assert has_element?(view, "button[phx-value-output=audio][aria-pressed=true]")

    view
    |> form("#experiment-form", %{
      "f" => %{"message" => "Hello there", "voice" => "alloy"},
      "t" => %{"0" => %{"source" => e.uuid}}
    })
    |> render_submit()

    [exp | _] = Experiments.list()
    assert %{"mode" => "text", "outputs" => ["audio"], "voice" => "alloy"} = exp.input

    {:ok, reopened, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert has_element?(reopened, "button[phx-value-output=audio][aria-pressed=true]")
    assert has_element?(reopened, "button[phx-value-output=text][aria-pressed=false]")
  end

  test "an answer that could not be spoken says why", %{conn: conn, endpoint: e} do
    {:ok, exp} =
      Experiments.run(
        %{
          input: %{"message" => "Hi", "outputs" => ["text", "audio"]},
          targets: [%{endpoint_uuid: e.uuid}]
        },
        sync: true,
        call: fn _e, _r, _m ->
          {:ok, %{output: "Hello", json: %{"audio_error" => "No credits"}}}
        end
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert render(view) =~ "Not spoken: No credits"
  end

  test "an older transcript run reopens with its own format", %{conn: conn, endpoint: e} do
    {:ok, exp} =
      Experiments.run(
        %{
          input: %{"message" => "names", "mode" => "transcript", "language" => "et"},
          targets: [%{endpoint_uuid: e.uuid}]
        },
        sync: true,
        call: fn _e, _r, _m -> {:ok, %{output: "tere"}} end
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert has_element?(view, "button[phx-value-mode=transcript][aria-pressed=true]")
    assert has_element?(view, "input[name='f[language]'][value=et]")
  end

  test "a spoken answer shows a player", %{conn: conn, endpoint: e} do
    {:ok, exp} =
      Experiments.run(
        %{input: %{"message" => "Hi", "mode" => "audio"}, targets: [%{endpoint_uuid: e.uuid}]},
        sync: true,
        call: fn _e, _r, _m ->
          {:ok, %{json: %{"audio" => [%{"file_uuid" => UUIDv7.generate(), "kind" => "audio"}]}}}
        end
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert has_element?(view, "#experiment-results audio[controls]")
  end

  test "an image answer shows its pictures", %{conn: conn, endpoint: e} do
    {:ok, exp} =
      Experiments.run(
        %{
          input: %{"message" => "A bicycle", "mode" => "image"},
          targets: [%{endpoint_uuid: e.uuid}]
        },
        sync: true,
        call: fn _exp, _r, _media ->
          {:ok,
           %{json: %{"images" => [%{"url" => "https://img.example/a.png", "kind" => "image"}]}}}
        end
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    assert has_element?(view, ~s(#experiment-results img[src="https://img.example/a.png"]))
  end

  test "JSON and Scores start from an example to edit; Custom sends its format", %{
    conn: conn,
    endpoint: e
  } do
    {:ok, view, _} = live(conn, "/en/admin/ai/lab")

    view |> element("button[phx-value-mode=json]") |> render_click()
    assert render(view) =~ "artistic_value"

    view |> element("button[phx-value-mode=judge]") |> render_click()
    assert render(view) =~ "Composition: Framing"

    view |> element("button[phx-value-mode=custom]") |> render_click()

    html =
      view
      |> form("#experiment-form", %{"f" => %{"message" => "Hi", "format" => ""}})
      |> render_submit()

    assert html =~ "Describe the answer format"

    view
    |> form("#experiment-form", %{
      "f" => %{"message" => "Hi", "format" => "Answer only in Morse code", "label" => "Morse"},
      "t" => %{"0" => %{"source" => e.uuid, "model" => ""}}
    })
    |> render_submit()

    [exp | _] = Experiments.list()
    assert exp.label == "Morse"
    assert %{"mode" => "custom", "format" => "Answer only in Morse code"} = exp.input
  end

  test "the history lists this tab's items; All lists runs and chats", %{conn: conn, endpoint: e} do
    run = kept(e, %{label: "A run"})
    {:ok, chat} = Experiments.start_chat(%{label: "A chat", targets: [%{endpoint_uuid: e.uuid}]})

    {:ok, view, _} = live(conn, "/en/admin/ai/lab")
    assert has_element?(view, "#lab-item-#{run.uuid}")
    refute has_element?(view, "#lab-item-#{chat.uuid}")

    view |> element("#lab-history-all") |> render_click()
    assert has_element?(view, "#lab-item-#{chat.uuid} a[href$='/lab/chat/#{chat.uuid}']")
  end

  test "a chat's address on the Compare tab goes to the Chat tab", %{conn: conn, endpoint: e} do
    {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})

    assert {:error, {:live_redirect, %{to: to}}} =
             live(conn, "/en/admin/ai/lab/#{chat.uuid}")

    assert to =~ "/admin/ai/lab/chat/#{chat.uuid}"
  end
end
