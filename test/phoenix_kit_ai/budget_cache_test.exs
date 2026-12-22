defmodule PhoenixKitAI.BudgetCacheTest do
  @moduledoc "Spend caps and the request cache, through the public verbs."

  use PhoenixKitAI.DataCase, async: false

  import Ecto.Query

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKitAI.{Budget, Request, RequestCache}
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  setup do
    Application.put_env(:phoenix_kit_ai, :req_options,
      plug: {Req.Test, PhoenixKitAI.BudgetCacheTest},
      retry: false
    )

    {:ok, _} =
      PhoenixKit.Settings.update_json_setting(
        "integration:openrouter:default",
        %{"api_key" => "sk-test-key", "status" => "connected", "provider" => "openrouter"}
      )

    reset()

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :req_options)
      Application.delete_env(:phoenix_kit_ai, :request_cache)
      reset()
    end)

    {:ok, endpoint: endpoint_fixture()}
  end

  defp reset do
    RequestCache.clear()
    Budget.reset_warnings()

    for scope <- [:global, :endpoint, :user, :user_calls],
        do: {:ok, _} = Budget.set_limit(scope, 0)

    {:ok, _} =
      PhoenixKit.Settings.update_setting_with_module("ai_budget_warn_percent", "80", "ai")
  end

  defp endpoint_fixture do
    {:ok, ep} =
      PhoenixKitAI.create_endpoint(%{
        name: "Cap-EP-#{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: "google/gemini-2.5-flash",
        api_key: "sk-test-key"
      })

    ep
  end

  defp stub_chat(test_pid, cost \\ 0.5) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, _raw, conn} = Plug.Conn.read_body(conn)
      send(test_pid, :provider_called)

      Req.Test.json(conn, %{
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "42"}}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "cost" => cost}
      })
    end)
  end

  defp rows(ep) do
    TestRepo.all(from(r in Request, where: r.endpoint_uuid == ^ep.uuid, order_by: r.uuid))
  end

  # A fresh row and its cached twin can land in the same millisecond, so
  # uuid order between them is not stable: split them instead.
  defp fresh_and_cached(ep) do
    Enum.split_with(rows(ep), &(&1.metadata["cached"] != true))
  end

  defp dollars?(%Decimal{} = value, expected), do: Decimal.equal?(value, Decimal.new(expected))
  defp dollars?(_value, _expected), do: false

  defp attach(event) do
    :telemetry.attach(
      "#{inspect(event)}-#{System.unique_integer([:positive])}",
      event,
      fn e, m, meta, pid -> send(pid, {:event, e, m, meta}) end,
      self()
    )
  end

  describe "Budget" do
    test "a reached global cap refuses before the provider is called", %{endpoint: ep} do
      stub_chat(self())
      {:ok, _} = Budget.set_limit(:global, "1.00")

      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q1")
      assert_received :provider_called

      # $0.50 spent of a $1 cap; one more call is still allowed …
      assert [%{scope: :global, spent: spent, remaining: remaining}] = Budget.status(ep, [])
      assert dollars?(spent, "0.5") and dollars?(remaining, "0.5")
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q2")
      assert_received :provider_called
      # … and now the cap is reached (remaining 0 is not room).
      assert [%{remaining: remaining}] = Budget.status(ep.uuid, [])
      assert dollars?(remaining, "0")
      assert {:error, {:budget_exceeded, :global}} = PhoenixKitAI.ask(ep.uuid, "q3")
      refute_received :provider_called
      # A cached answer is refused too: a cap is a stop switch.
      assert {:error, {:budget_exceeded, :global}} = PhoenixKitAI.ask(ep.uuid, "q1", cache: true)

      # Two paid calls; each refusal is a zero-cost error row marked refused.
      {refused, paid} = Enum.split_with(rows(ep), &(&1.metadata["refused"] == true))
      assert [%{status: "success"}, %{status: "success"}] = paid

      assert [
               %{status: "error", cost: nil},
               %{status: "error", cost: nil}
             ] =
               refused
    end

    test "dry_run: does not lift the cap on a verb that ignores it", %{endpoint: ep} do
      stub_chat(self())
      {:ok, _} = Budget.set_limit(:global, "0.50")
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "spend it")
      assert_received :provider_called

      # Only process_image/4 honours dry_run:; ask/3 would still reach the provider.
      assert {:error, {:budget_exceeded, :global}} =
               PhoenixKitAI.ask(ep.uuid, "again", dry_run: true)

      refute_received :provider_called
    end

    test "only success rows inside the trailing 24 hours count", %{endpoint: ep} do
      stub_chat(self())
      {:ok, _} = Budget.set_limit(:global, "0.60")
      old = DateTime.add(DateTime.utc_now(), -25 * 60 * 60, :second) |> DateTime.truncate(:second)

      for {status, inserted_at} <- [
            {"success", old},
            {"error", DateTime.utc_now() |> DateTime.truncate(:second)}
          ] do
        TestRepo.insert!(%Request{
          endpoint_uuid: ep.uuid,
          endpoint_name: ep.name,
          model: ep.model,
          request_type: "chat",
          cost: Decimal.new("5"),
          status: status,
          inserted_at: inserted_at,
          updated_at: inserted_at
        })
      end

      assert [%{spent: spent}] = Budget.status(ep, [])
      assert dollars?(spent, "0")
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "still allowed")
      assert_received :provider_called
    end

    test "calls cheaper than a micro-dollar add up toward a cap", %{endpoint: ep} do
      # Each row is $0.0000006 — 0 in the released integer millionths; the
      # 2 000 of them are $0.0012, past a $0.001 cap.
      {:ok, _} = Budget.set_limit(:global, "0.001")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      TestRepo.insert_all(
        Request,
        for _ <- 1..2_000 do
          %{
            uuid: UUIDv7.generate(),
            endpoint_uuid: ep.uuid,
            endpoint_name: ep.name,
            model: ep.model,
            request_type: "embedding",
            cost: Decimal.new("0.0000006"),
            status: "success",
            inserted_at: now,
            updated_at: now
          }
        end
      )

      assert [%{scope: :global, spent: spent, limit: limit}] = Budget.status(ep, [])
      assert dollars?(spent, "0.0012") and dollars?(limit, "0.001")
      assert {:error, {:budget_exceeded, :global}} = PhoenixKitAI.ask(ep.uuid, "q")
    end

    test "per-user and per-endpoint caps scope correctly", %{endpoint: ep} do
      stub_chat(self())
      user = Fixtures.confirmed_user_fixture().uuid
      other = Fixtures.confirmed_user_fixture().uuid
      {:ok, _} = Budget.set_limit(:user, "0.40")

      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "a", user_uuid: user)
      assert {:error, {:budget_exceeded, :user}} = PhoenixKitAI.ask(ep.uuid, "b", user_uuid: user)
      # Another user, and an anonymous caller, are not affected by that user's cap.
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "c", user_uuid: other)
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "d")

      # The endpoint cap sees only its own endpoint's spend.
      {:ok, _} = Budget.set_limit(:user, 0)
      {:ok, _} = Budget.set_limit(:endpoint, "1.00")
      other_ep = endpoint_fixture()
      assert [%{scope: :endpoint, spent: spent}] = Budget.status(other_ep, [])
      assert dollars?(spent, "0")
      assert {:ok, _} = PhoenixKitAI.ask(other_ep.uuid, "fresh endpoint")
      assert {:error, {:budget_exceeded, :endpoint}} = PhoenixKitAI.ask(ep.uuid, "e")
    end

    test "a per-user call count caps how often, whatever each call cost", %{endpoint: ep} do
      # Nearly free calls: a money cap would never bite, a count does.
      stub_chat(self(), 0.0)
      user = Fixtures.confirmed_user_fixture().uuid
      other = Fixtures.confirmed_user_fixture().uuid
      {:ok, _} = Budget.set_limit(:user_calls, 2)

      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "a", user_uuid: user)
      assert [%{scope: :user_calls, spent: 1, limit: 2}] = Budget.status(ep, user_uuid: user)
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "b", user_uuid: user)

      assert {:error, {:budget_exceeded, :user_calls}} =
               PhoenixKitAI.ask(ep.uuid, "c", user_uuid: user)

      # Others, and anonymous calls, are not counted against that user.
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "d", user_uuid: other)
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "e")
      assert Budget.status(ep, []) == []

      assert PhoenixKitAI.Errors.message({:budget_exceeded, :user_calls}) =~ "AI requests"
    end

    test "an unknown user_uuid still records the call, unattributed, loudly", %{endpoint: ep} do
      # A call that was made (and paid for) used to vanish from the log and
      # every cap when its user_uuid named no user. It is now written without
      # the user, keeps the submitted id, and still counts for its endpoint.
      stub_chat(self())
      ghost = Ecto.UUID.generate()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "who?", user_uuid: ghost)
        end)

      assert log =~ "usage row written without user_uuid"
      assert [row] = rows(ep)
      assert row.user_uuid == nil
      assert row.metadata["unresolved_refs"] == %{"user_uuid" => ghost}
      {:ok, _} = Budget.set_limit(:endpoint, "1000.00")
      assert %{spent: spent} = Enum.find(Budget.status(ep, []), &(&1.scope == :endpoint))

      assert dollars?(spent, "0.5"),
             "an unattributed row must still count toward its endpoint's cap"
    end

    test "the warning fires once per crossing and status/2 stays side-effect free", %{
      endpoint: ep
    } do
      attach([:phoenix_kit_ai, :budget, :warning])
      stub_chat(self())
      {:ok, _} = Budget.set_limit(:global, "1.20")
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "1")
      refute_received {:event, _, _, _}
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "2")
      # $1.00 of $1.20 = 83% → one warning on the next check, not one per call
      # or per status read.
      assert [%{spent: spent}] = Budget.status(ep, [])
      assert dollars?(spent, "1")
      refute_received {:event, _, _, _}
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "3")
      # Telemetry measurements are numbers: dollars as floats.
      assert_received {:event, _, %{spent: 1.0, limit: 1.2}, %{scope: :global}}
      assert {:error, {:budget_exceeded, :global}} = PhoenixKitAI.ask(ep.uuid, "4")
      refute_received {:event, _, _, _}
    end

    test "garbage settings fail open, and the warn percent falls back to 80" do
      # "lots" in the new key is no cap; "lots" in the old key is not a
      # released cap either (not digits), so it does not refuse.
      {:ok, _} = PhoenixKit.Settings.update_setting_with_module("ai_daily_cap", "lots", "ai")
      {:ok, _} = PhoenixKit.Settings.update_setting_with_module("ai_daily_budget", "lots", "ai")

      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_budget_warn_percent", "x", "ai")

      assert dollars?(Budget.limit(:global), "0")
      assert Budget.warn_percent() == 80

      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_budget_warn_percent", "0", "ai")

      assert Budget.warn_percent() == 80

      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_budget_warn_percent", "50", "ai")

      assert Budget.warn_percent() == 50
    end

    test "a daily cap that is set but not a number is said so, as the monthly one is", %{
      endpoint: _ep
    } do
      {:ok, _} = PhoenixKit.Settings.update_setting_with_module("ai_daily_cap", "lots", "ai")
      PhoenixKit.Settings.delete_setting("ai_daily_budget")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert dollars?(Budget.limit(:global), "0")
          assert dollars?(Budget.limit(:global), "0")
        end)

      assert [_one] = Regex.scan(~r/ai_daily_cap is set but is not a number/, log)
      refute log =~ "lots"
    end

    test "the admission lock keys on the identity the cap counts", %{endpoint: ep} do
      # A user_uuid: that names no user counts under the subject_key: — the
      # lock took the raw uuid, so two call shapes of one visitor took
      # different locks and could both pass the subject cap.
      ghost = Ecto.UUID.generate()

      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_daily_cap_per_user", "10", "ai")

      assert Budget.lock_key(ep, user_uuid: ghost, subject_key: "visitor-1") ==
               {:who, "visitor-1"}

      assert Budget.lock_key(ep, subject_key: "visitor-1") == {:who, "visitor-1"}

      # With no per-user cap set the uuid is the identity, as before.
      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_daily_cap_per_user", "0", "ai")

      assert Budget.lock_key(ep, user_uuid: ghost, subject_key: "visitor-1") == {:who, ghost}
    end
  end

  describe "Budget in dollars, and the released millionths" do
    setup do
      on_exit(fn ->
        for key <- ~w(ai_daily_budget ai_daily_budget_per_endpoint ai_daily_budget_per_user),
            do: PhoenixKit.Settings.delete_setting(key)
      end)
    end

    test "a released cap in the old key, with no new key, refuses before the provider",
         %{endpoint: ep} do
      stub_chat(self())
      # "5000000" was $5 in millionths; read as dollars it would be $5,000,000.
      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_daily_budget", "5000000", "ai")

      PhoenixKit.Settings.delete_setting("ai_daily_cap")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:budget_unmigrated, :global}} = PhoenixKitAI.ask(ep.uuid, "q")
        end)

      refute_received :provider_called
      assert log =~ "ai_daily_budget"
      assert PhoenixKitAI.Errors.message({:budget_unmigrated, :global}) =~ "update"
      assert [%{status: "error", metadata: %{"refused" => true}}] = rows(ep)

      # Once the new key exists (the migration ran, or an admin set it), it decides.
      {:ok, _} = Budget.set_limit(:global, "5")
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q")
      assert_received :provider_called
    end

    test "a new key that is not an amount does not drop a released cap", %{endpoint: ep} do
      stub_chat(self())

      {:ok, _} =
        PhoenixKit.Settings.update_setting_with_module("ai_daily_budget", "5000000", "ai")

      for broken <- [" ", "lots"] do
        {:ok, _} = PhoenixKit.Settings.update_setting_with_module("ai_daily_cap", broken, "ai")

        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:budget_unmigrated, :global}} =
                   PhoenixKitAI.ask(ep.uuid, "q #{inspect(broken)}")
        end)
      end

      refute_received :provider_called
    end

    test "an old key holding no released cap does not refuse", %{endpoint: ep} do
      stub_chat(self())
      PhoenixKit.Settings.delete_setting("ai_daily_cap")

      for old <- ["0", "", "lots"] do
        {:ok, _} = PhoenixKit.Settings.update_setting_with_module("ai_daily_budget", old, "ai")
        assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q #{inspect(old)}")
      end
    end

    test "set_limit/2 takes dollars and refuses the released integer millionths" do
      assert {:error, :ambiguous_amount} = Budget.set_limit(:global, 5_000_000)
      assert {:error, :ambiguous_amount} = Budget.set_limit(:endpoint, 5)
      assert {:error, :ambiguous_amount} = Budget.set_limit(:user, 0.5)
      assert {:error, :invalid_amount} = Budget.set_limit(:global, "five")
      assert {:error, :invalid_amount} = Budget.set_limit(:global, "-1")
      assert dollars?(Budget.limit(:global), "0")

      assert {:ok, _} = Budget.set_limit(:global, "5")
      assert PhoenixKit.Settings.get_setting("ai_daily_cap") == "5.00"
      assert dollars?(Budget.limit(:global), "5")

      assert {:ok, _} = Budget.set_limit(:user, Decimal.new("0.1"))
      assert PhoenixKit.Settings.get_setting("ai_daily_cap_per_user") == "0.10"

      # A count stays a count.
      assert {:ok, _} = Budget.set_limit(:user_calls, 3)
      assert Budget.limit(:user_calls) == 3
    end
  end

  describe "RequestCache" do
    test "cache: true answers the second identical call from memory with a zero-cost row",
         %{endpoint: ep} do
      attach([:phoenix_kit_ai, :cache, :hit])
      attach([:phoenix_kit_ai, :request])
      stub_chat(self())

      assert {:ok, first} = PhoenixKitAI.ask(ep.uuid, "same question", cache: true, source: "A")
      assert_received :provider_called
      assert {:ok, second} = PhoenixKitAI.ask(ep.uuid, "same question", cache: true, source: "B")
      refute_received :provider_called
      # The same answer, each naming its own usage row.
      assert Map.drop(first, ["request_uuid", "cost"]) ==
               Map.drop(second, ["request_uuid", "cost"])

      assert Decimal.equal?(second["cost"], Decimal.new(0))
      assert first["request_uuid"] != second["request_uuid"]
      assert %{metadata: %{"source" => "A"}} = PhoenixKitAI.get_request(first["request_uuid"])

      assert %{metadata: %{"source" => "B", "cached" => true}} =
               PhoenixKitAI.get_request(second["request_uuid"])

      # Telemetry metadata is tags only — the hit callback is not in it.
      assert_received {:event, [:phoenix_kit_ai, :cache, :hit], _, meta}
      assert meta == %{verb: :complete, endpoint_uuid: ep.uuid}

      assert {[%{cost: fresh_cost, metadata: %{"source" => "A"}}],
              [%{cost: cached_cost, metadata: %{"cached" => true, "source" => "B"}}]} =
               fresh_and_cached(ep)

      assert dollars?(fresh_cost, "0.5") and dollars?(cached_cost, "0")

      assert_received {:event, [:phoenix_kit_ai, :request], %{cost: 0.5},
                       %{cached: false, request_type: "chat"}}

      assert_received {:event, [:phoenix_kit_ai, :request], %{cost: +0.0}, %{cached: true}}

      # A different prompt, a different option, or :refresh all call the provider.
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "other question", cache: true)
      assert_received :provider_called
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "same question", cache: true, temperature: 0.1)
      assert_received :provider_called
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "same question", cache: :refresh)
      assert_received :provider_called
      # Without cache: nothing is read or written.
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "same question")
      assert_received :provider_called
    end

    test ":refresh overwrites the stored answer; default: true opts everyone in", %{endpoint: ep} do
      stub_chat(self())
      assert {:ok, a} = PhoenixKitAI.ask(ep.uuid, "q", cache: true)

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "43"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1}
        })
      end)

      assert {:ok, b} = PhoenixKitAI.ask(ep.uuid, "q", cache: [refresh: true])
      b = Map.delete(b, "request_uuid")
      assert b != Map.delete(a, "request_uuid")
      assert {:ok, hit} = PhoenixKitAI.ask(ep.uuid, "q", cache: true)
      assert Map.drop(hit, ["request_uuid", "cost"]) == Map.delete(b, "cost")

      Application.put_env(:phoenix_kit_ai, :request_cache, default: true)
      assert {:ok, hit} = PhoenixKitAI.ask(ep.uuid, "q")
      assert Map.drop(hit, ["request_uuid", "cost"]) == Map.delete(b, "cost")
      stub_chat(self())
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q", cache: false)
      assert_received :provider_called
    end

    test "entries expire by their own ttl; the sweep leaves :infinity alone", %{endpoint: ep} do
      key = RequestCache.key(:complete, ep, ep.model, :material)
      forever = RequestCache.key(:complete, ep, ep.model, :forever)
      before = RequestCache.size()

      assert :ok = RequestCache.put(key, %{"cached" => true}, 60)
      assert :ok = RequestCache.put(forever, :kept, :infinity)
      assert RequestCache.size() == before + 2
      assert {:ok, %{"cached" => true}} = RequestCache.get(key)

      # Expire it by hand instead of sleeping: the table is public.
      :ets.insert(
        :phoenix_kit_ai_request_cache,
        {key, System.monotonic_time(:millisecond) - 1, :old}
      )

      assert :miss = RequestCache.get(key)

      send(RequestCache, :sweep)
      _ = :sys.get_state(RequestCache)
      assert RequestCache.size() == before + 1
      assert {:ok, :kept} = RequestCache.get(forever)

      RequestCache.clear()
      assert RequestCache.size() == 0
    end

    test "a bad ttl falls back to the default; full and oversized are refused", %{endpoint: ep} do
      assert {:use, ttl} = RequestCache.mode(cache: [ttl: "3600"])
      assert ttl == RequestCache.default_ttl()
      assert {:use, :infinity} = RequestCache.mode(cache: [ttl: :infinity])

      Application.put_env(:phoenix_kit_ai, :request_cache, max_entries: 1, max_value_bytes: 100)
      k1 = RequestCache.key(:complete, ep, ep.model, 1)
      k2 = RequestCache.key(:complete, ep, ep.model, 2)
      assert :ok = RequestCache.put(k1, :small, 60)
      assert {:error, :full} = RequestCache.put(k2, :small, 60)
      assert :ok = RequestCache.put(k1, :replaced, 60)
      assert {:error, :too_large} = RequestCache.put(k1, String.duplicate("x", 200), 60)
    end

    test "errors are not cached", %{endpoint: ep} do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, :provider_called)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(429, "{}")
      end)

      assert {:error, :rate_limited} = PhoenixKitAI.ask(ep.uuid, "x", cache: true)
      assert {:error, :rate_limited} = PhoenixKitAI.ask(ep.uuid, "x", cache: true)
      assert_received :provider_called
      assert_received :provider_called
    end
  end

  describe "cache keys and cached rows" do
    test "a caller key hits across prompts but not across JSON shapes; :infinity never expires",
         %{endpoint: ep} do
      stub_chat(self())

      assert {:ok, a} =
               PhoenixKitAI.ask(ep.uuid, "first wording",
                 cache: [key: "product:1", ttl: :infinity]
               )

      assert_received :provider_called
      assert {:ok, b} = PhoenixKitAI.ask(ep.uuid, "second wording", cache: [key: "product:1"])
      refute_received :provider_called
      assert Map.drop(a, ["request_uuid", "cost"]) == Map.drop(b, ["request_uuid", "cost"])
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "second wording", cache: [key: "product:2"])
      assert_received :provider_called

      # Same key, but a JSON answer asked for: not the cached prose.
      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid(), :provider_called)

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => ~s({"n": 1})}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1}
        })
      end)

      assert {:ok, %{"json" => %{"n" => 1}}} =
               PhoenixKitAI.ask(ep.uuid, "x", cache: [key: "product:1"], json: true)

      assert_received :provider_called
    end

    test "an endpoint edit invalidates its entries", %{endpoint: ep} do
      stub_chat(self())
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q", cache: true)
      assert_received :provider_called
      Process.sleep(1000)
      {:ok, _} = PhoenixKitAI.update_endpoint(ep, %{temperature: 0.3})
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q", cache: true)
      assert_received :provider_called
    end

    test "a hit's row is attributed to the hitter and keeps the prompt link and attribution",
         %{endpoint: ep} do
      stub_chat(self())
      user_a = Fixtures.confirmed_user_fixture().uuid
      user_b = Fixtures.confirmed_user_fixture().uuid

      {:ok, prompt} =
        PhoenixKitAI.create_prompt(%{
          name: "Snap #{System.unique_integer([:positive])}",
          content: "Say {{Thing}}."
        })

      opts = [cache: true, attribution: %{project: "p1"}]

      assert {:ok, _} =
               PhoenixKitAI.ask_with_prompt(
                 ep.uuid,
                 prompt.uuid,
                 %{"Thing" => "hi"},
                 [user_uuid: user_a] ++ opts
               )

      assert_received :provider_called
      # Usage increments touched the prompt row; the cache must not care.
      assert {:ok, _} =
               PhoenixKitAI.ask_with_prompt(
                 ep.uuid,
                 prompt.uuid,
                 %{"Thing" => "hi"},
                 [user_uuid: user_b] ++ opts
               )

      refute_received :provider_called

      assert {[
                %{
                  user_uuid: ^user_a,
                  prompt_uuid: puuid,
                  metadata: %{"prompt_snapshot" => %{"hash" => hash}}
                }
              ],
              [
                %{
                  user_uuid: ^user_b,
                  prompt_uuid: puuid,
                  cost: cached_cost,
                  metadata: %{
                    "cached" => true,
                    "prompt_snapshot" => %{"hash" => hash},
                    "attribution" => %{"project" => "p1"}
                  }
                }
              ]} = fresh_and_cached(ep)

      assert puuid == prompt.uuid
      assert dollars?(cached_cost, "0")
      assert String.length(hash) == 16

      # Editing the prompt changes the snapshot.
      {:ok, _} = PhoenixKitAI.update_prompt(prompt, %{content: "Shout {{Thing}}!"})
      assert {:ok, _} = PhoenixKitAI.ask_with_prompt(ep.uuid, prompt.uuid, %{"Thing" => "hi"})
      {fresh, _cached} = fresh_and_cached(ep)
      assert [_, %{metadata: %{"prompt_snapshot" => %{"hash" => other}}}] = fresh
      assert other != hash
    end

    test "get_usage_stats/1 reads back a user's spend in a window", %{endpoint: ep} do
      stub_chat(self())
      user = Fixtures.confirmed_user_fixture().uuid
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q", user_uuid: user)
      assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "q")

      assert %{total_requests: 1, total_cost: total} =
               PhoenixKitAI.get_usage_stats(user_uuid: user, endpoint_uuid: ep.uuid)

      assert dollars?(total, "0.5")

      assert %{total_requests: 0} =
               PhoenixKitAI.get_usage_stats(
                 endpoint_uuid: ep.uuid,
                 until: DateTime.add(DateTime.utc_now(), -60, :second)
               )
    end
  end

  defp test_pid, do: self()
end
