defmodule PhoenixKitAI.VisionReasoningRetryTest do
  @moduledoc """
  The picture path's retry (`describe_image/3`, `extract_text/3`, through the
  Automation nodes) of an answer that only reasoned, or that reasoned although
  "Reasoning off" said not to: asked again elsewhere, every paid attempt
  counted, then the fallback models.
  """

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  alias PhoenixKitAI.AutomationNodes

  @model "google/gemma-4-26b"
  @tokens %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
  @png "data:image/png;base64," <>
         Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>)
  @ctx %{cost_tag: "automation:vision-retry", node_id: "n", budget_left: nil}

  @judged JSON.encode!(%{"scores" => %{"beauty" => %{"score" => 7, "reason" => "r"}}})
  @criteria [%{"key" => "beauty", "scale" => [1, 10]}]
  @classified JSON.encode!(%{"labels" => [%{"label" => "cat", "confidence" => 0.9}]})
  @read JSON.encode!(%{
          "text" => "CAFÉ",
          "blocks" => [],
          "language" => "fr",
          "confidence" => 1,
          "has_illegible_text" => false
        })

  setup do
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)

    {:ok, ep} =
      PhoenixKitAI.create_endpoint(%{
        name: "Retry #{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: @model,
        api_key: "sk-or-v1-test"
      })

    %{ep: ep}
  end

  defp answer(content, extra \\ %{}) do
    Map.merge(
      %{
        "model" => @model,
        "choices" => [%{"message" => %{"role" => "assistant", "content" => content}}],
        "usage" => Map.put(@tokens, "cost", 0.002)
      },
      extra
    )
  end

  # An answer that reasoned (40 tokens, $0.01), from a named upstream.
  defp reasoned(content, extra \\ %{}) do
    answer(
      content,
      Map.merge(
        %{
          "provider" => "Thinker",
          "usage" =>
            Map.merge(@tokens, %{
              "cost" => 0.01,
              "completion_tokens_details" => %{"reasoning_tokens" => 40}
            })
        },
        extra
      )
    )
  end

  # Only reasoning: the thinking is there, the answer is not.
  defp only_reasoning do
    reasoned("", %{
      "choices" => [
        %{"message" => %{"role" => "assistant", "content" => "", "reasoning" => "Hmm…"}}
      ]
    })
  end

  defp stub(reply) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test, {:body, body})

      {status, json} =
        case reply.(body) do
          {status, json} when is_integer(status) -> {status, json}
          json -> {200, json}
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
    end)
  end

  # The first call answers `first`, every later one `content`.
  defp stub_first(first, then) do
    calls = :counters.new(1, [])

    stub(fn _ ->
      :counters.add(calls, 1, 1)
      if :counters.get(calls, 1) == 1, do: first, else: then
    end)
  end

  defp bodies(acc \\ []) do
    receive do
      {:body, body} -> bodies([body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp picture_cases(ep) do
    e = ep.uuid

    [
      {"ai.describe", &AutomationNodes.run_describe/3, %{"endpoint" => e, "image" => @png},
       "A cat."},
      {"ai.judge", &AutomationNodes.run_judge/3,
       %{"endpoint" => e, "image" => @png, "preset" => "custom", "criteria" => @criteria},
       @judged},
      {"ai.classify", &AutomationNodes.run_classify/3,
       %{"endpoint" => e, "image" => @png, "labels" => ["cat", "dog"]}, @classified},
      {"ai.tags", &AutomationNodes.run_tags/3, %{"endpoint" => e, "image" => @png},
       ~s({"tags": ["cat"]})},
      {"ai.read_text", &AutomationNodes.run_read_text/3, %{"endpoint" => e, "image" => @png},
       @read}
    ]
  end

  describe "the picture path asks again" do
    test "an answer that only reasoned, on every picture node", %{ep: ep} do
      for {key, run, settings, content} <- picture_cases(ep) do
        PhoenixKitAI.RequestCache.clear()
        stub_first(only_reasoning(), answer(content))

        assert {:ok, _, %{cost: cost}} = run.(%{}, settings, @ctx), key
        assert [_first, second] = bodies(), key
        assert second["provider"]["ignore"] == ["Thinker"], key
        # both answers were paid: 0.01 + 0.002
        assert Decimal.equal?(cost, Decimal.new("0.012")), key
      end
    end

    test "an answer that reasoned although Reasoning off said not to", %{ep: ep} do
      for {key, run, settings, content} <- picture_cases(ep) do
        PhoenixKitAI.RequestCache.clear()
        stub_first(reasoned(content), answer(content))

        assert {:ok, _, %{cost: cost}} =
                 run.(%{}, Map.put(settings, "reasoning_off", true), @ctx),
               key

        assert [first, second] = bodies(), key
        assert first["reasoning"] == %{"enabled" => false}, key
        assert second["provider"]["ignore"] == ["Thinker"], key
        assert Decimal.equal?(cost, Decimal.new("0.012")), key
      end
    end

    test "without Reasoning off an answer that reasoned is kept", %{ep: ep} do
      for {key, run, settings, content} <- picture_cases(ep) do
        PhoenixKitAI.RequestCache.clear()
        stub(fn _ -> reasoned(content) end)

        assert {:ok, _, %{cost: cost}} = run.(%{}, settings, @ctx), key
        assert [_only] = bodies(), key
        assert Decimal.equal?(cost, Decimal.new("0.01")), key
      end
    end

    test "a reasoned answer stays when the retry fails, counted once", %{ep: ep} do
      for {key, run, settings, content} <- picture_cases(ep) do
        PhoenixKitAI.RequestCache.clear()
        stub_first(reasoned(content), {503, %{"error" => %{"message" => "down"}}})

        assert {:ok, _, %{cost: cost}} =
                 run.(%{}, Map.put(settings, "reasoning_off", true), @ctx),
               key

        assert [_, _ | _] = bodies(), key
        assert Decimal.equal?(cost, Decimal.new("0.01")), key
        assert PhoenixKitAI.take_unparsed_cost() == nil, key
      end
    end

    test "after the retries, an answer that only reasoned goes to the fallback model", %{
      ep: ep
    } do
      stub(fn
        %{"model" => "other/model"} -> answer("A cat.", %{"model" => "other/model"})
        _ -> only_reasoning()
      end)

      settings = %{"endpoint" => ep.uuid, "image" => @png, "fallback_models" => "other/model"}

      assert {:ok, %{"model" => "other/model"}, %{cost: cost}} =
               AutomationNodes.run_describe(%{}, settings, @ctx)

      # the model asked for three times (once and two retries), then the fallback
      assert [@model, @model, @model, "other/model"] = Enum.map(bodies(), & &1["model"])
      assert Decimal.equal?(cost, Decimal.new("0.032"))
    end
  end
end
