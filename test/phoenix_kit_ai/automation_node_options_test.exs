defmodule PhoenixKitAI.AutomationNodeOptionsTest do
  @moduledoc """
  The per-node settings that reach the request: "Reasoning off" on every
  node that asks a chat or vision model.
  """

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  alias PhoenixKitAI.{AutomationNodes, Capabilities}

  @model "google/gemma-4-26b"
  @tokens %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
  @png "data:image/png;base64," <>
         Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>)
  @ctx %{cost_tag: "automation:opts", node_id: "n", budget_left: nil}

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
        name: "Opts #{System.unique_integer([:positive])}",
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

  # Each POST's decoded body goes to the test; `reply` maps it to
  # `{status, json}` (or a json answer for 200).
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

  defp bodies(acc \\ []) do
    receive do
      {:body, body} -> bodies([body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The node, its settings, and what its model answers.
  defp cases(ep) do
    e = ep.uuid

    [
      {"ai.describe", &AutomationNodes.run_describe/3, %{"endpoint" => e, "image" => @png},
       "A cat."},
      {"ai.judge", &AutomationNodes.run_judge/3,
       %{"endpoint" => e, "image" => @png, "preset" => "custom", "criteria" => @criteria},
       @judged},
      {"ai.judge", &AutomationNodes.run_judge/3,
       %{"endpoint" => e, "text" => "A caption.", "preset" => "custom", "criteria" => @criteria},
       @judged},
      {"ai.classify", &AutomationNodes.run_classify/3,
       %{"endpoint" => e, "image" => @png, "labels" => ["cat", "dog"]}, @classified},
      {"ai.classify", &AutomationNodes.run_classify/3,
       %{"endpoint" => e, "text" => "Meow.", "labels" => ["cat", "dog"]}, @classified},
      {"ai.tags", &AutomationNodes.run_tags/3, %{"endpoint" => e, "image" => @png},
       ~s({"tags": ["cat"]})},
      {"ai.read_text", &AutomationNodes.run_read_text/3, %{"endpoint" => e, "image" => @png},
       @read},
      {"ai.chat", &AutomationNodes.run_chat/3, %{"endpoint" => e, "prompt" => "Hi"}, "Fine."}
    ]
  end

  defp node!(key), do: Enum.find(AutomationNodes.nodes(), &(&1.key == key))

  defp setting(key, name), do: Enum.find(node!(key).settings, &(&1.key == name))

  test "every node that asks a chat or vision model offers Reasoning off, off by default" do
    for key <- ~w(ai.describe ai.judge ai.classify ai.tags ai.read_text ai.chat ai.transcribe) do
      assert %{label: "Reasoning off", type: :boolean, default: false} =
               setting(key, "reasoning_off"),
             key
    end

    # No model to reason, or a request that takes no reasoning.
    for key <- ~w(ai.embed ai.video_frames), do: refute(setting(key, "reasoning_off"), key)
  end

  test "Reasoning off also clears the endpoint's stored effort and thinking budget" do
    {:ok, ep} =
      PhoenixKitAI.create_endpoint(%{
        name: "Thinks #{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: @model,
        api_key: "sk-or-v1-test",
        reasoning_enabled: true,
        reasoning_effort: "high",
        reasoning_max_tokens: 4000
      })

    stub(fn _ -> answer("Fine.") end)
    settings = %{"endpoint" => ep.uuid, "prompt" => "Hi"}

    assert {:ok, _, _} =
             AutomationNodes.run_chat(%{}, Map.put(settings, "reasoning_off", true), @ctx)

    assert [body] = bodies()
    assert body["reasoning"] == %{"enabled" => false}

    # Without it the endpoint's own settings go out, as before.
    assert {:ok, _, _} = AutomationNodes.run_chat(%{}, settings, @ctx)
    assert [body] = bodies()
    assert %{"enabled" => true, "effort" => "high"} = body["reasoning"]
  end

  test "Reasoning off reaches the request; without it nothing about reasoning is sent", %{
    ep: ep
  } do
    for {key, run, settings, content} <- cases(ep) do
      stub(fn _ -> answer(content) end)

      assert {:ok, _, _} = run.(%{}, Map.put(settings, "reasoning_off", true), @ctx), key
      assert [body] = bodies(), key
      assert body["reasoning"] == %{"enabled" => false}, key

      PhoenixKitAI.RequestCache.clear()
      assert {:ok, _, _} = run.(%{}, settings, @ctx), key
      assert [body] = bodies(), key
      refute Map.has_key?(body, "reasoning"), key
    end
  end

  defp reasoned(content),
    do:
      answer(content, %{
        "provider" => "Thinker",
        "usage" =>
          Map.merge(@tokens, %{
            "cost" => 0.01,
            "completion_tokens_details" => %{"reasoning_tokens" => 40}
          })
      })

  test "a text-only judge or classify that reasoned although told not to is asked again elsewhere",
       %{ep: ep} do
    text_cases =
      cases(ep)
      |> Enum.filter(fn {key, _, s, _} -> key in ~w(ai.judge ai.classify) and s["text"] end)

    assert length(text_cases) == 2

    for {key, run, settings, content} <- text_cases do
      PhoenixKitAI.RequestCache.clear()
      calls = :counters.new(1, [])

      stub(fn _ ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) == 1, do: reasoned(content), else: answer(content)
      end)

      assert {:ok, _, %{cost: cost}} =
               run.(%{}, Map.put(settings, "reasoning_off", true), @ctx),
             key

      assert [_first, second] = bodies(), key
      assert second["provider"]["ignore"] == ["Thinker"], key
      # both answers were paid: 0.01 + 0.002
      assert Decimal.equal?(cost, Decimal.new("0.012")), key
    end
  end

  @catalogue [
    %{
      "id" => "google/gemini-2.5-flash",
      "architecture" => %{
        "input_modalities" => ["text", "audio"],
        "output_modalities" => ["text"]
      },
      "supported_parameters" => ["response_format", "temperature", "reasoning"]
    }
  ]

  defp wav do
    <<"RIFF", 36 + 3200::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data", 3200::little-32,
      :binary.copy(<<7>>, 3200)::binary>>
  end

  test "Transcribe sends Reasoning off on the chat path" do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.method do
        "GET" ->
          Req.Test.json(conn, %{"data" => @catalogue})

        "POST" ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          send(test, {:body, JSON.decode!(raw)})

          Req.Test.json(
            conn,
            answer(~s({"text": "Hello.", "language": "en"}), %{
              "model" => "google/gemini-2.5-flash"
            })
          )
      end
    end)

    # The endpoint first: creating one refreshes a running catalogue.
    {:ok, ep} =
      PhoenixKitAI.create_endpoint(%{
        name: "Hear #{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: "google/gemini-2.5-flash",
        api_key: "sk-or-v1-test"
      })

    pid =
      start_supervised!(
        {Capabilities, initial_refresh: :never, refresh_interval: :infinity, retry_backoff: []}
      )

    Req.Test.allow(__MODULE__, self(), pid)
    assert :ok = Capabilities.refresh()

    settings = %{
      "endpoint" => ep.uuid,
      "audio" => "data:audio/wav;base64," <> Base.encode64(wav()),
      "reasoning_off" => true
    }

    assert {:ok, %{"text" => "Hello."}, _} = AutomationNodes.run_transcribe(%{}, settings, @ctx)
    assert [body] = bodies()
    assert body["reasoning"] == %{"enabled" => false}
  end
end
