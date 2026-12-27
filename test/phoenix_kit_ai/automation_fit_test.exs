defmodule PhoenixKitAI.AutomationFitTest do
  @moduledoc """
  Fixes from running THE BANK's indexing pipeline through the Automation
  nodes: the run's ceiling is its whole budget, an endpoint's excluded
  providers survive a retry, empty structured and vision answers rotate,
  final errors are final, and the smaller node settings.
  """

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  import Ecto.Query

  alias PhoenixKitAI.{AutomationNodes, Completion, Request}
  alias PhoenixKitAI.Test.Repo, as: TestRepo
  alias PhoenixKitAI.Web.EndpointForm

  @model "google/gemma-4-26b"
  @tokens %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
  @png "data:image/png;base64," <>
         Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>)

  setup do
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)
    :ok
  end

  defp endpoint(attrs \\ %{}) do
    {:ok, ep} =
      PhoenixKitAI.create_endpoint(
        Map.merge(
          %{
            name: "Fit #{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: @model,
            api_key: "sk-or-v1-test"
          },
          attrs
        )
      )

    ep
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

  defp rows(ep),
    do:
      TestRepo.all(
        from(r in Request, where: r.endpoint_uuid == ^ep.uuid, order_by: r.inserted_at)
      )

  # Moves the endpoint's usage rows to `at`.
  defp stamp(ep, at),
    do:
      TestRepo.update_all(from(r in Request, where: r.endpoint_uuid == ^ep.uuid),
        set: [inserted_at: at]
      )

  describe "the run's ceiling" do
    test "is the run's whole budget: a $1 run that spent $0.60 still calls" do
      ep = endpoint()
      started = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.truncate(:second)

      # Earlier steps of the run spent $0.60.
      stub_sequence([answer("first", %{"usage" => Map.put(@tokens, "cost", 0.6)})])

      assert {:ok, _} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 run: "automation:budget-run",
                 cache: false
               )

      stub_sequence([answer("second")])

      ctx = %{
        cost_tag: "automation:budget-run",
        node_id: "chat",
        budget: Decimal.new("1.00"),
        budget_left: Decimal.new("0.40"),
        run_started_at: started
      }

      assert {:ok, %{"text" => "second"}, _} =
               AutomationNodes.run_chat(%{}, %{"endpoint" => ep.uuid, "prompt" => "hi"}, ctx)
    end

    test "still stops the run once its whole budget is spent" do
      ep = endpoint()
      started = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.truncate(:second)
      stub_sequence([answer("first", %{"usage" => Map.put(@tokens, "cost", 1.2)})])

      assert {:ok, _} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 run: "automation:spent-run",
                 cache: false
               )

      # `budget_left` says there is room (a stale figure): the refusal has to
      # come from the whole budget against what the run's rows add up to.
      ctx = %{
        cost_tag: "automation:spent-run",
        node_id: "chat",
        budget: Decimal.new("1.00"),
        budget_left: Decimal.new("0.40"),
        run_started_at: started
      }

      assert {:error, {:fatal, {:run_budget_reached, _}}} =
               AutomationNodes.run_chat(%{}, %{"endpoint" => ep.uuid, "prompt" => "hi"}, ctx)
    end
  end

  describe "the run's ceiling with an Automation that passes only budget_left" do
    test "a call made earlier in this second counts against the remainder" do
      ep = endpoint()
      started = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.truncate(:second)
      stub_sequence([answer("first", %{"usage" => Map.put(@tokens, "cost", 0.6)})])

      assert {:ok, _} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 run: "automation:left-run",
                 cache: false
               )

      # Logged in this same second: this step's own retry or fallback, which
      # the remainder must cover. (A previous step that ended in this second
      # counts too: the run then stops early, never overspends.)
      ctx = %{cost_tag: "automation:left-run", node_id: "chat", run_started_at: started}
      stamp(ep, DateTime.truncate(DateTime.utc_now(), :second))

      assert {:error, {:fatal, {:run_budget_reached, _}}} =
               AutomationNodes.run_chat(
                 %{},
                 %{"endpoint" => ep.uuid, "prompt" => "hi"},
                 Map.put(ctx, :budget_left, Decimal.new("0.40"))
               )

      stub_sequence([answer("second")])

      assert {:ok, %{"text" => "second"}, _} =
               AutomationNodes.run_chat(
                 %{},
                 %{"endpoint" => ep.uuid, "prompt" => "hi"},
                 Map.put(ctx, :budget_left, Decimal.new("0.70"))
               )
    end

    test "what is spent after the step began counts against the remainder" do
      ep = endpoint()
      stub_sequence([answer("first", %{"usage" => Map.put(@tokens, "cost", 0.5)})])

      assert {:ok, _} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 run: "automation:later-run",
                 cache: false
               )

      # As if a call of this step had been logged a few seconds from now.
      stamp(ep, DateTime.utc_now() |> DateTime.add(5) |> DateTime.truncate(:second))
      stub_sequence([answer("second")])
      ctx = %{cost_tag: "automation:later-run", node_id: "chat"}
      settings = %{"endpoint" => ep.uuid, "prompt" => "hi"}

      assert {:error, {:fatal, {:run_budget_reached, _}}} =
               AutomationNodes.run_chat(
                 %{},
                 settings,
                 Map.put(ctx, :budget_left, Decimal.new("0.40"))
               )

      assert {:ok, %{"text" => "second"}, _} =
               AutomationNodes.run_chat(
                 %{},
                 settings,
                 Map.put(ctx, :budget_left, Decimal.new("0.60"))
               )
    end
  end

  describe "an endpoint's excluded providers" do
    test "are joined with a call's, never replaced" do
      ep = %PhoenixKitAI.Endpoint{
        provider: "openrouter",
        provider_settings: %{
          "provider_preferences" => %{"ignore" => ["NextBit", "Novita"], "sort" => "price"}
        }
      }

      assert Completion.provider_preferences(ep, provider: %{ignore: ["Novita", "Bad"]}) == %{
               "ignore" => ["NextBit", "Novita", "Bad"],
               "sort" => "price"
             }

      # Other keys: the call's wins.
      assert Completion.provider_preferences(ep, provider: %{sort: "latency"})["sort"] ==
               "latency"
    end

    test "stay excluded on a retry_on: retry" do
      ep =
        endpoint(%{
          provider_settings: %{"provider_preferences" => %{"ignore" => ["NextBit", "Novita"]}}
        })

      stub_sequence([
        answer("", %{"provider" => "BadHost"}),
        answer("ok", %{"provider" => "Good"})
      ])

      assert {:ok, _} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}], retry_on: [:empty])

      assert_received {:body, first}
      assert first["provider"]["ignore"] == ["NextBit", "Novita"]
      assert_received {:body, second}
      assert second["provider"]["ignore"] == ["NextBit", "Novita", "BadHost"]
    end
  end

  describe "an empty answer to a JSON request" do
    test "is asked again from another provider, its cost counted" do
      ep = endpoint()

      stub_sequence([
        answer("", %{"provider" => "Blank", "usage" => Map.put(@tokens, "cost", 0.01)}),
        answer(~s({"a": 1}), %{"provider" => "Good"})
      ])

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 schema: %{"type" => "object", "properties" => %{"a" => %{"type" => "number"}}},
                 retry_on: [:empty]
               )

      assert response["json"] == %{"a" => 1}
      assert Decimal.equal?(response["attempts_cost"], Decimal.new("0.012"))
      assert_received {:body, _first}
      assert_received {:body, second}
      assert second["provider"]["ignore"] == ["Blank"]
      assert length(rows(ep)) == 2
      # counted once: in attempts_cost, not again as an unusable answer
      assert PhoenixKitAI.take_unparsed_cost() == nil
    end

    test "an empty answer with no retry left keeps its cost for the caller" do
      ep = endpoint()

      stub_sequence([
        answer("", %{"provider" => "Blank", "usage" => Map.put(@tokens, "cost", 0.01)})
      ])

      assert {:error, {:no_json_in_response, _}} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 json: true,
                 retry_on: [:empty],
                 retry_on_attempts: 0
               )

      assert Decimal.equal?(PhoenixKitAI.take_unparsed_cost(), Decimal.new("0.01"))
    end

    test "every blank attempt is counted when none answers" do
      ep = endpoint()
      blank = answer("", %{"provider" => "Blank", "usage" => Map.put(@tokens, "cost", 0.01)})
      stub_sequence([blank, blank, blank, blank])

      assert {:error, {:no_json_in_response, _}} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 json: true,
                 retry_on: [:empty],
                 retry_on_attempts: 2
               )

      assert Decimal.equal?(PhoenixKitAI.take_unparsed_cost(), Decimal.new("0.03"))
    end

    test "a retry the run's ceiling refuses returns the refusal, not the empty answer" do
      ep = endpoint()

      stub_sequence([
        answer("", %{"provider" => "Blank", "usage" => Map.put(@tokens, "cost", 0.01)})
      ])

      # The first attempt spends the run's whole ceiling.
      assert {:error, {:run_budget_reached, "automation:capped"}} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 retry_on: [:empty],
                 run: "automation:capped",
                 run_budget: Decimal.new("0.005")
               )

      # one call reached the provider; the refused retry cost nothing
      assert [%{status: "success"}] = Enum.filter(rows(ep), &(&1.status == "success"))
      assert_received {:body, _first}
      refute_received {:body, _second}
      # the paid empty attempt is still there for a caller that books costs
      assert Decimal.equal?(PhoenixKitAI.take_unparsed_cost(), Decimal.new("0.01"))
    end

    test "a retry that fails at the provider still hands back the answer before it" do
      ep = endpoint()
      test = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, _raw, conn} = Plug.Conn.read_body(conn)
        send(test, :called)

        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0,
          do: Req.Test.json(conn, answer("", %{"provider" => "Blank"})),
          else:
            conn
            |> Plug.Conn.put_status(503)
            |> Req.Test.json(%{"error" => %{"message" => "down"}})
      end)

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 retry_on: [:empty],
                 retry_on_attempts: 1
               )

      assert Completion.empty_answer?(response)
      assert_received :called
      assert_received :called
    end

    # An answer that reasoned although told not to, but is an answer.
    defp reasoned(content),
      do:
        answer(content, %{
          "provider" => "Thinker",
          "usage" =>
            Map.merge(@tokens, %{
              "cost" => 0.01,
              "completion_tokens_details" => %{"reasoning_tokens" => 7}
            })
        })

    test "a usable answer asked again for its reasoning survives empty retries" do
      ep = endpoint()
      blank = answer("", %{"provider" => "Blank"})

      for opts <- [[json: true], [require_content: true]] do
        stub_sequence([reasoned(~s({"a": 1})), blank, blank])

        assert {:ok, response} =
                 PhoenixKitAI.complete(
                   ep.uuid,
                   [%{role: "user", content: "x"}],
                   [reasoning_enabled: false, retry_on: [:empty, :unexpected_reasoning]] ++ opts
                 )

        assert {:ok, ~s({"a": 1})} = Completion.extract_content(response)
        # every attempt once: 0.01 + 0.002 + 0.002
        assert Decimal.equal?(response["attempts_cost"], Decimal.new("0.014"))
        assert PhoenixKitAI.take_unparsed_cost() == nil
      end
    end

    test "a usable answer is not lost to a retry the run's ceiling refuses" do
      ep = endpoint()
      stub_sequence([reasoned("fine")])

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "x"}],
                 reasoning_enabled: false,
                 retry_on: [:unexpected_reasoning],
                 run: "automation:kept",
                 run_budget: Decimal.new("0.005")
               )

      assert {:ok, "fine"} = Completion.extract_content(response)
      assert Decimal.equal?(response["attempts_cost"], Decimal.new("0.01"))
    end

    test "the chat node counts the first model's empty answers when a fallback answers" do
      ep = endpoint()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        if JSON.decode!(raw)["model"] == @model,
          do:
            Req.Test.json(
              conn,
              answer("", %{"provider" => "Blank", "usage" => Map.put(@tokens, "cost", 0.01)})
            ),
          else: Req.Test.json(conn, answer("from the fallback", %{"model" => "other/model"}))
      end)

      assert {:ok, %{"text" => "from the fallback"}, %{cost: cost}} =
               AutomationNodes.run_chat(
                 %{},
                 %{"endpoint" => ep.uuid, "prompt" => "hi", "fallback_models" => "other/model"},
                 %{cost_tag: "automation:r", node_id: "c"}
               )

      # three empty answers of the first model (0.01 each) and the fallback's 0.002
      assert Decimal.equal?(cost, Decimal.new("0.032"))
    end

    test "a vision call with retry_on: [:empty] is asked again too" do
      ep = endpoint()

      stub_sequence([
        answer("", %{"provider" => "Blind"}),
        answer("A cat.", %{"provider" => "Seeing"})
      ])

      assert {:ok, %{text: "A cat."}} =
               PhoenixKitAI.describe_image(ep.uuid, @png, retry_on: [:empty])

      assert_received {:body, _first}
      assert_received {:body, second}
      assert second["provider"]["ignore"] == ["Blind"]
      # the empty attempt is billed, kept apart for the caller to book
      assert %Decimal{} = PhoenixKitAI.take_unparsed_cost()
    end

    test "the describe node books the empty attempt's cost with the answer's" do
      ep = endpoint()

      stub_sequence([
        answer("", %{"provider" => "Blind"}),
        answer("A cat.", %{"provider" => "Seeing"})
      ])

      ctx = %{cost_tag: "automation:r", node_id: "d"}

      assert {:ok, %{"text" => "A cat."}, %{cost: cost}} =
               AutomationNodes.run_describe(
                 %{},
                 %{"endpoint" => ep.uuid, "image" => @png, "format" => "text"},
                 ctx
               )

      assert Decimal.equal?(cost, Decimal.new("0.004"))
    end
  end

  describe "a node's final errors" do
    test "a criteria list that is not valid is not retried" do
      ep = endpoint()

      assert {:error, {:fatal, {:invalid_criteria, :empty}}} =
               AutomationNodes.run_judge(
                 %{},
                 %{
                   "endpoint" => ep.uuid,
                   "image" => @png,
                   "preset" => "custom",
                   "criteria" => []
                 },
                 %{cost_tag: "automation:r", node_id: "j"}
               )
    end

    test "a second attempt does not replay the first one's cached answer" do
      # Caching on for every call, as a site that turns it on has it.
      Application.put_env(:phoenix_kit_ai, :request_cache, default: true)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :request_cache) end)
      ep = endpoint()
      stub_sequence([answer(~s({"mood": "calm"})), answer(~s({"summary": "s"}))])

      settings = %{
        "endpoint" => ep.uuid,
        "prompt" => "x",
        "format" => "json",
        "schema" => %{"type" => "object", "required" => ["summary"]}
      }

      assert {:error, {:schema_mismatch, ["summary"]}} =
               AutomationNodes.run_chat(%{}, settings, %{
                 cost_tag: "automation:r",
                 node_id: "c",
                 attempt: 1
               })

      assert {:ok, %{"summary" => "s"}, _} =
               AutomationNodes.run_chat(%{}, settings, %{
                 cost_tag: "automation:r",
                 node_id: "c",
                 attempt: 2
               })
    end
  end

  test "the judge's schema names each score's range" do
    ep = endpoint()
    stub_sequence([answer(JSON.encode!(%{"scores" => %{"beauty" => 3}, "summary" => "s"}))])

    assert {:ok, _} =
             PhoenixKitAI.Judging.judge(
               ep.uuid,
               {:text, "a poem"},
               [
                 %{"key" => "beauty", "name" => "Beauty", "scale" => [0, 5]}
               ],
               reasons: false
             )

    assert_received {:body, body}
    schema = body["response_format"]["json_schema"]["schema"]

    assert schema["properties"]["scores"]["properties"]["beauty"]["description"] ==
             "A number from 0 to 5"
  end

  describe "error messages" do
    test "judging errors read as words" do
      missing = PhoenixKitAI.Errors.message({:invalid_judgement, [{"beauty", :missing}]})
      assert missing =~ "beauty"
      refute missing =~ "Unexpected error"

      mixed =
        PhoenixKitAI.Errors.message(
          {:invalid_judgement, [{"beauty", :missing}, {"light", {:out_of_range, 0.4}}]}
        )

      assert mixed =~ "beauty"
      assert mixed =~ "light"
      refute mixed =~ "Unexpected error"

      assert PhoenixKitAI.Errors.message({:invalid_judgement, [{"light", {:out_of_range, 0.4}}]}) =~
               "outside the scale"

      for reason <- [
            {:invalid_judgement, :no_json},
            {:invalid_criteria, [{:error, {:bad_scale, "x"}}]},
            {:invalid_criteria, :duplicate_keys},
            {:invalid_labels, :empty},
            {:invalid_classification, :no_labels},
            :invalid_subject,
            {:storage_write, :no_buckets_configured},
            :no_uploader
          ] do
        refute PhoenixKitAI.Errors.message(reason) =~ "Unexpected error", inspect(reason)
      end
    end
  end

  test "ai.chat tries the fallback models" do
    ep = endpoint()
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test, {:model, body["model"]})

      if body["model"] == @model,
        do:
          conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => %{"message" => "down"}}),
        else: Req.Test.json(conn, answer("from the fallback"))
    end)

    assert {:ok, %{"text" => "from the fallback"}, _} =
             AutomationNodes.run_chat(
               %{},
               %{"endpoint" => ep.uuid, "prompt" => "hi", "fallback_models" => "other/model"},
               %{cost_tag: "automation:r", node_id: "c"}
             )

    assert_received {:model, @model}
    assert_received {:model, "other/model"}
  end

  describe "ai.embed" do
    defp embed_stub(test) do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test, {:embed, JSON.decode!(raw)})

        Req.Test.json(conn, %{
          "model" => "openai/text-embedding-3-small",
          "data" => [%{"index" => 0, "embedding" => [3.0, 4.0]}],
          "usage" => %{"prompt_tokens" => 2, "total_tokens" => 2}
        })
      end)
    end

    test "keeps the model's vectors by default and says so" do
      ep = endpoint(%{model: "openai/text-embedding-3-small"})
      embed_stub(self())

      assert {:ok, %{"vector" => [3.0, 4.0], "normalized" => false}} =
               AutomationNodes.run_embed(
                 %{},
                 %{"endpoint" => ep.uuid, "text" => "hello"},
                 %{cost_tag: "automation:r", node_id: "e"}
               )
    end

    test "normalises when the node asks" do
      ep = endpoint(%{model: "openai/text-embedding-3-small"})
      embed_stub(self())

      assert {:ok, %{"vector" => [x, y], "normalized" => true}} =
               AutomationNodes.run_embed(
                 %{},
                 %{"endpoint" => ep.uuid, "text" => "hello", "normalize" => true},
                 %{cost_tag: "automation:r", node_id: "e"}
               )

      assert_in_delta x, 0.6, 1.0e-9
      assert_in_delta y, 0.8, 1.0e-9
    end

    test "a node saved before the setting keeps the model's vectors" do
      ep = endpoint(%{model: "openai/text-embedding-3-small"})
      embed_stub(self())

      assert {:ok, %{"vector" => [3.0, 4.0], "normalized" => false}} =
               AutomationNodes.run_embed(
                 %{},
                 %{"endpoint" => ep.uuid, "text" => "hello", "normalize" => false},
                 %{cost_tag: "automation:r", node_id: "e", stored: %{"text" => "hello"}}
               )
    end

    # The stored node predates the setting; a step's override still counts.
    test "a step's override on a node saved before the setting is honoured" do
      ep = endpoint(%{model: "openai/text-embedding-3-small"})
      embed_stub(self())

      assert {:ok, %{"normalized" => true}} =
               AutomationNodes.run_embed(
                 %{},
                 %{"endpoint" => ep.uuid, "text" => "hello", "normalize" => true},
                 %{cost_tag: "automation:r", node_id: "e", stored: %{"text" => "hello"}}
               )
    end
  end

  describe "ai.video_frames" do
    defmodule FakeMedia do
      @moduledoc false
      def store(bytes, name, type) do
        send(
          Application.get_env(:phoenix_kit_ai, :automation_media_test_pid),
          {:stored, name, type, byte_size(bytes)}
        )

        {:ok, "file-" <> name}
      end
    end

    setup do
      Application.put_env(:phoenix_kit_ai, :automation_media, FakeMedia)
      Application.put_env(:phoenix_kit_ai, :automation_media_test_pid, self())

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_ai, :automation_media)
        Application.delete_env(:phoenix_kit_ai, :automation_media_test_pid)
      end)
    end

    defp sample_video do
      path =
        Path.join(System.tmp_dir!(), "pk_ai_fit_video_#{System.unique_integer([:positive])}.mp4")

      {_, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-v error -f lavfi -i testsrc=duration=2:size=320x240:rate=10
          -f lavfi -i sine=frequency=440:duration=2 -shortest -c:v libx264 -pix_fmt yuv420p -c:a aac) ++
            [path]
        )

      bytes = File.read!(path)
      File.rm(path)
      "data:video/mp4;base64," <> Base.encode64(bytes)
    end

    test "keep declares inline as the value of a node saved before it existed" do
      %{settings: fields} = Enum.find(AutomationNodes.nodes(), &(&1.key == "ai.video_frames"))
      keep = Enum.find(fields, &(&1.key == "keep"))

      assert keep.default == "files"
      assert keep.absent == "inline"
    end

    @tag :ffmpeg
    test "keeps the frames and the sound as files; the item carries their ids" do
      if PhoenixKitAI.Video.available?() do
        settings = %{"video" => sample_video(), "frames" => 2, "width" => 160, "keep" => "files"}

        assert {:ok, %{"frames" => [f1, f2], "audio" => audio}} =
                 AutomationNodes.run_video_frames(%{}, settings, %{
                   run_uuid: "01a2-run-0000-000000000001",
                   node_id: "video"
                 })

        assert f1 =~ ~r/^file-run-.*-video-frame-1\.jpg$/
        assert f2 =~ "frame-2"
        assert audio =~ "sound.mp3"
        assert_received {:stored, _, "image/jpeg", _}
        assert_received {:stored, _, "audio/mpeg", _}
      end
    end

    defmodule NoOwnerMedia do
      @moduledoc false
      def store(_bytes, _name, _type), do: {:error, :no_uploader}
    end

    @tag :ffmpeg
    test "a file that cannot be stored for want of an Owner ends the step for good" do
      if PhoenixKitAI.Video.available?() do
        Application.put_env(:phoenix_kit_ai, :automation_media, NoOwnerMedia)
        settings = %{"video" => sample_video(), "frames" => 1, "width" => 160, "audio" => false}

        assert {:error, {:fatal, :no_uploader}} =
                 AutomationNodes.run_video_frames(%{}, settings, %{node_id: "video"})
      end
    end

    @tag :ffmpeg
    test "a node saved before the setting keeps the data in the item" do
      if PhoenixKitAI.Video.available?() do
        settings = %{"video" => sample_video(), "frames" => 1, "width" => 160, "keep" => "files"}

        assert {:ok, %{"frames" => ["data:image/jpeg;base64," <> _]}} =
                 AutomationNodes.run_video_frames(%{}, settings, %{stored: %{"video" => "x"}})

        refute_received {:stored, _, _, _}
      end
    end
  end

  describe "the endpoint form's routing fields" do
    test "split the typed providers" do
      assert EndpointForm.provider_list(" NextBit, Novita\nNovita ,") ==
               ["NextBit", "Novita"]
    end
  end

  test "an endpoint that requires every parameter keeps the restriction a call cannot lift" do
    ep = %PhoenixKitAI.Endpoint{
      provider: "openrouter",
      provider_settings: %{
        "provider_preferences" => %{
          "only" => ["A", "B"],
          "data_collection" => "deny",
          "require_parameters" => true,
          "allow_fallbacks" => false
        }
      }
    }

    prefs =
      Completion.provider_preferences(ep,
        provider: %{
          only: ["B", "C"],
          data_collection: "allow",
          require_parameters: false,
          allow_fallbacks: true
        }
      )

    assert prefs["only"] == ["B"]

    assert Completion.provider_preferences(ep, provider: %{only: nil})["only"] == ["A", "B"]
    assert prefs["data_collection"] == "deny"
    assert prefs["require_parameters"] == true
    assert prefs["allow_fallbacks"] == false

    # No provider both allow: the endpoint's list, never the call's.
    assert Completion.provider_preferences(ep, provider: %{only: ["C"]})["only"] == ["A", "B"]
  end

  test "an endpoint's zdr and price ceiling hold; its empty `only` says nothing" do
    ep = %PhoenixKitAI.Endpoint{
      provider: "openrouter",
      provider_settings: %{
        "provider_preferences" => %{
          "only" => [],
          "zdr" => true,
          "max_price" => %{"prompt" => 1, "completion" => 5}
        }
      }
    }

    prefs =
      Completion.provider_preferences(ep,
        provider: %{only: ["C"], zdr: false, max_price: %{prompt: 2, completion: 3}}
      )

    assert prefs["only"] == ["C"]
    assert prefs["zdr"] == true
    assert prefs["max_price"] == %{"prompt" => 1, "completion" => 3}
  end
end
