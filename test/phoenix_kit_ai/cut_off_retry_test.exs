defmodule PhoenixKitAI.CutOffRetryTest do
  @moduledoc """
  An empty answer that stopped at the output limit is not asked again of the
  same host: only where a retry can route to another (OpenRouter).
  """

  use PhoenixKitAI.ChatStubCase

  alias PhoenixKitAI.{AutomationNodes, Completion}

  describe "an empty answer cut off at the output limit" do
    @cut_off %{"finish_reason" => "length"}

    test "is not asked again of a provider's own API" do
      {:ok, direct} = endpoint("openai")
      answers([chat("", %{"provider" => "OpenAI"}, @cut_off)])

      assert {:ok, response} = PhoenixKitAI.complete(direct.uuid, hi(), retry_on: [:empty])
      assert Completion.truncated?(response)
      assert calls() == 1
    end

    test "is still asked again on OpenRouter, of another host", %{ep: ep} do
      answers([chat("", %{"provider" => "Host A"}, @cut_off), chat("done")])

      assert {:ok, response} = PhoenixKitAI.complete(ep.uuid, hi(), retry_on: [:empty])
      assert {:ok, "done"} = Completion.extract_content(response)
      assert calls() == 2
    end

    test "an empty answer that was not cut off is still asked again of a provider's own API" do
      {:ok, direct} = endpoint("openai")
      answers([chat(""), chat("done")])

      assert {:ok, response} = PhoenixKitAI.complete(direct.uuid, hi(), retry_on: [:empty])
      assert {:ok, "done"} = Completion.extract_content(response)
      assert calls() == 2
    end

    test "a picture's blank cut-off answer is not asked again of a provider's own API" do
      {:ok, direct} = endpoint("openai")
      answers([chat("", %{}, @cut_off)])

      image = %{
        data: <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 2, 3>>,
        content_type: "image/jpeg"
      }

      assert {:error, _} = PhoenixKitAI.describe_image(direct.uuid, [image], retry_on: [:empty])

      assert calls() == 1
    end

    test "a JSON request's blank cut-off answer is asked again on OpenRouter, of another host",
         %{ep: ep} do
      answers([chat("", %{"provider" => "Host A"}, @cut_off), chat(~s({"a": 1}))])
      schema = %{"type" => "object", "properties" => %{"a" => %{"type" => "integer"}}}

      assert {:ok, %{"json" => %{"a" => 1}}} =
               PhoenixKitAI.complete(ep.uuid, hi(), schema: schema, retry_on: [:empty])

      assert calls() == 2
    end

    test "a JSON request's blank cut-off answer is not asked again of a provider's own API" do
      {:ok, direct} = endpoint("openai")
      answers([chat("", %{}, @cut_off)])
      schema = %{"type" => "object", "properties" => %{"a" => %{"type" => "integer"}}}

      assert {:error, {:output_truncated, ""}} =
               PhoenixKitAI.complete(direct.uuid, hi(), schema: schema, retry_on: [:empty])

      assert calls() == 1
    end
  end

  test "an Automation step cut off empty on a provider's own API is not asked again" do
    {:ok, direct} = endpoint("openai")
    answers([chat("", %{}, %{"finish_reason" => "length"})])
    ctx = %{cost_tag: "automation:cost", node_id: "n", budget_left: nil, error_cost: true}

    assert {:error, {:fatal, :output_truncated}, %{cost: _}} =
             AutomationNodes.run_chat(%{}, %{"endpoint" => direct.uuid, "prompt" => "Hi"}, ctx)

    assert calls() == 1
  end
end
