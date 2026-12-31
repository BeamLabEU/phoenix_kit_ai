defmodule PhoenixKitAI.Web.GeneralReviewFixesTest do
  @moduledoc """
  Page fixes from a general review of the module: Manual order on the
  Endpoints list, the Usage tab's live refresh, the Prompts list past its
  last page, and the Reviews page's Enter key and load failure.
  """

  use PhoenixKitAI.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitAI.{Endpoint, Review, Reviews}
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  describe "Endpoints, Manual order" do
    test "is always ascending, whatever direction the URL or the list had", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints?sort=sort_order&dir=desc")
      assert assigns(view).sort_dir == :asc

      # Picked from the default list (newest first): the direction is not
      # carried over, and the selector hides its direction button in Manual.
      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints")
      assert assigns(view).sort_dir == :desc
      render_hook(view, "sort_form", %{"sort_by" => "sort_order"})
      assert assert_patch(view) =~ "sort=sort_order&dir=asc"
      assert assigns(view).sort_dir == :asc
    end

    test "a row dragged to the top is first after the reload", %{conn: conn} do
      conn = put_test_scope(conn, scope_with([], ["Owner"]))
      a = fixture_endpoint(name: "Order A")
      b = fixture_endpoint(name: "Order B")
      :ok = PhoenixKitAI.reorder_endpoints([a.uuid, b.uuid])

      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints?sort=sort_order&dir=desc")

      render_hook(view, "reorder_endpoints", %{
        "ordered_ids" => [b.uuid, a.uuid],
        "moved_id" => b.uuid
      })

      assert [b.uuid, a.uuid] == Enum.map(assigns(view).endpoints, & &1.uuid)
    end

    test "shows every endpoint on one page, so a drag never ties with another page's rows",
         %{conn: conn} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      rows =
        for i <- 1..23 do
          %{
            uuid: UUIDv7.generate(),
            name: "Many #{i} #{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "a/b",
            api_key: "sk-test",
            sort_order: i,
            inserted_at: now,
            updated_at: now
          }
        end

      {23, _} = TestRepo.insert_all(Endpoint, rows)

      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints?sort=sort_order&dir=asc&page=2")
      assert length(assigns(view).endpoints) == 23
      assert assigns(view).endpoints_page == 1
      refute has_element?(view, "button[phx-click='goto_page']")

      # Any other order still pages.
      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints?sort=name&dir=asc")
      assert length(assigns(view).endpoints) == 20
      assert has_element?(view, "button[phx-click='goto_page']")
    end
  end

  describe "Endpoints, core components" do
    test "the table body with drag is another element than the one without", %{conn: conn} do
      conn = put_test_scope(conn, scope_with([], ["Owner"]))
      _ = fixture_endpoint()

      # LiveView 1.1's client mounts no hook that a patch adds to an element
      # it keeps: under one id, drag would be dead until a reload.
      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints?sort=name&dir=asc")
      refute has_element?(view, "#ai-endpoints-tbody")
      refute has_element?(view, "tbody[phx-hook]")

      render_hook(view, "sort_form", %{"sort_by" => "sort_order"})
      assert has_element?(view, "tbody#ai-endpoints-tbody[phx-hook=SortableGrid]")
    end

    test "the pager reaches the last page from the first", %{conn: conn} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      rows =
        for i <- 1..141 do
          %{
            uuid: UUIDv7.generate(),
            name: "Paged #{i} #{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "a/b",
            api_key: "sk-test",
            inserted_at: now,
            updated_at: now
          }
        end

      {141, _} = TestRepo.insert_all(Endpoint, rows)
      last = ceil(TestRepo.aggregate(Endpoint, :count) / 20)

      {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints?sort=name&dir=asc")
      assert has_element?(view, "button[phx-click='goto_page'][phx-value-page='#{last}']")
    end
  end

  describe "Usage tab" do
    test "a live refresh keeps the rows brought in with Load more", %{conn: conn} do
      ep = fixture_endpoint()

      for _ <- 1..25 do
        {:ok, _} =
          PhoenixKitAI.create_request(%{
            endpoint_uuid: ep.uuid,
            endpoint_name: ep.name,
            model: "m",
            status: "success"
          })
      end

      {:ok, view, _html} = live(conn, "/en/admin/ai/usage")
      assert render_hook(view, "load_more_requests", %{}) =~ "Showing 25 of 25 requests"

      {:ok, _} =
        PhoenixKitAI.create_request(%{endpoint_uuid: ep.uuid, model: "m", status: "success"})

      send(view.pid, :refresh_usage)
      assert render(view) =~ "Showing 26 of 26 requests"
      assert assigns(view).usage_page == 2
    end
  end

  describe "Endpoints list" do
    test "a page past the end shows the last page with rows, not the first-run state",
         %{conn: conn} do
      for i <- 1..21, do: fixture_endpoint(name: "Past #{i}")

      {:ok, view, html} = live(conn, "/en/admin/ai/endpoints?page=5")
      refute html =~ "No Endpoints Yet"
      assert assigns(view).endpoints_page == 2
      assert length(assigns(view).endpoints) == 1
    end
  end

  describe "Prompts list" do
    test "a page past the end shows the last page with rows, not the first-run state",
         %{conn: conn} do
      for i <- 1..21, do: fixture_prompt(name: "Paged #{i} #{System.unique_integer([:positive])}")

      {:ok, view, html} = live(conn, "/en/admin/ai/prompts?page=5")
      refute html =~ "No Prompts Yet"
      assert assigns(view).prompts_page == 2
      assert length(assigns(view).prompts) == 1
    end

    test "deleting the only row of the last page goes back a page", %{conn: conn} do
      conn = put_test_scope(conn, scope_with([], ["Owner"]))
      for i <- 1..21, do: fixture_prompt(name: "Del #{i} #{System.unique_integer([:positive])}")

      {:ok, view, _html} = live(conn, "/en/admin/ai/prompts?page=2")
      [last] = assigns(view).prompts

      html = render_hook(view, "delete_prompt", %{"uuid" => last.uuid})

      refute html =~ "No Prompts Yet"
      assert assigns(view).prompts_page == 1
      assert length(assigns(view).prompts) == 20
    end

    test "no prompts at all is still the first-run state", %{conn: conn} do
      TestRepo.delete_all(from(p in PhoenixKitAI.Prompt))
      {:ok, _view, html} = live(conn, "/en/admin/ai/prompts")
      assert html =~ "No Prompts Yet"
    end
  end

  describe "Reviews" do
    setup do
      :ok = PhoenixKit.ModuleRegistry.register(PhoenixKitAI)
      on_exit(fn -> PhoenixKit.ModuleRegistry.unregister(PhoenixKitAI) end)
      # The first user is the Owner.
      {:ok, owner: Fixtures.user_fixture()}
    end

    defp open(conn, user, query \\ "") do
      {:ok, view, _html} =
        conn |> put_test_scope(Scope.for_user(user)) |> live("/en/admin/ai/reviews" <> query)

      view
    end

    test "Enter in the note field decides nothing: the form's first submit button is disabled",
         %{conn: conn, owner: owner} do
      {:ok, r} = Reviews.create(%{kind: "listing_text", subject_id: "7", payload: %{"t" => "Hi"}})
      view = open(conn, owner)

      # The browser submits a form on Enter with its first submit button, and
      # does nothing when that button is disabled.
      html = view |> element("#ai-review-form-#{r.uuid}") |> render()
      [first | _] = Regex.scan(~r/<button[^>]*type="submit"[^>]*>/, html)
      assert hd(first) =~ "disabled"
      refute hd(first) =~ ~s(name="decision")

      # A submit that names no decision changes nothing either.
      view |> form("#ai-review-form-#{r.uuid}", %{"note" => "no"}) |> render_submit()
      assert TestRepo.get!(Review, r.uuid).status == "pending"
    end

    test "a list that cannot be read says so instead of looking like an empty queue",
         %{conn: conn, owner: owner} do
      # A NUL character in the kind filter: PostgreSQL refuses the query.
      view = open(conn, owner, "?kind=a%00b")

      assert has_element?(view, "#ai-reviews-load-error")
      refute has_element?(view, "#ai-reviews-empty")

      # A good load clears it.
      view = open(conn, owner)
      refute has_element?(view, "#ai-reviews-load-error")
      assert has_element?(view, "#ai-reviews-empty")
    end
  end
end
