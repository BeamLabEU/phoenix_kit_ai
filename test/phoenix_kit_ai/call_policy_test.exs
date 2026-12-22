defmodule PhoenixKitAI.CallPolicyTest do
  @moduledoc """
  What a host builds credit or quotas on: its own say before a call
  (`PhoenixKitAI.CallPolicy`), the cost after it (`usage_sinks:`), a call
  that cannot be priced (`unpriced_calls: :refuse`), the usage totals by
  person, visitor and task, and `check_spend/2` for spending outside a verb.
  """

  use PhoenixKitAI.DataCase, async: false

  defmodule Policy do
    @moduledoc false
    def admit_ai_call(call) do
      send(Application.get_env(:phoenix_kit_ai, :policy_test_pid), {:asked, call})

      case call.subject_key do
        "broke" -> {:error, "Your AI credit is used up."}
        "raises" -> raise "boom"
        _ -> :ok
      end
    end
  end

  defmodule Sink do
    @moduledoc false
    def handle_ai_usage(row),
      do: send(Application.get_env(:phoenix_kit_ai, :policy_test_pid), {:spent, row})
  end

  setup do
    # The tasks' module is on, so its tasks take calls.
    PhoenixKitAI.enable_system()
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    Application.put_env(:phoenix_kit_ai, :policy_test_pid, self())

    {:ok, _} =
      PhoenixKit.Settings.update_json_setting(
        "integration:openrouter:default",
        %{"api_key" => "sk-test-key", "status" => "connected", "provider" => "openrouter"}
      )

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "model" => "x/model",
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hi"}}],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "cost" => 0.001}
        })
      )
    end)

    on_exit(fn ->
      PhoenixKitAI.RequestCache.clear()

      for key <- [
            :req_options,
            :policy_test_pid,
            :call_policy,
            :call_policy_on_error,
            :usage_sinks,
            :unpriced_calls
          ],
          do: Application.delete_env(:phoenix_kit_ai, key)
    end)

    {:ok, endpoint} =
      PhoenixKitAI.create_endpoint(%{
        name: "Policy-EP-#{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: "x/model",
        api_key: "sk-test-key"
      })

    %{endpoint: endpoint}
  end

  defp ask(endpoint, opts),
    do:
      PhoenixKitAI.complete(
        endpoint.uuid,
        [%{role: "user", content: "Hi"}],
        [cache: false] ++ opts
      )

  defp rows(opts), do: PhoenixKitAI.list_requests(opts) |> rows_of()
  defp rows_of({rows, _total}), do: rows

  test "the host's policy is asked before a call and can refuse it, with a refusal row", %{
    endpoint: e
  } do
    Application.put_env(:phoenix_kit_ai, :call_policy, Policy)

    assert {:ok, _} = ask(e, subject_key: "paid", task: "ai.playground")

    assert_receive {:asked,
                    %{
                      verb: :complete,
                      subject_key: "paid",
                      task: "ai.playground",
                      model: "x/model"
                    }}

    assert {:error, {:policy_refused, "Your AI credit is used up."}} =
             ask(e, subject_key: "broke")

    assert PhoenixKitAI.Errors.message({:policy_refused, "Your AI credit is used up."}) =~
             "credit"

    [refused] = rows(subject_key: "broke")
    assert refused.status == "error"
    assert refused.metadata["refused"] == true
  end

  test "a policy that fails refuses the call, unless told to allow", %{endpoint: e} do
    Application.put_env(:phoenix_kit_ai, :call_policy, Policy)
    assert {:error, {:policy_refused, :policy_failed}} = ask(e, subject_key: "raises")

    Application.put_env(:phoenix_kit_ai, :call_policy_on_error, :allow)
    assert {:ok, _} = ask(e, subject_key: "raises")
  end

  test "a host's usage sink gets each row with its cost; refusals are left out", %{endpoint: e} do
    Application.put_env(:phoenix_kit_ai, :usage_sinks, [Sink])
    Application.put_env(:phoenix_kit_ai, :call_policy, Policy)

    {:ok, _} = ask(e, subject_key: "paid")
    assert_receive {:spent, %{subject_key: "paid", status: "success", cost: %Decimal{} = cost}}
    assert Decimal.equal?(cost, Decimal.new("0.001"))

    {:error, _} = ask(e, subject_key: "broke")
    refute_receive {:spent, %{subject_key: "broke"}}, 200
  end

  test "a site can refuse calls it cannot price", %{endpoint: _e} do
    {:ok, unpriced} =
      PhoenixKitAI.create_endpoint(%{
        name: "Unpriced-#{System.unique_integer([:positive])}",
        provider: "mistral",
        model: "mistral-small-latest",
        api_key: "key"
      })

    refute PhoenixKitAI.reports_cost?(unpriced)
    Application.put_env(:phoenix_kit_ai, :unpriced_calls, :refuse)

    assert {:error, {:unpriced_model, "mistral-small-latest"}} = ask(unpriced, [])
  end

  test "usage totals by visitor and task, with the calls no price counted", %{endpoint: e} do
    {:ok, _} = ask(e, subject_key: "visitor-1", task: "ai.playground")
    {:ok, _} = ask(e, subject_key: "visitor-1", task: "ai.translation")
    {:ok, _} = ask(e, subject_key: "visitor-2", task: "ai.playground")

    one = PhoenixKitAI.get_usage_stats(subject_key: "visitor-1")
    assert one.total_requests == 2
    assert Decimal.equal?(one.total_cost, Decimal.new("0.002"))
    assert one.uncounted_count == 0

    assert PhoenixKitAI.get_usage_stats(subject_key: "visitor-1", task: "ai.playground").total_requests ==
             1
  end

  test "check_spend/2 asks the caps and the policy without a call, and logs a refusal", %{
    endpoint: e
  } do
    Application.put_env(:phoenix_kit_ai, :call_policy, Policy)

    assert :ok = PhoenixKitAI.check_spend(e, subject_key: "paid")
    assert_receive {:asked, %{verb: :realtime}}

    assert {:error, {:policy_refused, _}} = PhoenixKitAI.check_spend(e, subject_key: "broke")
    [row] = rows(subject_key: "broke")
    assert row.request_type == "realtime"
    assert row.metadata["refused"] == true
  end

  test "calls at the same time cannot all pass a person's cap on the same spend", %{endpoint: e} do
    # Each answer takes a while, so the calls overlap.
    Req.Test.stub(__MODULE__, fn conn ->
      Process.sleep(300)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "model" => "x/model",
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hi"}}],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "cost" => 0.001}
        })
      )
    end)

    # One call first: the model's typical cost ($0.001) is then known.
    {:ok, _} = ask(e, subject_key: "spender")
    {:ok, _} = PhoenixKit.Settings.update_setting("ai_daily_cap_per_user", "0.0025")

    results =
      1..5
      |> Enum.map(fn _ -> Task.async(fn -> ask(e, subject_key: "spender") end) end)
      |> Task.await_many(10_000)

    # $0.001 spent: two more fit under $0.0025 while the others are in flight.
    assert Enum.count(results, &match?({:ok, _}, &1)) == 2
    assert Enum.count(results, &match?({:error, {:budget_exceeded, :user}}, &1)) == 3

    # Nothing is left in flight once the calls are written.
    assert PhoenixKitAI.Reservations.in_flight({:who, {:subject, "spender"}}).requests == 0
  end

  test "the policy is told the call's expected cost and what is already running", %{endpoint: e} do
    Application.put_env(:phoenix_kit_ai, :call_policy, Policy)
    {:ok, _} = ask(e, subject_key: "paid")
    assert_receive {:asked, %{estimated_cost: %Decimal{}, in_flight_cost: %Decimal{}}}
  end
end
