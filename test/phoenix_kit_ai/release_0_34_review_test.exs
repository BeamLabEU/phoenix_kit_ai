defmodule PhoenixKitAI.Release034ReviewTest do
  @moduledoc """
  What the review of 0.34.0 found and fixed: fallbacks and retries that lost
  the first answer or error, criteria names outside Latin letters, answers
  without content, a chat's earlier files, and speech-only endpoints.
  """
  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  alias PhoenixKitAI.{AutomationNodes, Endpoint, Experiments, Tasks, TaskSpec}

  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 2, 3>>
  @ctx %{cost_tag: "automation:r", node_id: "n", budget_left: nil}

  defmodule Files do
    @moduledoc false
    def read(%{"name" => "gone" <> _}), do: {:error, :not_found}
    def read(%{"name" => name}), do: {:ok, "bytes of " <> name, "image/png"}

    def store_bytes(_bytes, name, type, _user),
      do:
        {:ok, %{"file_uuid" => "kept", "name" => name, "content_type" => type, "kind" => "image"}}
  end

  setup do
    PhoenixKitAI.enable_system()
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    Application.put_env(:phoenix_kit_ai, :experiment_files, Files)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :req_options)
      Application.delete_env(:phoenix_kit_ai, :experiment_files)
    end)
  end

  defp endpoint(attrs \\ %{}) do
    {:ok, endpoint} =
      PhoenixKitAI.create_endpoint(
        Map.merge(
          %{
            name: "R #{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "first/model",
            api_key: "sk-test"
          },
          attrs
        )
      )

    endpoint
  end

  # Each request's model decides the answer: a status and a body.
  defp stub(fun) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = JSON.decode!(raw)
      send(test, {:asked, body["model"], body})
      {status, answer} = fun.(body)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)
    end)
  end

  defp said(content),
    do:
      {200,
       %{
         "choices" => [%{"message" => %{"role" => "assistant", "content" => content}}],
         "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "cost" => 0.001}
       }}

  defp down, do: {503, %{"error" => %{"message" => "down"}}}

  defp unknown_model(model),
    do: {400, %{"error" => %{"message" => "#{model} is not a valid model ID"}}}

  describe "ai.chat fallbacks" do
    test "a retired fallback is passed over for the next" do
      stub(fn
        %{"model" => "first/model"} -> down()
        %{"model" => "retired/model" = m} -> unknown_model(m)
        %{"model" => "last/model"} -> said("from the last")
      end)

      assert {:ok, %{"text" => "from the last"}, _} =
               AutomationNodes.run_chat(
                 %{},
                 %{
                   "endpoint" => endpoint().uuid,
                   "prompt" => "hi",
                   "fallback_models" => "retired/model, last/model"
                 },
                 @ctx
               )
    end

    test "with none left, the first model's error is the step's: it can be retried" do
      stub(fn
        %{"model" => "first/model"} -> down()
        %{"model" => m} -> unknown_model(m)
      end)

      assert {:error, reason} =
               AutomationNodes.run_chat(
                 %{},
                 %{
                   "endpoint" => endpoint().uuid,
                   "prompt" => "hi",
                   "fallback_models" => "retired/model"
                 },
                 @ctx
               )

      refute match?({:fatal, _}, reason)
      refute reason == :model_not_found
    end

    test "a blank prompt is refused without a call" do
      stub(fn _ -> said("paid for nothing") end)

      assert {:error, {:fatal, :empty_input}} =
               AutomationNodes.run_chat(
                 %{},
                 %{"endpoint" => endpoint().uuid, "prompt" => "  "},
                 @ctx
               )

      refute_received {:asked, _, _}
    end
  end

  test "ai.embed: an answer without a vector is an error, not an empty success" do
    stub(fn _ -> {200, %{"data" => [], "usage" => %{"prompt_tokens" => 1}}} end)
    ep = endpoint(%{model: "openai/text-embedding-3-small"})

    assert {:error, _} =
             AutomationNodes.run_embed(%{}, %{"endpoint" => ep.uuid, "text" => "hello"}, @ctx)
  end

  test "a vision retry that fails at the provider leaves the empty answer to the fallbacks" do
    {:ok, first} = Agent.start_link(fn -> 0 end)

    stub(fn
      %{"model" => "first/model"} ->
        if Agent.get_and_update(first, &{&1, &1 + 1}) == 0, do: said(""), else: down()

      %{"model" => "second/model"} ->
        said("A boat.")
    end)

    assert {:ok, %{text: "A boat."}} =
             PhoenixKitAI.describe_image(endpoint().uuid, @jpeg,
               retry_on: [:empty],
               fallback_models: ["second/model"]
             )
  end

  test "judge: names outside Latin letters each keep a key of their own" do
    stub(fn _ ->
      said(
        JSON.encode!(%{
          "scores" => %{
            "criterion_1" => %{"score" => 8, "reason" => ""},
            "criterion_2" => %{"score" => 4, "reason" => ""},
            "clarte" => %{"score" => 6, "reason" => ""}
          },
          "summary" => ""
        })
      )
    end)

    assert {:ok, %{scores: scores}} =
             PhoenixKitAI.judge(endpoint().uuid, {:text, "A text"}, [
               %{name: "Свет"},
               %{name: "Цвет"},
               %{name: "Clarté"}
             ])

    assert %{
             "criterion_1" => %{score: 8},
             "criterion_2" => %{score: 4},
             "clarte" => %{score: 6}
           } = scores
  end

  test "judge: a criterion whose name is no text is refused, not raised" do
    assert {:error, _} = PhoenixKitAI.judge(endpoint().uuid, {:text, "A text"}, [%{name: 42}])
  end

  test "Bedrock's Converse is asked once: it was never sent a response_format to leave out" do
    stub(fn _ -> {400, %{"message" => "response_format is not supported"}} end)

    ep =
      endpoint(%{
        provider: "amazon_bedrock",
        model: "eu.anthropic.claude-haiku-4-5-20251001-v1:0",
        base_url: "https://bedrock-runtime.eu-west-1.amazonaws.com/openai/v1"
      })

    assert {:error, _} = PhoenixKitAI.extract_text(ep.uuid, @jpeg)
    assert_received {:asked, _, _}
    refute_received {:asked, _, _}
  end

  describe "a chat's files" do
    defp chat(endpoint) do
      {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: endpoint.uuid}]})
      chat
    end

    defp picture(name),
      do: %{"file_uuid" => "f", "name" => name, "content_type" => "image/png", "kind" => "image"}

    test "a picture alone is sent without an empty text part" do
      stub(fn _ -> said("A cat.") end)

      {:ok, _} =
        Experiments.send_turn(chat(endpoint()), %{"text" => "", "attachments" => [picture("a")]},
          sync: true
        )

      assert_received {:asked, _, %{"messages" => [%{"content" => content}]}}
      assert [%{"type" => "image_url"}] = content
    end

    test "a file deleted from an earlier message does not end the conversation" do
      stub(fn _ -> said("Fine.") end)
      chat = chat(endpoint())

      # Stored as a message whose file is gone by now.
      {:ok, chat} =
        Experiments.send_turn(
          chat,
          %{"text" => "Look", "attachments" => [picture("gone.png")]},
          sync: true
        )

      assert %{"error" => error} = Experiments.reply_to(hd(chat.results), 0)
      assert error =~ "could not be read"

      {:ok, chat} = Experiments.send_turn(chat, %{"text" => "And now?"}, sync: true)
      assert %{"text" => "Fine."} = Experiments.reply_to(hd(chat.results), 1)
    end

    test "an interrupted chat message says so in its reply" do
      chat = chat(endpoint())

      {:ok, chat} =
        Experiments.send_turn(chat, %{"text" => "One"},
          sync: true,
          call: fn _e, _r, _t, _m -> {:ok, %{output: "1"}} end
        )

      repo = PhoenixKit.RepoHelper.repo()
      turns = chat.input["turns"] ++ [%{"text" => "Two"}]

      chat.results |> hd() |> Ecto.Changeset.change(status: "running") |> repo.update!()

      Experiments.Experiment
      |> repo.get!(chat.uuid)
      |> Ecto.Changeset.change(status: "running", input: Map.put(chat.input, "turns", turns))
      |> repo.update!()

      Experiments.finish_abandoned(-1)
      chat = Experiments.get(chat.uuid)
      assert chat.status == "done"
      assert %{"text" => "1"} = Experiments.reply_to(hd(chat.results), 0)
      assert %{"error" => "Interrupted"} = Experiments.reply_to(hd(chat.results), 1)
    end
  end

  describe "an endpoint that only speaks" do
    test "fits no task with needs, and one without" do
      speaker = %Endpoint{provider: "elevenlabs", model: "eleven_v4", provider_settings: %{}}

      assert {:unfit, [:vision]} =
               Tasks.fitness(%TaskSpec{key: "t.see", needs: [:vision]}, speaker)

      assert :fit = Tasks.fitness(%TaskSpec{key: "t.speak", needs: []}, speaker)

      assert {:error, {:model_unfit, [:vision]}} =
               Tasks.check_selection(%TaskSpec{key: "t.see", needs: [:vision]}, speaker)
    end

    test "its cost is counted when the speech rates know its model" do
      assert PhoenixKitAI.cost_counted?(%Endpoint{provider: "openrouter", model: "openai/tts-1"})

      for {provider, model} <- [{"elevenlabs", "eleven_v4"}, {"mistral", "some-unknown-tts"}] do
        assert PhoenixKitAI.cost_counted?(%Endpoint{provider: provider, model: model}) ==
                 PhoenixKitAI.TtsPricing.priced?(provider, model)
      end
    end
  end
end
