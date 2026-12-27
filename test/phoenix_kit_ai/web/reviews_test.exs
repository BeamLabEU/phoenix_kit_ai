defmodule PhoenixKitAI.Web.ReviewsTest do
  @moduledoc """
  AI → Reviews: the list for every `ai` holder, deciding only with
  `ai.manage` (checked per event), a handler's refusal shown, not hidden.
  """

  use PhoenixKitAI.LiveCase

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.{Permissions, Roles}
  alias PhoenixKitAI.{Review, Reviews}
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  setup do
    # `ai.manage` counts only while the module is registered (core's
    # `Permissions.feature_enabled?/1`), as on the Tasks page's tests.
    :ok = PhoenixKit.ModuleRegistry.register(PhoenixKitAI)
    on_exit(fn -> PhoenixKit.ModuleRegistry.unregister(PhoenixKitAI) end)

    # The first user is the Owner.
    owner = Fixtures.user_fixture()
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :review_handlers) end)
    {:ok, owner: owner}
  end

  defp admin(keys) do
    user = Fixtures.user_fixture()
    {:ok, _} = Roles.assign_role(user, "Admin")
    %{uuid: role_uuid} = Roles.get_role_by_name("Admin")
    :ok = Permissions.set_permissions(role_uuid, keys)
    {user, role_uuid}
  end

  defp open(conn, user, query \\ "") do
    {:ok, view, _html} =
      conn |> put_test_scope(Scope.for_user(user)) |> live("/en/admin/ai/reviews" <> query)

    view
  end

  defp review(attrs \\ %{}) do
    {:ok, review} =
      Reviews.create(
        Map.merge(%{kind: "listing_text", subject_id: "7", payload: %{"t" => "Hi"}}, attrs)
      )

    review
  end

  test "ai.review alone may decide; ai alone may only look", %{conn: conn} do
    {reviewer, _} = admin(["ai", "ai.review"])
    r = review()
    view = open(conn, reviewer)
    assert has_element?(view, "#ai-review-form-#{r.uuid}")

    view
    |> form("#ai-review-form-#{r.uuid}", %{"note" => ""})
    |> render_submit(%{"decision" => "rejected"})

    assert TestRepo.get!(Review, r.uuid).status == "rejected"
    assert TestRepo.get!(Review, r.uuid).decided_by_uuid == reviewer.uuid

    {viewer, _} = admin(["ai"])
    other = review()
    view = open(conn, viewer)
    refute has_element?(view, "#ai-review-form-#{other.uuid}")
    assert has_element?(view, "#ai-reviews-read-only")
    assert {:error, :forbidden} = Reviews.confirm(other, scope: Scope.for_user(viewer))
  end

  test "ai.review is a declared, translated sub-permission" do
    keys = Enum.map(PhoenixKitAI.permission_metadata().sub_permissions, & &1.key)
    assert "review" in keys
    assert "Decide AI reviews" in PhoenixKitAI.translatable_labels()
  end

  test "an Owner sees pending reviews and confirms one with a note", %{conn: conn, owner: owner} do
    r = review()
    view = open(conn, owner)

    assert has_element?(view, "#ai-review-#{r.uuid}[data-status=pending]")
    assert has_element?(view, "#ai-review-#{r.uuid} [data-summary]", "t: Hi")

    view
    |> form("#ai-review-form-#{r.uuid}", %{"note" => "fine"})
    |> render_submit(%{"decision" => "confirmed"})

    assert render(view) =~ "Review confirmed"

    assert %Review{status: "confirmed", decision_note: "fine", decided_by_uuid: by} =
             TestRepo.get!(Review, r.uuid)

    assert by == owner.uuid
    # Gone from the pending list, there under "confirmed".
    refute has_element?(view, "#ai-review-#{r.uuid}")
    view = open(conn, owner, "?status=confirmed")
    assert has_element?(view, "#ai-review-#{r.uuid}[data-status=confirmed]")
  end

  test "without ai.manage the list is read-only and a decision is refused", %{conn: conn} do
    r = review()
    {user, _role} = admin(["ai"])
    view = open(conn, user)

    assert has_element?(view, "#ai-reviews-read-only")
    assert has_element?(view, "#ai-review-#{r.uuid}")
    refute has_element?(view, "#ai-review-form-#{r.uuid}")

    assert render_hook(view, "decide", %{"uuid" => r.uuid, "decision" => "confirmed"}) =~
             "You may not decide AI reviews"

    assert TestRepo.get!(Review, r.uuid).status == "pending"
  end

  test "a permission taken away while the page is open is refused at the next event", %{
    conn: conn
  } do
    r = review()
    {user, role_uuid} = admin(["ai", "ai.manage"])
    view = open(conn, user)
    assert has_element?(view, "#ai-review-form-#{r.uuid}")

    :ok = Permissions.set_permissions(role_uuid, ["ai"])

    assert render_hook(view, "decide", %{"uuid" => r.uuid, "decision" => "rejected"}) =~
             "You may not decide AI reviews"

    assert TestRepo.get!(Review, r.uuid).status == "pending"
  end

  defmodule RefusingHandler do
    @moduledoc false
    def on_decide(_review), do: {:error, :not_now}
    def summary(review), do: "Listing #{review.subject_id}"
  end

  test "a handler that refuses leaves the review pending, and its summary is shown",
       %{conn: conn, owner: owner} do
    Application.put_env(:phoenix_kit_ai, :review_handlers, %{"listing_text" => RefusingHandler})
    r = review()
    view = open(conn, owner)
    assert has_element?(view, "#ai-review-#{r.uuid} [data-summary]", "Listing 7")

    assert render_hook(view, "decide", %{"uuid" => r.uuid, "decision" => "confirmed"}) =~
             "could not apply this decision"

    assert TestRepo.get!(Review, r.uuid).status == "pending"
  end

  test "a review decided elsewhere is answered as already decided", %{conn: conn, owner: owner} do
    r = review()
    view = open(conn, owner)
    {:ok, _} = Reviews.reject(r)

    assert render_hook(view, "decide", %{"uuid" => r.uuid, "decision" => "confirmed"}) =~
             "already been decided"
  end

  test "filters by kind", %{conn: conn, owner: owner} do
    a = review()
    b = review(%{kind: "other_kind"})
    view = open(conn, owner, "?kind=other_kind")
    assert has_element?(view, "#ai-review-#{b.uuid}")
    refute has_element?(view, "#ai-review-#{a.uuid}")
  end

  defp cursor_of(html) do
    case Regex.run(~r/data-cursor="([^"]*)"/, html) do
      [_, cursor] -> cursor
      _ -> nil
    end
  end

  describe "past the first page" do
    test "Load more shows the next reviews, and the count follows", %{conn: conn, owner: owner} do
      reviews = for i <- 1..55, do: review(%{subject_id: "s#{i}"})
      view = open(conn, owner)

      assert has_element?(view, "#ai-review-#{hd(reviews).uuid}")
      refute has_element?(view, "#ai-review-#{List.last(reviews).uuid}")
      assert has_element?(view, "#ai-reviews-load-more", "Showing 50 of 55 reviews")

      view |> element("#ai-reviews-load-more button") |> render_click()

      for r <- reviews, do: assert(has_element?(view, "#ai-review-#{r.uuid}"))
      assert has_element?(view, "#ai-reviews-load-more", "Showing 55 of 55 reviews")
      refute has_element?(view, "#ai-reviews-load-more button")
    end

    # Every reload reads the list again from the top: the page keeps what a
    # row shows, never the payload itself (which can carry megabytes).
    test "the page does not keep the payloads it shows", %{conn: conn, owner: owner} do
      r = review(%{payload: %{"a" => "Blue chair", "frames" => String.duplicate("x", 50_000)}})
      view = open(conn, owner)

      assert has_element?(view, "#ai-review-#{r.uuid} details[data-payload] pre", "Blue chair")
      %{socket: %{assigns: %{reviews: rows}}} = :sys.get_state(view.pid)
      assert [%{review: %Review{payload: nil, metadata: nil}}] = rows
    end

    test "the list stops at its ceiling and says so", %{conn: conn, owner: owner} do
      now = DateTime.utc_now()

      rows =
        for i <- 1..1001 do
          %{
            uuid: UUIDv7.generate(),
            kind: "listing_text",
            subject_id: "c#{i}",
            payload: %{"t" => "Hi"},
            status: "pending",
            metadata: %{},
            inserted_at: now,
            updated_at: now
          }
        end

      {1001, _} = TestRepo.insert_all(Review, rows)
      view = open(conn, owner)
      for _ <- 1..25, do: render_hook(view, "load_more", %{})

      %{socket: %{assigns: %{reviews: shown}}} = :sys.get_state(view.pid)
      assert length(shown) == 1000
      assert has_element?(view, "#ai-reviews-capped", "1,000 of 1,001")
    end

    test "a filter change starts again at the first page", %{conn: conn, owner: owner} do
      for i <- 1..55, do: review(%{subject_id: "s#{i}"})
      view = open(conn, owner)
      render_hook(view, "load_more", %{})
      assert has_element?(view, "#ai-reviews-load-more", "Showing 55 of 55")

      view |> element("#ai-reviews-filter-all") |> render_click()
      assert has_element?(view, "#ai-reviews-load-more", "Showing 50 of 55")
    end

    test "the scroll cursor changes with the filter, so the next list loads on its own", %{
      conn: conn,
      owner: owner
    } do
      for i <- 1..55, do: review(%{subject_id: "s#{i}"})
      view = open(conn, owner)
      cursor = fn -> view |> element("#ai-reviews-load-more") |> render() |> cursor_of() end
      pending = cursor.()
      assert is_binary(pending)

      view |> element("#ai-reviews-filter-all") |> render_click()
      assert cursor.() != pending
    end
  end

  describe "the summary without a handler" do
    test "shows the top-level fields as lines and the whole payload on demand",
         %{conn: conn, owner: owner} do
      r = review(%{payload: %{"title" => "Blue chair", "tags" => ["a", "b"], "n" => 3}})
      view = open(conn, owner)

      summary = view |> element("#ai-review-#{r.uuid} [data-summary]") |> render()
      assert summary =~ "n: 3\ntags: [&quot;a&quot;,&quot;b&quot;]\ntitle: Blue chair"
      assert has_element?(view, "#ai-review-#{r.uuid} details[data-payload] pre", "Blue chair")
    end

    # A re-render (a new review, the next page, a decision) must leave an
    # opened payload open: the browser keeps `open`, the patch ignores it.
    test "the payload disclosure keeps its open state across re-renders",
         %{conn: conn, owner: owner} do
      r = review(%{payload: %{"title" => "Blue chair"}})
      view = open(conn, owner)

      html = view |> element("#ai-review-payload-#{r.uuid}") |> render()
      assert html =~ "phx-mounted"
      assert html =~ "ignore_attrs"
      assert html =~ "&quot;open&quot;"
    end

    test "payload_summary/1 cuts long values and counts the fields it leaves out" do
      alias PhoenixKitAI.Web.Reviews, as: Page

      long = String.duplicate("x", 300)
      text = Page.payload_summary(%{"a" => long, "b" => nil, "c" => %{"d" => true}})
      [a, b, c] = String.split(text, "\n")
      assert a == "a: " <> String.duplicate("x", 200) <> "…"
      assert b == "b: —"
      assert c == ~s(c: {"d":true})

      many = Map.new(1..10, fn i -> {"k#{String.pad_leading("#{i}", 2, "0")}", i} end)
      lines = many |> Page.payload_summary() |> String.split("\n")
      assert length(lines) == 9
      assert hd(lines) == "k01: 1"
      assert List.last(lines) == "…and 2 more fields"

      # Shapes a stored (JSON) payload never has still render, not crash.
      assert Page.payload_summary(%{{:a, :b} => 1}) == "{:a, :b}: 1"
      assert Page.payload_summary(~D[2026-01-01]) == ~s("2026-01-01")
      assert Page.payload_summary(nil) == ""
      assert Page.payload_summary(%{}) == ""
      assert Page.payload_json(%{}) == nil

      # A payload of megabytes (frames kept as data) shows its start only.
      big = Page.payload_json(%{"frame" => String.duplicate("A", 100_000)})
      assert String.length(big) < 20_100
      assert String.ends_with?(big, "…")

      # Counted in characters, as it is cut: text of more bytes than
      # characters that fits is shown whole, with no mark of a cut.
      whole = Page.payload_json(%{"t" => String.duplicate("ж", 15_000)})
      assert whole =~ String.duplicate("ж", 15_000)
      refute String.ends_with?(whole, "…")
    end
  end
end
