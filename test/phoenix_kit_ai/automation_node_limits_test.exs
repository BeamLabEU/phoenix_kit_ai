defmodule PhoenixKitAI.AutomationNodeLimitsTest do
  @moduledoc """
  "Max tokens" and "Temperature" on the nodes that ask a model.
  """

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  alias PhoenixKitAI.AutomationNodes

  @model "google/gemma-4-26b"
  @tokens %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
  @png "data:image/png;base64," <>
         Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>)
  @ctx %{cost_tag: "automation:limits", node_id: "n", budget_left: nil}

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
        name: "Limits #{System.unique_integer([:positive])}",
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

  defp text_cases(ep) do
    e = ep.uuid

    [
      {"ai.judge", &AutomationNodes.run_judge/3,
       %{"endpoint" => e, "text" => "A caption.", "preset" => "custom", "criteria" => @criteria},
       @judged},
      {"ai.classify", &AutomationNodes.run_classify/3,
       %{"endpoint" => e, "text" => "Meow.", "labels" => ["cat", "dog"]}, @classified},
      {"ai.chat", &AutomationNodes.run_chat/3, %{"endpoint" => e, "prompt" => "Hi"}, "Fine."}
    ]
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

  defp setting(key, name) do
    node = Enum.find(AutomationNodes.nodes(), &(&1.key == key))
    Enum.find(node.settings, &(&1.key == name))
  end

  describe "Max tokens and Temperature" do
    test "are offered, blank by default, on every node that asks a chat or vision model" do
      for key <- ~w(ai.describe ai.judge ai.classify ai.tags ai.read_text ai.chat) do
        assert %{type: :integer} = max = setting(key, "max_tokens"), key
        assert %{type: :number} = temp = setting(key, "temperature"), key
        refute Map.has_key?(max, :default), key
        refute Map.has_key?(temp, :default), key
      end

      # Chat says a value replaces the endpoint's own; a picture node that
      # nothing is sent when blank.
      assert setting("ai.chat", "temperature").help =~ "the endpoint's own Temperature"
      assert setting("ai.describe", "max_tokens").help =~ "none is sent"
      assert setting("ai.judge", "max_tokens").help =~ "the endpoint's own value"
    end

    test "reach the request on every node, pictures and text alike", %{ep: ep} do
      for {key, run, settings, content} <- picture_cases(ep) ++ text_cases(ep) do
        PhoenixKitAI.RequestCache.clear()
        stub(fn _ -> answer(content) end)
        settings = Map.merge(settings, %{"max_tokens" => 321, "temperature" => 0.25})

        assert {:ok, _, _} = run.(%{}, settings, @ctx), key
        assert [body] = bodies(), key
        assert body["max_tokens"] == 321, key
        assert body["temperature"] == 0.25, key
      end
    end

    test "blank sends nothing on a picture, and changes neither request nor cache key", %{
      ep: ep
    } do
      for {key, run, settings, content} <- picture_cases(ep) ++ text_cases(ep) do
        PhoenixKitAI.RequestCache.clear()
        stub(fn _ -> answer(content) end)

        assert {:ok, _, _} = run.(%{}, settings, @ctx), key
        assert [body] = bodies(), key

        if settings["image"] do
          refute Map.has_key?(body, "max_tokens"), key
          refute Map.has_key?(body, "temperature"), key
        end

        # The same node with the settings left blank: the same request...
        blank = Map.merge(settings, %{"max_tokens" => nil, "temperature" => "  "})
        assert {:ok, _, _} = run.(%{}, blank, @ctx), key
        assert bodies() == [body], key

        # ...and the same cache key: with the cache on, a hit and no call.
        Application.put_env(:phoenix_kit_ai, :request_cache, default: true)

        try do
          assert {:ok, _, _} = run.(%{}, settings, @ctx), key
          assert [_] = bodies(), key
          assert {:ok, _, _} = run.(%{}, blank, @ctx), key
          assert bodies() == [], key
        after
          Application.delete_env(:phoenix_kit_ai, :request_cache)
        end
      end
    end

    test "on Chat a value replaces the endpoint's stored one; blank keeps it" do
      {:ok, ep} =
        PhoenixKitAI.create_endpoint(%{
          name: "Stored #{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: @model,
          api_key: "sk-or-v1-test",
          temperature: 0.9,
          max_tokens: 4000
        })

      stub(fn _ -> answer("Fine.") end)
      settings = %{"endpoint" => ep.uuid, "prompt" => "Hi"}

      assert {:ok, _, _} = AutomationNodes.run_chat(%{}, settings, @ctx)
      assert [%{"temperature" => 0.9, "max_tokens" => 4000}] = bodies()

      PhoenixKitAI.RequestCache.clear()
      settings = Map.merge(settings, %{"temperature" => 0, "max_tokens" => 200})
      assert {:ok, _, _} = AutomationNodes.run_chat(%{}, settings, @ctx)
      assert [%{"temperature" => 0, "max_tokens" => 200}] = bodies()
    end

    test "a value out of range fails the step for good, before any call", %{ep: ep} do
      bad = [
        {"max_tokens", 0},
        {"max_tokens", -5},
        {"max_tokens", 1.5},
        {"max_tokens", "many"},
        {"temperature", 2.5},
        {"temperature", -0.1},
        {"temperature", "warm"},
        {"temperature", String.duplicate("9", 309)},
        {"temperature", true}
      ]

      stub(fn _ -> answer("x") end)

      for {key, run, settings, _} <- picture_cases(ep) ++ text_cases(ep),
          {name, value} <- bad do
        assert {:error, {:fatal, {:invalid_setting, ^name}}} =
                 run.(%{}, Map.put(settings, name, value), @ctx),
               "#{key} #{name}=#{inspect(value)}"
      end

      assert bodies() == []

      assert PhoenixKitAI.Errors.message({:invalid_setting, "max_tokens"}) =~ "Max tokens"
      assert PhoenixKitAI.Errors.message({:invalid_setting, "temperature"}) =~ "0 to 2"
    end

    test "numbers given as text are read, and the edges of the range are allowed", %{ep: ep} do
      stub(fn _ -> answer("A cat.") end)
      settings = %{"endpoint" => ep.uuid, "image" => @png}

      for {max, temp, want_max, want_temp} <- [{"64", "2", 64, 2.0}, {1, 0, 1, 0}] do
        PhoenixKitAI.RequestCache.clear()
        s = Map.merge(settings, %{"max_tokens" => max, "temperature" => temp})
        assert {:ok, _, _} = AutomationNodes.run_describe(%{}, s, @ctx)
        assert [%{"max_tokens" => ^want_max, "temperature" => t}] = bodies()
        assert t == want_temp
      end
    end
  end
end
