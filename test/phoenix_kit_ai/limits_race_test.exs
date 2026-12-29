defmodule PhoenixKitAI.LimitsRaceTest do
  @moduledoc """
  Calls held to the same cap or run ceiling cannot all pass on the same
  spend: they are admitted one at a time under the cap's own lock, a run's
  calls in flight count toward its ceiling, and a verb that raises ends its
  reservation.
  """

  use PhoenixKitAI.ChatStubCase

  alias PhoenixKitAI.{Budget, Reservations}

  # Holds a lock from another process until told to let go.
  defp hold_lock(key) do
    test = self()

    holder =
      spawn(fn ->
        Reservations.lock(key, fn ->
          send(test, :held)

          receive do
            :go -> :ok
          end
        end)
      end)

    assert_receive :held
    holder
  end

  defp call_in_task(fun) do
    test = self()

    Task.async(fn ->
      Req.Test.allow(__MODULE__, test, self())
      fun.()
    end)
  end

  describe "shared caps are admitted under one lock" do
    test "a site-wide cap: another person's call waits for the cap's lock", %{ep: ep} do
      answers([chat("ok")])
      {:ok, _} = Budget.set_limit(:global, "100")
      on_exit(fn -> Budget.set_limit(:global, "0") end)

      holder = hold_lock(:all)

      task =
        call_in_task(fn -> PhoenixKitAI.complete(ep.uuid, hi(), subject_key: "visitor-b") end)

      # Checked against the same cap as whoever holds it: it waits.
      refute_receive :provider_called, 300
      send(holder, :go)
      assert {:ok, _} = Task.await(task)
      assert calls() == 1
    end

    test "a per-endpoint cap: another person's call waits for the endpoint's lock", %{ep: ep} do
      answers([chat("ok")])
      {:ok, _} = Budget.set_limit(:endpoint, "100")
      on_exit(fn -> Budget.set_limit(:endpoint, "0") end)

      holder = hold_lock({:endpoint, ep.uuid})

      task =
        call_in_task(fn -> PhoenixKitAI.complete(ep.uuid, hi(), subject_key: "visitor-c") end)

      refute_receive :provider_called, 300
      send(holder, :go)
      assert {:ok, _} = Task.await(task)
    end

    test "with no shared cap set, other people's calls do not wait", %{ep: ep} do
      answers([chat("ok")])
      holder = hold_lock(:all)

      task =
        call_in_task(fn -> PhoenixKitAI.complete(ep.uuid, hi(), subject_key: "visitor-d") end)

      assert {:ok, _} = Task.await(task)
      send(holder, :go)
    end

    test "a run's ceiling: the run's calls wait for the run's lock", %{ep: ep} do
      answers([chat("ok")])
      holder = hold_lock({:run, "crawl-lock"})

      task =
        call_in_task(fn ->
          PhoenixKitAI.complete(ep.uuid, hi(),
            subject_key: "visitor-e",
            run: "crawl-lock",
            run_budget: "5"
          )
        end)

      refute_receive :provider_called, 300
      send(holder, :go)
      assert {:ok, _} = Task.await(task)
    end

    test "a run's call with no ceiling of its own waits for the run's lock too", %{ep: ep} do
      answers([chat("ok")])
      holder = hold_lock({:run, "crawl-free"})

      task =
        call_in_task(fn ->
          PhoenixKitAI.complete(ep.uuid, hi(), subject_key: "visitor-f", run: "crawl-free")
        end)

      refute_receive :provider_called, 300
      send(holder, :go)
      assert {:ok, _} = Task.await(task)
    end
  end

  describe "a run's ceiling counts its calls in flight" do
    test "a call is refused while the run's calls in flight already reach it", %{ep: ep} do
      answers([chat("ok")])
      # Another call of the run let through and not yet written.
      ref = Reservations.reserve([{:run, "crawl-flight"}], Decimal.new("1"), 0)

      assert {:error, {:run_budget_reached, "crawl-flight"}} =
               PhoenixKitAI.complete(ep.uuid, hi(), run: "crawl-flight", run_budget: "0.90")

      assert calls() == 0
      Reservations.release(ref)
    end

    test "a call tagged with a run reserves under the run while in flight", %{ep: ep} do
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test, {:in_flight, Reservations.in_flight({:run, "crawl-held"}).requests})
        Req.Test.json(conn, chat("ok"))
      end)

      assert {:ok, _} = PhoenixKitAI.complete(ep.uuid, hi(), run: "crawl-held")
      assert_received {:in_flight, 1}
      assert Reservations.in_flight({:run, "crawl-held"}).requests == 0
    end
  end

  test "a verb that raises leaves no reservation behind", %{ep: ep} do
    Req.Test.stub(__MODULE__, fn _conn -> throw(:provider_blew_up) end)

    assert :provider_blew_up == catch_throw(PhoenixKitAI.complete(ep.uuid, hi()))
    assert Reservations.in_flight({:endpoint, ep.uuid}).requests == 0
  end

  test "an outer call's reservation survives an inner verb's clean-up", %{ep: ep} do
    answers([chat("ok")])
    ref = Reservations.reserve([{:endpoint, ep.uuid}], Decimal.new("1"), 0)

    assert {:ok, _} = PhoenixKitAI.complete(ep.uuid, hi())
    assert Reservations.in_flight({:endpoint, ep.uuid}).requests == 1
    Reservations.release(ref)
  end

  test "a lock let go is taken at once, however long it was waited for" do
    holder = hold_lock(:wait_test)

    waiters =
      for _ <- 1..8 do
        Task.async(fn ->
          Reservations.lock(:wait_test, fn -> System.monotonic_time(:millisecond) end)
        end)
      end

    # Long enough for a growing back-off to reach seconds.
    Process.sleep(1_500)
    released = System.monotonic_time(:millisecond)
    send(holder, :go)

    last = waiters |> Task.await_many(30_000) |> Enum.max()
    assert last - released < 700
  end

  test "keys that keep appearing are all held before the body runs" do
    {:ok, reads} = Agent.start_link(fn -> 0 end)

    # Each read names one more key, until the fourth.
    keys = fn ->
      n = Agent.get_and_update(reads, &{&1, &1 + 1})
      for i <- 0..min(n, 3), do: {:test_key, i}
    end

    held =
      Reservations.lock_all(keys, fn -> Process.get(:phoenix_kit_ai_reservation_locks_held) end)

    assert MapSet.equal?(held, MapSet.new(for i <- 0..3, do: {:test_key, i}))
  end
end
