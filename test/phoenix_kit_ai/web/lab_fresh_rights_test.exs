defmodule PhoenixKitAI.Web.LabFreshRightsTest do
  @moduledoc """
  A manager's right to change other people's Lab items (`ai.manage`) is
  checked again at every write, against the session as it is now: taken
  away while a Lab page is open, it stops the next write, before the
  scope-change notice reaches the page.
  """
  use PhoenixKitAI.LiveCase, async: false

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.{Permissions, Roles}
  alias PhoenixKitAI.Experiments

  setup %{conn: conn} do
    PhoenixKitAI.enable_system()
    # Its permission keys are known only while the module is registered.
    :ok = PhoenixKit.ModuleRegistry.register(PhoenixKitAI)
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 500, "{}") end)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)

    _first = Fixtures.user_fixture()
    author = Fixtures.user_fixture()
    manager = Fixtures.user_fixture()
    {:ok, role} = Roles.create_role(%{name: "Lab manager #{System.unique_integer([:positive])}"})
    {:ok, _} = Roles.assign_role(manager, role.name)
    :ok = Permissions.set_permissions(role.uuid, ["ai", "ai.view_usage", "ai.manage"])

    {:ok, conn: put_test_scope(conn, Scope.for_user(manager)), author: author, role: role}
  end

  defp revoke_manage(role),
    do: :ok = Permissions.set_permissions(role.uuid, ["ai", "ai.view_usage"])

  test "One-shot: a run of someone else's is not deleted once ai.manage is gone", %{
    conn: conn,
    author: author,
    role: role
  } do
    e = fixture_endpoint(%{name: "Rater"})

    {:ok, exp} =
      Experiments.run(
        %{input: %{"message" => "Rate this"}, targets: [%{endpoint_uuid: e.uuid}]},
        sync: true,
        user_uuid: author.uuid,
        call: fn _exp, _r, _media -> {:ok, %{output: "fine"}} end
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/#{exp.uuid}")
    revoke_manage(role)

    render_click(view, "delete", %{"uuid" => exp.uuid})
    assert Experiments.get(exp.uuid)
  end

  test "Live call: someone else's call is not renamed once ai.manage is gone", %{
    conn: conn,
    author: author,
    role: role
  } do
    endpoint = fixture_endpoint(%{provider: "xai", model: "grok-4", api_key: "xai-key"})

    {:ok, item} =
      Experiments.start_live(%{targets: [%{endpoint_uuid: endpoint.uuid}], label: "Theirs"},
        user_uuid: author.uuid
      )

    {:ok, view, _} = live(conn, "/en/admin/ai/lab/live/#{item.uuid}")
    talk = find_live_child(view, "live-talk-#{item.uuid}")

    # While the right holds, the manager renames it.
    talk |> element("#live-talk") |> render_change(%{"s" => %{"label" => "Renamed"}})
    assert Experiments.get(item.uuid).label == "Renamed"

    revoke_manage(role)

    talk |> element("#live-talk") |> render_change(%{"s" => %{"label" => "Mine now"}})
    assert Experiments.get(item.uuid).label == "Renamed"
    assert render_click(talk, "start", %{}) =~ "Only the person who started this chat"
  end
end
