defmodule PhoenixKitAI.JudgingAndRotationTest do
  @moduledoc """
  `judge/4` and `classify/4` (scores and labels checked, totals computed
  here), `complete/3`'s `retry_on:` (an empty or unexpectedly reasoning
  answer is asked again with its provider ignored) and `require_content:`,
  per-call provider preferences on the vision verbs, and `credits/1`.
  """

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  import Ecto.Query

  alias PhoenixKitAI.Request
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 2, 3>>
  @tokens %{"prompt_tokens" => 100, "completion_tokens" => 20, "total_tokens" => 120}
  @model "google/gemma-4-26b"

  setup do
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)
    :ok
  end

  defp endpoint do
    {:ok, endpoint} =
      PhoenixKitAI.create_endpoint(%{
        name: "Judge #{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: @model,
        api_key: "sk-or-v1-test-key"
      })

    endpoint
  end

  defp answer(content, extra \\ %{}) do
    Map.merge(
      %{
        "model" => @model,
        "choices" => [%{"message" => %{"role" => "assistant", "content" => content}}],
        "usage" => Map.put(@tokens, "cost", 0.0001)
      },
      extra
    )
  end

  # Answers in turn from `answers`; sends each request body to the test.
  defp stub_sequence(answers) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> answers end)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test, {:body, JSON.decode!(raw)})

      next =
        Agent.get_and_update(agent, fn
          [one] -> {one, [one]}
          [one | rest] -> {one, rest}
        end)

      Req.Test.json(conn, next)
    end)
  end

  defp rows(endpoint),
    do:
      TestRepo.all(
        from(r in Request, where: r.endpoint_uuid == ^endpoint.uuid, order_by: r.inserted_at)
      )

  describe "judge/4" do
    test "validates scores and computes totals itself" do
      ep = endpoint()

      json =
        JSON.encode!(%{
          "scores" => %{
            "composition" => %{"score" => 8, "reason" => "Balanced."},
            "lighting" => %{"score" => 4, "reason" => "Flat."}
          },
          "summary" => "Decent.",
          # a total the model made up is ignored
          "total" => 99
        })

      stub_sequence([answer(json)])

      criteria = [%{key: "composition", weight: 3}, %{name: "Lighting"}]
      assert {:ok, result} = PhoenixKitAI.judge(ep.uuid, @jpeg, criteria)

      assert result.scores["composition"] == %{score: 8, reason: "Balanced."}
      assert result.scores["lighting"].score == 4
      assert result.total == 12
      assert result.max == 20
      # (8*3 + 4*1) / 4
      assert result.weighted == 7.0
      assert_in_delta result.normalized, (7 / 9 * 3 + 3 / 9) / 4, 0.0001
      assert result.summary == "Decent."
      assert is_binary(result.request_uuid)

      assert_received {:body, body}
      schema = body["response_format"]["json_schema"]["schema"]
      refute inspect(schema) =~ "minimum"
      assert schema["properties"]["scores"]["required"] == ["composition", "lighting"]
    end

    test "an out-of-range or missing score is an error, still billed" do
      ep = endpoint()
      json = JSON.encode!(%{"scores" => %{"composition" => %{"score" => 14}}, "summary" => ""})
      stub_sequence([answer(json)])

      assert {:error, {:invalid_judgement, problems}} =
               PhoenixKitAI.judge(ep.uuid, @jpeg, ["composition", "lighting"])

      assert {"composition", {:out_of_range, 14}} in problems
      assert {"lighting", :missing} in problems
      assert [%Request{status: "success"}] = rows(ep)
    end

    test "a nil score never passes as a high one" do
      ep = endpoint()
      json = JSON.encode!(%{"scores" => %{"composition" => nil}, "summary" => ""})
      stub_sequence([answer(json)])

      assert {:error, {:invalid_judgement, [{"composition", :missing}]}} =
               PhoenixKitAI.judge(ep.uuid, @jpeg, ["composition"])
    end

    test "text subjects go through complete/3; the photography preset has eight criteria" do
      ep = endpoint()

      scores =
        PhoenixKitAI.Judging.criteria(:photography)
        |> Map.new(&{&1.key, %{"score" => 5, "reason" => "ok"}})

      stub_sequence([answer(JSON.encode!(%{"scores" => scores, "summary" => "s"}))])

      assert {:ok, %{total: 40, max: 80, normalized: n}} =
               PhoenixKitAI.judge(ep.uuid, {:text, "A photo of a cat"}, :photography)

      assert_in_delta n, 4 / 9, 0.0001
    end

    test "bad criteria are refused before any call" do
      assert {:error, {:invalid_criteria, :empty}} = PhoenixKitAI.judge("x", @jpeg, [])

      assert {:error, {:invalid_criteria, :duplicate_keys}} =
               PhoenixKitAI.judge("x", @jpeg, ["A b", %{key: "a_b"}])
    end
  end

  describe "classify/4" do
    test "keeps known labels, drops invented ones, sorts by confidence" do
      ep = endpoint()

      json =
        JSON.encode!(%{
          "labels" => [
            %{"label" => "portrait", "confidence" => 0.4},
            %{"label" => "fashion", "confidence" => 0.9},
            %{"label" => "made-up", "confidence" => 0.99}
          ],
          "reason" => "Model in a studio."
        })

      stub_sequence([answer(json)])

      assert {:ok, result} =
               PhoenixKitAI.classify(ep.uuid, @jpeg, ["portrait", "fashion", "landscape"],
                 multi: true
               )

      assert result.label == "fashion"
      assert Enum.map(result.labels, & &1.label) == ["fashion", "portrait"]
      assert result.unknown_labels == ["made-up"]
      assert result.reason == "Model in a studio."
    end

    test "a label with no confidence does not pass a min_confidence" do
      ep = endpoint()

      json =
        JSON.encode!(%{
          "labels" => [
            %{"label" => "portrait"},
            %{"label" => "fashion", "confidence" => 0.9}
          ]
        })

      stub_sequence([answer(json)])

      assert {:ok, result} =
               PhoenixKitAI.classify(ep.uuid, @jpeg, ["portrait", "fashion"],
                 multi: true,
                 min_confidence: 0.5
               )

      # Unknown confidence sorts as 0 and no longer passes the filter as a
      # perfect 1 (it used to: `confidence || 1`).
      assert Enum.map(result.labels, & &1.label) == ["fashion"]
    end

    test "single mode keeps only the top label" do
      ep = endpoint()

      json =
        JSON.encode!(%{
          "labels" => [
            %{"label" => "b", "confidence" => 0.2},
            %{"label" => "a", "confidence" => 0.7}
          ],
          "reason" => "r"
        })

      stub_sequence([answer(json)])
      assert {:ok, %{label: "a", labels: [_]}} = PhoenixKitAI.classify(ep.uuid, @jpeg, ["a", "b"])
    end
  end

  describe "complete/3 retry_on:" do
    test "an empty answer is asked again with its provider ignored" do
      ep = endpoint()

      stub_sequence([
        answer("", %{"provider" => "BadHost"}),
        answer("   ", %{"provider" => "WorseHost"}),
        answer("hello", %{"provider" => "GoodHost"})
      ])

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "hi"}],
                 retry_on: [:empty],
                 provider: %{sort: "price"}
               )

      assert {:ok, "hello"} = PhoenixKitAI.Completion.extract_content(response)

      assert_received {:body, first}
      refute Map.has_key?(first["provider"] || %{}, "ignore")
      assert_received {:body, second}
      assert second["provider"]["ignore"] == ["BadHost"]
      assert second["provider"]["sort"] == "price"
      assert_received {:body, third}
      assert third["provider"]["ignore"] == ["BadHost", "WorseHost"]

      rows = rows(ep)
      assert length(rows) == 3

      # The answer's own row names the host that answered it — not List.last/1:
      # the read orders by inserted_at alone, which is second-precision and
      # ties for rows written within one second.
      assert %{metadata: %{"answered_provider" => "GoodHost"}} =
               Enum.find(rows, &(&1.uuid == response["request_uuid"]))
    end

    test "gives up after retry_on_attempts and require_content makes it an error" do
      ep = endpoint()
      stub_sequence([answer("", %{"provider" => "A"})])

      assert {:error, :empty_response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "hi"}],
                 retry_on: :empty,
                 retry_on_attempts: 1,
                 require_content: true
               )

      assert length(rows(ep)) == 2
    end

    test "unexpected reasoning is retried only when reasoning was switched off" do
      ep = endpoint()

      reasoning =
        answer("ok", %{
          "provider" => "Thinker",
          "usage" =>
            Map.merge(@tokens, %{"completion_tokens_details" => %{"reasoning_tokens" => 50}})
        })

      stub_sequence([reasoning, answer("ok", %{"provider" => "Quiet"})])

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 retry_on: [:unexpected_reasoning],
                 reasoning_enabled: false
               )

      rows = rows(ep)
      assert length(rows) == 2

      # By the answer's own row, not read order (inserted_at ties within a
      # second): the retry answered, the first attempt reasoned.
      assert %{metadata: %{"answered_provider" => "Quiet"}} =
               Enum.find(rows, &(&1.uuid == response["request_uuid"]))

      assert Enum.any?(rows, &(&1.metadata["reasoning_tokens"] == 50))
    end

    test "unexpected reasoning is not paid for again when no other host can be asked" do
      ep = endpoint()

      # No upstream named, as from a direct connection (DeepSeek's own API).
      stub_sequence([
        answer("ok", %{
          "usage" =>
            Map.merge(@tokens, %{"completion_tokens_details" => %{"reasoning_tokens" => 50}})
        })
      ])

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 retry_on: [:empty, :unexpected_reasoning],
                 reasoning_enabled: false
               )

      assert {:ok, "ok"} = PhoenixKitAI.Completion.extract_content(response)
      assert [_only] = rows(ep)
    end

    test "without retry_on an empty answer is returned as before" do
      ep = endpoint()
      stub_sequence([answer("")])
      assert {:ok, _} = PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}])
    end
  end

  test "vision verbs send the call's provider preferences" do
    ep = endpoint()
    stub_sequence([answer("A cat.")])

    assert {:ok, %{text: "A cat."}} =
             PhoenixKitAI.describe_image(ep.uuid, @jpeg,
               provider: %{sort: "price", quantizations: ["fp8"]}
             )

    assert_received {:body, body}
    assert body["provider"]["sort"] == "price"
    assert body["provider"]["quantizations"] == ["fp8"]
  end

  test "a video_url part needs :video_input" do
    assert :video_input in PhoenixKitAI.Guard.implied_needs(
             :complete,
             [],
             [
               %{
                 role: "user",
                 content: [
                   %{"type" => "video_url", "video_url" => %{"url" => "data:video/mp4;base64,AA"}}
                 ]
               }
             ]
           )
  end

  describe "credits/1" do
    test "reads the key's allowance and the account's balance" do
      ep = endpoint()

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/api/v1/key" ->
            Req.Test.json(conn, %{
              "data" => %{"limit" => 3.0, "usage" => 0.5, "limit_remaining" => 2.5}
            })

          "/api/v1/credits" ->
            Req.Test.json(conn, %{"data" => %{"total_credits" => 10.0, "total_usage" => 8.0}})
        end
      end)

      assert {:ok, credits} = PhoenixKitAI.credits(ep.uuid)
      assert credits.key_limit_remaining == 2.5
      assert credits.account_remaining == 2.0
      assert credits.remaining == 2.0
    end

    test "an unreadable account leaves the key's figure" do
      ep = endpoint()

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/api/v1/key" ->
            Req.Test.json(conn, %{
              "data" => %{"limit" => nil, "usage" => 1.0, "limit_remaining" => nil}
            })

          "/api/v1/credits" ->
            conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => %{}})
        end
      end)

      assert {:ok, %{remaining: nil, key_limit: nil, account_error: :api_key_forbidden}} =
               PhoenixKitAI.credits(ep.uuid)
    end
  end
end
