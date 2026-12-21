defmodule PhoenixKitAI.ReservationsReleaseTest do
  @moduledoc """
  A reservation ends with its call even when the call writes no row, and the
  pricing, cost and storage rules beside it (the review of PR #70).
  """

  use PhoenixKitAI.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitAI.{Budget, Experiments, Reservations, TtsPricing}

  setup do
    PhoenixKitAI.enable_system()
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)

    {:ok, _} =
      PhoenixKit.Settings.update_json_setting(
        "integration:openrouter:default",
        %{"api_key" => "sk-test-key", "status" => "connected", "provider" => "openrouter"}
      )

    answer(["Hi"])

    on_exit(fn ->
      PhoenixKitAI.RequestCache.clear()

      for key <- [:req_options, :unpriced_calls],
          do: Application.delete_env(:phoenix_kit_ai, key)
    end)

    {:ok, endpoint} =
      PhoenixKitAI.create_endpoint(%{
        name: "Reserve-EP-#{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: "x/model",
        api_key: "sk-test-key"
      })

    %{endpoint: endpoint}
  end

  # Answers in turn; the last one repeats.
  defp answer(texts) do
    {:ok, agent} = Agent.start_link(fn -> texts end)

    Req.Test.stub(__MODULE__, fn conn ->
      text =
        Agent.get_and_update(agent, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      body = %{
        "model" => "x/model",
        "choices" => [%{"message" => %{"role" => "assistant", "content" => text}}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "cost" => 0.001}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end)
  end

  defp held(endpoint), do: Reservations.in_flight({:endpoint, endpoint.uuid}).requests
  defp messages, do: [%{role: "user", content: "Hi"}]

  test "a cache hit that logs no row holds nothing", %{endpoint: e} do
    for _ <- 1..3 do
      assert {:ok, _} =
               PhoenixKitAI.complete(e.uuid, messages(), cache: true, log_cache_hit: false)
    end

    assert held(e) == 0
  end

  test "an input refused after the gate holds nothing", %{endpoint: e} do
    assert {:error, :invalid_image_input} = PhoenixKitAI.describe_image(e.uuid, ["no image"])
    assert held(e) == 0
    assert {:error, :empty_input} = PhoenixKitAI.edit_image(e.uuid, "x", [])
    assert held(e) == 0
    assert {:error, :invalid_image_input} = PhoenixKitAI.embed(e.uuid, [{:image, "no image"}])
    assert held(e) == 0
  end

  test "a dry run's input error leaves the caller's own reservation alone", %{endpoint: e} do
    ref = Reservations.reserve([{:endpoint, e.uuid}], Decimal.new(1), 0)
    assert {:error, _} = PhoenixKitAI.process_image(e.uuid, [], [:no_such], dry_run: true)
    assert held(e) == 1
    Reservations.release(ref)
  end

  test "an answer asked again says what all its attempts cost", %{endpoint: e} do
    answer(["", "", "Hi"])
    opts = [cache: false, retry_on: [:empty]]

    assert {:ok, response} = PhoenixKitAI.complete(e.uuid, messages(), opts)
    assert Decimal.eq?(response["cost"], "0.001")
    assert Decimal.eq?(response["attempts_cost"], "0.003")

    assert {:ok, once} = PhoenixKitAI.complete(e.uuid, messages(), opts)
    refute Map.has_key?(once, "attempts_cost")
  end

  test "unpriced calls are refused by the model the call sends, and for speech too" do
    Application.put_env(:phoenix_kit_ai, :unpriced_calls, :refuse)

    {:ok, unpriced} =
      PhoenixKitAI.create_endpoint(%{
        name: "Unpriced-EP-#{System.unique_integer([:positive])}",
        provider: "anthropic",
        model: "nobody/knows",
        base_url: "https://api.anthropic.com/v1",
        api_key: "k"
      })

    assert {:error, {:unpriced_model, "nobody/knows"}} =
             PhoenixKitAI.complete(unpriced.uuid, messages(), cache: false)

    # A model the built-in table prices.
    assert {:ok, _} =
             PhoenixKitAI.complete(unpriced.uuid, messages(),
               cache: false,
               model: "claude-haiku-4-5"
             )

    refute TtsPricing.priced?("anthropic")
    assert TtsPricing.priced?("openai")

    assert {:error, {:unpriced_model, "nobody/knows"}} =
             PhoenixKitAI.speak(unpriced.uuid, "Hello")
  end

  test "a per-endpoint cap does not read the journal for a call without an endpoint", %{
    endpoint: e
  } do
    assert {:ok, _} = Budget.set_limit(:endpoint, "0.01")

    log = capture_log(fn -> assert :ok = Budget.check(%{e | uuid: nil}, []) end)
    refute log =~ "could not read"
  end

  test "scores given as a list are an invalid judgement, not a raise", %{endpoint: e} do
    answer([~s({"scores": [7, 8], "summary": "ok"})])

    assert {:error, {:invalid_judgement, _}} =
             PhoenixKitAI.judge(e.uuid, {:text, "a"}, ["Light"], cache: false)
  end

  test "a NUL in a message or an answer does not lose the run", %{endpoint: e} do
    call = fn _exp, _r, _media -> {:ok, %{output: "a\0b", json: %{"k" => "c\0d"}}} end

    assert {:ok, %{results: [r]}} =
             Experiments.run(
               %{
                 input: %{"message" => "Hi\0 there"},
                 label: "t\0",
                 targets: [%{"endpoint_uuid" => e.uuid}]
               },
               sync: true,
               call: call
             )

    assert %{status: "ok", output: "ab", output_json: %{"k" => "cd"}} = r
  end
end
