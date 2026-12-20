defmodule PhoenixKitAI.AutomationNodesTest do
  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  import Ecto.Query

  alias PhoenixKitAI.{AutomationNodes, Request}
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  @png "data:image/png;base64," <>
         Base.encode64(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>)

  setup do
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)

    {:ok, ep} =
      PhoenixKitAI.create_endpoint(%{
        name: "Nodes #{System.unique_integer([:positive])}",
        provider: "openrouter",
        model: "google/gemma-4-26b",
        api_key: "sk-or-v1-test"
      })

    %{ep: ep, ctx: %{cost_tag: "automation:run-1", node_id: "judge", budget_left: nil}}
  end

  defp stub(content) do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "model" => "google/gemma-4-26b",
        "choices" => [%{"message" => %{"role" => "assistant", "content" => content}}],
        "usage" => %{
          "prompt_tokens" => 10,
          "completion_tokens" => 5,
          "total_tokens" => 15,
          "cost" => 0.002
        }
      })
    end)
  end

  test "every node is valid plain data with a run function" do
    for node <- PhoenixKitAI.automation_nodes() do
      assert node.key =~ ~r/^ai\.[a-z_]+$/
      assert {mod, fun} = node.run
      assert function_exported?(mod, fun, 3)
    end
  end

  test "judge: scores and totals, cost back to the run, the call tagged with run and step", %{
    ep: ep,
    ctx: ctx
  } do
    stub(
      Jason.encode!(%{
        "scores" => %{"beauty" => %{"score" => 7, "reason" => "r"}},
        "summary" => "s"
      })
    )

    settings = %{
      "endpoint" => ep.uuid,
      "image" => @png,
      "preset" => "custom",
      "criteria" => [%{"key" => "beauty", "scale" => [1, 10]}]
    }

    assert {:ok, result, %{cost: cost}} = AutomationNodes.run_judge(%{}, settings, ctx)
    assert result["total"] == 7
    assert result["scores"]["beauty"]["score"] == 7
    assert Decimal.equal?(cost, Decimal.new("0.002"))

    [row] = TestRepo.all(from(r in Request, where: r.endpoint_uuid == ^ep.uuid))
    assert row.metadata["run"] == "automation:run-1"
    assert row.metadata["step"] == "judge"
  end

  test "a judge set to read an image fails when the item gave none, without a call", %{
    ep: ep,
    ctx: ctx
  } do
    settings = %{"endpoint" => ep.uuid, "image" => "", "text" => "Caption: "}
    ctx = Map.put(ctx, :configured, %{"image" => "{{ file_uuid }}"})

    assert {:error, {:fatal, :image_came_out_empty}} =
             AutomationNodes.run_judge(%{}, settings, ctx)

    assert TestRepo.all(from(r in Request, where: r.endpoint_uuid == ^ep.uuid)) == []
  end

  test "tags are cleaned and capped", %{ep: ep, ctx: ctx} do
    stub(Jason.encode!(%{"tags" => ["Red Coat", "rain", "rain", " ", "street"]}))

    assert {:ok, %{"tags" => ["red coat", "rain"]}, _} =
             AutomationNodes.run_tags(
               %{},
               %{"endpoint" => ep.uuid, "image" => @png, "count" => 2},
               ctx
             )
  end

  test "media that is not a file, URL or data URL is a fatal error" do
    assert {:error, {:fatal, {:not_media, "not a thing"}}} = AutomationNodes.media("not a thing")
    assert {:error, {:fatal, :no_media}} = AutomationNodes.media([nil, ""])
    assert {:ok, ["https://x.test/a.jpg"]} = AutomationNodes.media("https://x.test/a.jpg")
  end
end
