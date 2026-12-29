defmodule PhoenixKitAI.SweepFixesTest do
  @moduledoc """
  Fixes from the whole-module sweep: provider answers the parsers misread,
  calls that went out (or were priced) wrongly, and node settings that
  failed only at run time.
  """

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope

  alias PhoenixKitAI.{
    AutomationNodes,
    Completion,
    Endpoint,
    GuardBlocks,
    Prompt,
    StructuredOutput,
    TranslateWorker,
    Translation
  }

  alias PhoenixKitAI.Components.AITranslate.FormGlue
  alias PhoenixKitAI.Providers.{BedrockConverse, ElevenLabs, HTTP}

  @model "google/gemma-4-26b"
  @tokens %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
  @ctx %{cost_tag: "automation:sweep", node_id: "n", budget_left: nil}

  setup do
    PhoenixKitAI.enable_system()
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)

    {:ok, ep} =
      PhoenixKitAI.create_endpoint(%{
        name: "Sweep #{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: @model,
        api_key: "sk-or-v1-test",
        temperature: 0.7,
        max_tokens: 4096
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
      body = if raw == "", do: %{}, else: JSON.decode!(raw)
      send(test, {:body, body})
      Req.Test.json(conn, reply.(body))
    end)
  end

  defp bodies(acc \\ []) do
    receive do
      {:body, body} -> bodies([body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp latest_row(ep) do
    PhoenixKitAI.list_requests() |> elem(0) |> Enum.find(&(&1.endpoint_uuid == ep.uuid))
  end

  describe "content sent as a list of parts" do
    @parts [
      %{"type" => "thinking", "thinking" => [%{"type" => "text", "text" => "Hmm."}]},
      %{"type" => "text", "text" => "Par"},
      %{"type" => "text", "text" => "is"}
    ]

    test "reads as the text of its text parts, the thinking as reasoning" do
      response = answer(@parts)

      assert Completion.extract_content(response) == {:ok, "Paris"}
      assert Completion.extract_reasoning(response) == "Hmm."
      refute Completion.empty_answer?(response)
    end

    test "a translation answered so is parsed, not refused" do
      assert {:ok, %{"title" => "Hola"}} =
               Translation.handle_ai_response(
                 answer([%{"type" => "text", "text" => "---TITLE---\nHola"}]),
                 %{"title" => "Hello"}
               )
    end
  end

  test "OpenAI's image usage names (input_tokens / output_tokens) are read" do
    usage = Completion.extract_usage(%{"usage" => %{"input_tokens" => 7, "output_tokens" => 3}})
    assert %{prompt_tokens: 7, completion_tokens: 3} = usage
  end

  test "a <think> block with braces before the JSON does not hide the JSON" do
    text = ~s(<think>The shape is {"a": ...}</think>\n{"a": 1})
    assert StructuredOutput.parse(text, true) == {:ok, %{"a" => 1}}
  end

  describe "a translation" do
    test "cut off at the output limit is an error, not a saved fragment" do
      response =
        answer("---TITLE---\nBonj", %{
          "choices" => [
            %{
              "finish_reason" => "length",
              "message" => %{"role" => "assistant", "content" => "---TITLE---\nBonj"}
            }
          ]
        })

      assert {:error, {:ai_error, {:output_truncated, nil}}} =
               Translation.handle_ai_response(response, %{"title" => "Hello"})
    end

    test "an unexpected response is reported by its shape, never itself" do
      response = %{"choices" => [%{"message" => %{"content" => nil, "reasoning" => "secret"}}]}

      assert {:error, {:ai_error, {:unexpected_response, shape}}} =
               Translation.handle_ai_response(response, %{"title" => "Hello"})

      refute inspect(shape) =~ "secret"
    end

    test "is the asking person's call: per-user rules apply", %{ep: ep} do
      user = Fixtures.confirmed_user_fixture().uuid

      {:ok, prompt} =
        PhoenixKitAI.create_prompt(%{
          name: "Sweep-T-#{System.unique_integer([:positive])}",
          content: "Translate to {{TargetLanguage}}: {{SourceFields}}"
        })

      stub(fn _ -> answer("---TITLE---\nHola") end)

      assert {:ok, %{"title" => "Hola"}} =
               Translation.translate_fields(
                 ep.uuid,
                 prompt.uuid,
                 "en",
                 "es",
                 %{"title" => "Hello"},
                 actor_uuid: user
               )

      assert latest_row(ep).user_uuid == user
    end

    test "an empty answer is asked again", %{ep: ep} do
      {:ok, prompt} =
        PhoenixKitAI.create_prompt(%{
          name: "Sweep-E-#{System.unique_integer([:positive])}",
          content: "Translate to {{TargetLanguage}}: {{SourceFields}}"
        })

      counter = :counters.new(1, [])

      stub(fn _ ->
        :counters.add(counter, 1, 1)
        if :counters.get(counter, 1) == 1, do: answer(""), else: answer("---TITLE---\nHola")
      end)

      assert {:ok, %{"title" => "Hola"}} =
               Translation.translate_fields(ep.uuid, prompt.uuid, "en", "es", %{
                 "title" => "Hello"
               })

      assert :counters.get(counter, 1) == 2
    end
  end

  test "an adapter that throws fails the job cleanly" do
    ctx = %{
      adapter: __MODULE__.ThrowingAdapter,
      resource: %{},
      target: "es",
      actor: nil,
      source_hash: nil
    }

    assert {:error, {:exception, "throw: " <> _}} =
             TranslateWorker.safe_put_translation(ctx, %{"title" => "Hola"}, %{"title" => "Hi"})
  end

  defmodule ThrowingAdapter do
    def put_translation(_resource, _lang, _fields, _opts), do: throw(:boom)
  end

  describe "provider answers" do
    test "an error beside an empty choices list is an error", %{ep: ep} do
      stub(fn _ -> %{"choices" => [], "error" => %{"code" => 504, "message" => "Timeout"}} end)
      assert {:error, {:api_error, 504}} = PhoenixKitAI.ask(ep.uuid, "Hi")
    end

    test "finish_reason \"error\" is an error, not an answer", %{ep: ep} do
      stub(fn _ ->
        answer("Par", %{
          "choices" => [
            %{
              "finish_reason" => "error",
              "error" => %{"code" => 502, "message" => "Provider returned error"},
              "message" => %{"role" => "assistant", "content" => "Par"}
            }
          ]
        })
      end)

      assert {:error, {:api_error, 502}} = PhoenixKitAI.ask(ep.uuid, "Hi")
    end

    test "a Bedrock answer whose message is not an object does not raise" do
      response = BedrockConverse.response(%{"output" => %{"message" => "bad"}}, "m")
      assert {:ok, content} = Completion.extract_content(response)
      assert content in [nil, ""]
    end

    test "an ElevenLabs JSON error sent with a 200 is not audio" do
      assert {:error, :invalid_audio_response} =
               ElevenLabs.decode_speech(~s({"detail":{"status":"quota_exceeded"}}), false)

      assert {:ok, <<1, 2, 3>>, nil} = ElevenLabs.decode_speech(<<1, 2, 3>>, false)
    end

    test "an embedding entry that is not one is an invalid answer", %{ep: ep} do
      stub(fn _ -> %{"data" => [nil]} end)
      assert {:error, :invalid_response_format} = PhoenixKitAI.embed(ep.uuid, "alpha")

      stub(fn _ -> %{"data" => [%{"index" => -1, "embedding" => [0.1]}]} end)
      assert {:error, :invalid_response_format} = PhoenixKitAI.embed(ep.uuid, "alpha")
    end
  end

  describe "input refused before any call" do
    test "blank speech and blank embedding text", %{ep: ep} do
      stub(fn _ -> flunk("no call expected") end)

      assert {:error, :empty_input} = PhoenixKitAI.speak(ep.uuid, "   ")
      assert {:error, :empty_input} = PhoenixKitAI.embed(ep.uuid, "")
      assert {:error, :empty_input} = PhoenixKitAI.embed_many(ep.uuid, ["alpha", " "])
      assert bodies() == []
    end

    test "complete_with_system_prompt with no user message", %{ep: ep} do
      assert {:error, :empty_input} =
               PhoenixKitAI.complete_with_system_prompt(ep.uuid, "anything", %{}, nil)
    end
  end

  test "complete_with_system_prompt sends the prompt's own system prompt", %{ep: ep} do
    {:ok, prompt} =
      PhoenixKitAI.create_prompt(%{
        name: "Sweep-S-#{System.unique_integer([:positive])}",
        system_prompt: "You are a {{Role}}.",
        content: "Answer in {{Lang}}."
      })

    stub(fn _ -> answer("ok") end)

    assert {:ok, _} =
             PhoenixKitAI.complete_with_system_prompt(
               ep.uuid,
               prompt.uuid,
               %{"Role" => "pirate", "Lang" => "French"},
               "Hello"
             )

    [%{"messages" => [system | _]}] = bodies()
    assert system["content"] == "You are a pirate.\n\nAnswer in French."
  end

  test "the row records the sampling the call sent, not the endpoint's", %{ep: ep} do
    stub(fn _ -> answer("ok") end)
    assert {:ok, _} = PhoenixKitAI.ask(ep.uuid, "Hi", temperature: 0, max_tokens: 64)

    metadata = latest_row(ep).metadata
    assert metadata["temperature"] == 0
    assert metadata["max_tokens"] == 64
  end

  test "translate_query turns thinking off and treats en-US as English", %{ep: ep} do
    stub(fn _ -> answer("sleeping cat") end)

    assert PhoenixKitAI.translate_query(ep.uuid, "спящая кошка") == "sleeping cat"
    [body] = bodies()
    assert body["reasoning"] == %{"enabled" => false} or body["reasoning"]["enabled"] == false

    assert PhoenixKitAI.translate_query(ep.uuid, "sleeping cat", to: "en-US") == "sleeping cat"
    assert bodies() == []
  end

  describe "unpriced_calls: :refuse" do
    setup do
      Application.put_env(:phoenix_kit_ai, :unpriced_calls, :refuse)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :unpriced_calls) end)
    end

    test "prices a call by the model it sends, not the endpoint's own" do
      {:ok, ep} =
        PhoenixKitAI.create_endpoint(
          %{
            name: "Priced #{System.unique_integer([:positive])}",
            provider: "mistral",
            base_url: "https://api.mistral.ai/v1",
            model: "mistral-small-latest",
            api_key: "sk-test",
            provider_settings: %{
              "pricing" => %{
                "input" => "0.10",
                "output" => "0.30",
                "model" => "mistral-small-latest"
              }
            }
          },
          scope: Scope.for_user(Fixtures.admin_fixture())
        )

      stub(fn _ -> answer("ok") end)

      assert {:error, {:unpriced_model, "nobody/knows"}} =
               PhoenixKitAI.ask(ep.uuid, "Hi", model: "nobody/knows")

      assert bodies() == []
    end
  end

  describe "endpoint changeset" do
    test "max_tokens, top_k and dimensions must be above 0" do
      for field <- [:max_tokens, :top_k, :dimensions] do
        changeset =
          Endpoint.changeset(
            %Endpoint{},
            %{name: "x", provider: "openrouter", model: "a/b"}
            |> Map.put(field, 0)
          )

        refute changeset.valid?, "#{field} 0 passed"
      end
    end

    test "an endpoint made with no key stores an empty one, not a NOT NULL violation" do
      assert {:ok, ep} =
               PhoenixKitAI.create_endpoint(%{
                 name: "Keyless #{System.unique_integer([:positive])}",
                 provider: "openrouter",
                 model: "a/b"
               })

      assert ep.api_key in [nil, ""]
    end
  end

  test "a leading digit in a variable name is valid, as it is substituted" do
    assert Prompt.valid_content?("Hi {{1st_name}}")
    assert {:ok, "Hi Ann"} = Prompt.render_content("Hi {{1st_name}}", %{"1st_name" => "Ann"})
  end

  test "a block is private when its group became private after it was set" do
    :ok = PhoenixKit.ModuleRegistry.register(PhoenixKitAI.Test.FakeGuardTasks)
    on_exit(fn -> PhoenixKit.ModuleRegistry.unregister(PhoenixKitAI.Test.FakeGuardTasks) end)

    # Stored as not private, in a group whose task is private now.
    assert GuardBlocks.private_block?(%{private: false, block_group: "test.private"})
    refute GuardBlocks.private_block?(%{private: false, block_group: "no.such.group"})
    assert GuardBlocks.private_block?(%{private: true, block_group: "no.such.group"})
  end

  describe "node settings checked before any call" do
    @png "data:image/png;base64," <>
           Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>)

    test "Tags' How many", %{ep: ep} do
      stub(fn _ -> flunk("no call expected") end)

      for count <- [0, -3, "x", 1000] do
        assert {:error, {:fatal, {:invalid_setting, "count"}}} =
                 AutomationNodes.run_tags(
                   %{},
                   %{"endpoint" => ep.uuid, "image" => @png, "count" => count},
                   @ctx
                 )
      end
    end

    test "Classify's Drop labels below", %{ep: ep} do
      stub(fn _ -> flunk("no call expected") end)

      assert {:error, {:fatal, {:invalid_setting, "min_confidence"}}} =
               AutomationNodes.run_classify(
                 %{},
                 %{
                   "endpoint" => ep.uuid,
                   "text" => "a cat",
                   "labels" => ["cat", "dog"],
                   "min_confidence" => 50
                 },
                 @ctx
               )
    end

    test "Embed's Dimensions", %{ep: ep} do
      stub(fn _ -> flunk("no call expected") end)

      assert {:error, {:fatal, {:invalid_setting, "dimensions"}}} =
               AutomationNodes.run_embed(
                 %{},
                 %{"endpoint" => ep.uuid, "text" => "a cat", "dimensions" => 0},
                 @ctx
               )
    end

    test "Video frames with no video says so" do
      assert {:error, {:fatal, :video_came_out_empty}} =
               AutomationNodes.run_video_frames(%{}, %{"video" => nil}, @ctx)
    end
  end

  test "Transcribe offers Max tokens and Temperature" do
    node = Enum.find(AutomationNodes.nodes(), &(&1.key == "ai.transcribe"))
    keys = Enum.map(node.settings, & &1.key)
    assert "max_tokens" in keys and "temperature" in keys
  end

  test "Describe reads a prompt that resolved to a map as text", %{ep: ep} do
    stub(fn _ -> answer("A cat.") end)

    assert {:ok, %{"text" => "A cat."}, _meta} =
             AutomationNodes.run_describe(
               %{},
               %{"endpoint" => ep.uuid, "image" => @png, "prompt" => %{"focus" => "the cat"}},
               @ctx
             )

    [body] = bodies()
    assert JSON.encode!(body["messages"]) =~ "focus"
  end

  test "Judge reads text that resolved to a number as text", %{ep: ep} do
    stub(fn _ -> answer("{}") end)

    # It used to raise on the number; now the text goes out as "42".
    AutomationNodes.run_judge(%{}, %{"endpoint" => ep.uuid, "text" => 42}, @ctx)
    assert Enum.any?(bodies(), &(JSON.encode!(&1["messages"]) =~ "42"))
  end

  describe "discovery and pricing" do
    test "a model list with rows that are not models keeps the models" do
      stub(fn _ -> %{"data" => [nil, %{"name" => "No id"}, %{"id" => "a/b"}]} end)

      assert {:ok, [%PhoenixKitAI.AIModel{id: "a/b"}]} =
               PhoenixKitAI.OpenRouterClient.fetch_models("sk-x")
    end

    test "an error sent with a 200 is not a valid key" do
      stub(fn _ -> %{"error" => %{"code" => 401, "message" => "No auth"}} end)
      assert {:error, :invalid_api_key} = PhoenixKitAI.OpenRouterClient.validate_api_key("sk-x")
    end

    test "a 502 whose HTML claims to be JSON keeps its status" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(502, "<html>502 Bad Gateway</html>")
      end)

      assert {:ok, %{status: 502}} =
               HTTP.post_json("https://api.example.com/x", [], %{})
    end

    test "a named connection of a plain provider is still read as one" do
      assert PhoenixKitAI.Capabilities.source_kind("openai:work", "https://proxy.example.com/v1") ==
               :plain
    end

    test "a manual price names its model: another answering model is priced by the table" do
      endpoint = %{
        provider: "anthropic",
        base_url: "https://api.anthropic.com/v1",
        model: "claude-haiku-4-5",
        provider_settings: %{
          "pricing" => %{"model" => "claude-haiku-4-5", "input" => "0.01", "output" => "0.01"}
        }
      }

      assert {_cost, %{cost_source: "table"}} =
               PhoenixKitAI.CallCost.for_call(endpoint, "claude-opus-4-6", nil, 1000, 1000)

      assert {_cost, %{cost_source: "manual"}} =
               PhoenixKitAI.CallCost.for_call(endpoint, "claude-haiku-4-5", nil, 1000, 1000)
    end
  end

  describe "speech" do
    defp speech_stream(cost_literal) do
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test, {:body, JSON.decode!(raw)})

        piece = ~s({"choices":[{"delta":{"audio":{"data":"#{Base.encode64(<<0, 0, 1, 0>>)}"}}}]})

        usage =
          ~s({"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":9,"cost":#{cost_literal}}})

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, "data: #{piece}\n\ndata: #{usage}\n\ndata: [DONE]\n\n")
      end)
    end

    test "a provider cost with more places than the column is rounded, and the row written" do
      speech_stream("0.0012345678901234567")

      {:ok, ep} =
        PhoenixKitAI.create_endpoint(%{
          name: "Speaker #{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: "openai/gpt-audio-mini",
          api_key: "sk-or-v1-test"
        })

      assert {:ok, %{cost: %Decimal{}, request_uuid: uuid}} = PhoenixKitAI.speak(ep.uuid, "Hi")
      assert is_binary(uuid)
    end

    test "a blank voice is no voice: the stored default is used" do
      speech_stream("0.001")

      {:ok, ep} =
        PhoenixKitAI.create_endpoint(%{
          name: "Speaker #{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: "openai/gpt-audio-mini",
          api_key: "sk-or-v1-test",
          provider_settings: %{"voice" => "casual_male"}
        })

      assert {:ok, _} = PhoenixKitAI.speak(ep.uuid, "Hi", voice: "")
      [body] = bodies()
      assert body["audio"]["voice"] == "casual_male"
    end
  end

  describe "found in the second round" do
    test "an answer cut off at Max tokens ends the step instead of paying again", %{ep: ep} do
      stub(fn _ ->
        answer("", %{
          "choices" => [
            %{"finish_reason" => "length", "message" => %{"role" => "assistant", "content" => ""}}
          ]
        })
      end)

      assert {:error, {:fatal, {:output_truncated, _}}} =
               AutomationNodes.run_chat(
                 %{},
                 %{
                   "endpoint" => ep.uuid,
                   "prompt" => "Hi",
                   "format" => "json",
                   "schema" => %{"type" => "object"}
                 },
                 @ctx
               )
    end

    test "Video frames' Frames and Frame width are checked before the download" do
      for {key, value} <- [{"frames", 100}, {"frames", "nope"}, {"width", 10}] do
        assert {:error, {:fatal, {:invalid_setting, ^key}}} =
                 AutomationNodes.run_video_frames(%{}, %{"video" => nil, key => value}, @ctx)
      end
    end

    test "judging by a preset that does not exist is an error, not a raise", %{ep: ep} do
      assert {:error, {:invalid_criteria, :quality}} =
               PhoenixKitAI.Judging.judge(ep.uuid, {:text, "a caption"}, :quality)
    end

    test "a translation that raised is kept as the exception's kind, not its message", %{ep: ep} do
      {:ok, prompt} =
        PhoenixKitAI.create_prompt(%{
          name: "Sweep-R-#{System.unique_integer([:positive])}",
          content: "Translate to {{TargetLanguage}}: {{SourceFields}}"
        })

      Req.Test.stub(__MODULE__, fn _conn -> raise "secret body text" end)

      assert {:error, {:ai_error, reason}} =
               Translation.translate_fields(ep.uuid, prompt.uuid, "en", "es", %{"title" => "Hi"})

      refute inspect(reason) =~ "secret"
    end
  end

  describe "found in the third round" do
    test "a text answer cut off at the output limit says so", %{ep: ep} do
      stub(fn _ ->
        answer("Par", %{
          "choices" => [
            %{
              "finish_reason" => "length",
              "message" => %{"role" => "assistant", "content" => "Par"}
            }
          ]
        })
      end)

      assert {:ok, %{"truncated" => true}} = PhoenixKitAI.ask(ep.uuid, "Capital of France?")

      stub(fn _ -> answer("Paris") end)
      assert {:ok, response} = PhoenixKitAI.ask(ep.uuid, "Capital of Spain?")
      refute Map.has_key?(response, "truncated")
    end
  end

  describe "found reviewing the diff" do
    test "a reasoning tag inside a JSON string value is the answer's own text" do
      text = ~s({"text":"<think>literal</think>"})
      assert StructuredOutput.parse(text, true) == {:ok, %{"text" => "<think>literal</think>"}}
    end

    test "a confidence past a float's range is an invalid setting, not a raise", %{ep: ep} do
      assert {:error, {:fatal, {:invalid_setting, "min_confidence"}}} =
               AutomationNodes.run_classify(
                 %{},
                 %{
                   "endpoint" => ep.uuid,
                   "text" => "a cat",
                   "labels" => ["cat", "dog"],
                   "min_confidence" => String.duplicate("9", 400)
                 },
                 @ctx
               )
    end
  end

  describe "found in the second review of the diff" do
    test "a scoped job's events leave the form alone" do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          ai_in_flight: ["fr"],
          ai_dispatched: ["fr"],
          ai_progress: 0,
          ai_total: 1,
          ai_status: :in_progress
        }
      }

      for {event, payload} <- [
            {:translation_started, %{target_lang: "de", resource_scope: "2"}},
            {:translation_completed,
             %{target_lang: "fr", resource_scope: "2", fields: %{"title" => "v2"}}},
            {:translation_failed, %{target_lang: "fr", resource_scope: "2", reason: :x}}
          ] do
        assert FormGlue.handle_ai_translation_event(socket, event, payload, fn s, _ -> s end) ==
                 socket
      end
    end

    test "translate_query clears the endpoint's reasoning effort and budget", %{ep: ep} do
      {:ok, ep} =
        PhoenixKitAI.update_endpoint(ep, %{
          reasoning_enabled: true,
          reasoning_effort: "high",
          reasoning_max_tokens: 4000
        })

      stub(fn _ -> answer("sleeping cat") end)
      assert PhoenixKitAI.translate_query(ep.uuid, "спящая кошка") == "sleeping cat"
      [body] = bodies()
      assert body["reasoning"] == %{"enabled" => false}
    end

    test "a blank embedding text is refused before the role's prefix and before any batch",
         %{ep: ep} do
      stub(fn _ -> flunk("no call expected") end)

      {:ok, e5} =
        PhoenixKitAI.create_endpoint(%{
          name: "Sweep-E5-#{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: "intfloat/multilingual-e5-large",
          api_key: "sk-or-v1-test"
        })

      assert {:error, :empty_input} = PhoenixKitAI.embed(e5.uuid, "", role: :query)

      assert {:error, :empty_input} =
               PhoenixKitAI.embed_many(ep.uuid, ["alpha", " "], batch_size: 1, cache: false)

      assert bodies() == []
    end

    test "a map variable goes into a prompt as JSON, not a raise" do
      prompt = %Prompt{content: "Answer.", system_prompt: "Context: {{context}}"}

      assert {:ok, ~s(Context: {"country":"France"})} =
               Prompt.render_system_prompt(prompt, %{"context" => %{"country" => "France"}})
    end

    test "a translation's own retry_on is kept, and a null answer says why", %{ep: ep} do
      {:ok, prompt} =
        PhoenixKitAI.create_prompt(%{
          name: "Sweep-R-#{System.unique_integer([:positive])}",
          content: "Translate to {{TargetLanguage}}: {{SourceFields}}"
        })

      stub(fn _ -> answer("") end)

      assert {:error, _} =
               Translation.translate_fields(
                 ep.uuid,
                 prompt.uuid,
                 "en",
                 "es",
                 %{"title" => "Hello"},
                 retry_on: []
               )

      assert length(bodies()) == 1

      cut =
        answer(nil, %{
          "choices" => [
            %{
              "finish_reason" => "length",
              "message" => %{"role" => "assistant", "content" => nil}
            }
          ]
        })

      assert {:error, {:ai_error, {:output_truncated, nil}}} =
               Translation.handle_ai_response(cut, %{"title" => "Hello"})
    end

    test "translation sees a chat endpoint past a page of embedding ones", %{ep: ep} do
      {:ok, _} = PhoenixKitAI.update_endpoint(ep, %{enabled: false})

      for i <- 1..21 do
        {:ok, _} =
          PhoenixKitAI.create_endpoint(%{
            name: "Sweep-Emb-#{i}-#{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "openai/text-embedding-3-small",
            api_key: "sk-or-v1-test",
            sort_order: 1
          })
      end

      {:ok, chat} =
        PhoenixKitAI.create_endpoint(%{
          name: "Sweep-Chat-#{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: @model,
          api_key: "sk-or-v1-test",
          sort_order: 1000
        })

      assert {chat.uuid, chat.name} in PhoenixKitAI.Translations.list_endpoints()
    end

    test "Video frames takes a whole number written as a float" do
      for settings <- [%{"frames" => "8.0"}, %{"width" => "640.0"}, %{"frames" => 8.0}] do
        assert {:error, {:fatal, :video_came_out_empty}} =
                 AutomationNodes.run_video_frames(%{}, Map.put(settings, "video", nil), @ctx)
      end

      assert {:error, {:fatal, {:invalid_setting, "frames"}}} =
               AutomationNodes.run_video_frames(%{}, %{"video" => nil, "frames" => "8.5"}, @ctx)
    end
  end
end
