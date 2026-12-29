defmodule PhoenixKitAI.UncountedCostTest do
  @moduledoc """
  Billed calls the journal did not count: timed-out attempts, an image
  request answered in words, an OpenRouter BYOK call's provider charge, and
  a failed Automation step's cost.
  """

  use PhoenixKitAI.ChatStubCase

  alias PhoenixKitAI.{AutomationNodes, Completion}

  describe "billed calls are counted" do
    test "a timed-out attempt asked again is counted on the call's row", %{ep: ep} do
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(__MODULE__, fn conn ->
        case Agent.get_and_update(agent, &{&1, &1 + 1}) do
          0 -> Req.Test.transport_error(conn, :timeout)
          _ -> Req.Test.json(conn, chat("ok"))
        end
      end)

      assert {:ok, _} =
               PhoenixKitAI.complete(ep.uuid, hi(),
                 retry: [retry_timeouts: true, max_attempts: 2, base_delay: 0]
               )

      assert [row] = rows(ep)
      assert row.status == "success"
      assert row.metadata["timed_out_attempts"] == 1
    end

    test "a call with no retried timeout carries no count", %{ep: ep} do
      answers([chat("ok")])
      assert {:ok, _} = PhoenixKitAI.complete(ep.uuid, hi())
      assert [row] = rows(ep)
      refute Map.has_key?(row.metadata, "timed_out_attempts")
    end

    test "a chat-transport image request answered in words is logged with its cost", %{ep: ep} do
      answers([
        chat("I can't draw that.", %{
          "usage" => %{"prompt_tokens" => 20, "completion_tokens" => 6, "cost" => 0.003}
        })
      ])

      assert {:error, {:no_image_in_response, "I can't draw that."}} =
               PhoenixKitAI.generate_image(ep.uuid, "a cat", transport: :chat)

      assert [row] = rows(ep)
      assert row.status == "success"
      assert row.request_type == "image"
      assert Decimal.eq?(row.cost, "0.003")
      assert row.metadata["unparsed"] == true
      assert Decimal.eq?(PhoenixKitAI.take_unparsed_cost(), "0.003")
    end

    test "an OpenRouter BYOK call counts the provider's charge with OpenRouter's fee" do
      byok = %{
        "usage" => %{
          "prompt_tokens" => 10,
          "completion_tokens" => 2,
          "cost" => 0.0001,
          "is_byok" => true,
          "cost_details" => %{"upstream_inference_cost" => 0.002}
        }
      }

      usage = Completion.extract_usage(byok)
      assert Decimal.eq?(usage.cost, "0.0021")
      assert usage.byok == %{fee: "0.0001", upstream: "0.002"}

      # Without is_byok the upstream figure is already in `cost`.
      plain = put_in(byok, ["usage", "is_byok"], false)
      assert Decimal.eq?(Completion.extract_usage(plain).cost, "0.0001")
      refute Map.has_key?(Completion.extract_usage(plain), :byok)
    end
  end

  describe "a failed Automation step's cost" do
    @schema ~s({"type":"object","properties":{"name":{"type":"string"}},"required":["name"]})

    defp chat_node(ep, ctx) do
      AutomationNodes.run_chat(
        %{},
        %{
          "endpoint" => ep.uuid,
          "prompt" => "Name it",
          "format" => "json",
          "schema" => @schema,
          "retry_empty" => false
        },
        ctx
      )
    end

    test "is carried by the error when the engine takes it", %{ep: ep} do
      answers([chat(~s({"other": 1}))])
      ctx = %{cost_tag: "automation:cost", node_id: "n", budget_left: nil, error_cost: true}

      assert {:error, {:schema_mismatch, _}, %{cost: cost}} = chat_node(ep, ctx)
      assert Decimal.eq?(cost, "0.001")
    end

    test "is left out for an engine that does not say it takes it", %{ep: ep} do
      answers([chat(~s({"other": 1}))])
      ctx = %{cost_tag: "automation:cost", node_id: "n", budget_left: nil}

      assert {:error, {:schema_mismatch, _}} = chat_node(ep, ctx)
    end
  end

  test "a classification whose answer does not read is counted as a billed, unusable answer",
       %{ep: ep} do
    answers([chat("{}")])

    assert {:error, {:invalid_classification, :no_labels}} =
             PhoenixKitAI.Judging.classify(ep.uuid, {:text, "a review"}, ["good", "bad"])

    assert Decimal.eq?(PhoenixKitAI.take_unparsed_cost(), "0.001")
  end
end
