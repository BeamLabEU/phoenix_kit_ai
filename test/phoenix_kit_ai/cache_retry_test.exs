defmodule PhoenixKitAI.CacheRetryTest do
  @moduledoc """
  The request cache under `retry_on:` / `require_content:`: an answer the
  retry would reject is never stored nor handed back, and the answer a
  retry settles on is what a later call gets.
  """

  use PhoenixKitAI.ChatStubCase

  alias PhoenixKitAI.Completion

  describe "the request cache under retry_on: / require_content:" do
    test "an empty first answer is not kept; the good retry is what a later call gets",
         %{ep: ep} do
      answers([chat("", %{"provider" => "Host A"}), chat("good", %{"provider" => "Host B"})])
      opts = [cache: true, retry_on: [:empty]]

      assert {:ok, first} = PhoenixKitAI.complete(ep.uuid, hi(), opts)
      assert {:ok, "good"} = Completion.extract_content(first)
      assert calls() == 2

      assert {:ok, again} = PhoenixKitAI.complete(ep.uuid, hi(), opts)
      assert {:ok, "good"} = Completion.extract_content(again)
      assert calls() == 0
      # The stored answer is the good one alone, not the attempts' total.
      refute Map.has_key?(again, "attempts_cost")
    end

    test "an empty answer stored by a caller that accepts it is a miss for one that does not",
         %{ep: ep} do
      answers([chat(""), chat("good")])

      assert {:ok, _empty} = PhoenixKitAI.complete(ep.uuid, hi(), cache: true)
      assert calls() == 1

      assert {:ok, response} =
               PhoenixKitAI.complete(ep.uuid, hi(), cache: true, require_content: true)

      assert {:ok, "good"} = Completion.extract_content(response)
      assert calls() == 1

      # The good answer took the entry's place.
      assert {:ok, hit} = PhoenixKitAI.complete(ep.uuid, hi(), cache: true)
      assert {:ok, "good"} = Completion.extract_content(hit)
      assert calls() == 0
    end

    test "an answer that reasoned against reasoning: off is not kept for a retrying caller",
         %{ep: ep} do
      reasoned =
        chat("thought anyway", %{
          "provider" => "Host A",
          "usage" => %{
            "prompt_tokens" => 10,
            "completion_tokens" => 50,
            "completion_tokens_details" => %{"reasoning_tokens" => 40},
            "cost" => 0.002
          }
        })

      answers([reasoned, chat("plain", %{"provider" => "Host B"})])
      opts = [cache: true, retry_on: [:unexpected_reasoning], reasoning_enabled: false]

      assert {:ok, first} = PhoenixKitAI.complete(ep.uuid, hi(), opts)
      assert {:ok, "plain"} = Completion.extract_content(first)
      assert calls() == 2

      assert {:ok, hit} = PhoenixKitAI.complete(ep.uuid, hi(), opts)
      assert {:ok, "plain"} = Completion.extract_content(hit)
      assert calls() == 0
    end
  end

  test "a retry stores under its own request's key, not one a call made meanwhile noted",
       %{ep: ep} do
    {:ok, seen} = Agent.start_link(fn -> %{} end)
    test = self()

    Req.Test.stub(PhoenixKitAI.CacheRetryTest, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      [%{"content" => asked} | _] = JSON.decode!(body)["messages"]

      n =
        Agent.get_and_update(
          seen,
          &{Map.get(&1, asked, 0), Map.update(&1, asked, 1, fn x -> x + 1 end)}
        )

      send(test, :provider_called)

      reply =
        case {asked, n} do
          # The first answer to A is empty; before it returns, a call of its
          # own (B, cached) runs in the same process.
          {"A", 0} ->
            {:ok, _} =
              PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "B"}], cache: true)

            chat("", %{"provider" => "Host A"})

          {"A", _} ->
            chat("answer A", %{"provider" => "Host B"})

          {"B", _} ->
            chat("answer B")
        end

      Req.Test.json(conn, reply)
    end)

    assert {:ok, a} =
             PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "A"}],
               cache: true,
               retry_on: [:empty]
             )

    assert {:ok, "answer A"} = Completion.extract_content(a)
    assert calls() == 3

    assert {:ok, b} = PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "B"}], cache: true)
    assert {:ok, "answer B"} = Completion.extract_content(b)

    assert {:ok, a} =
             PhoenixKitAI.complete(ep.uuid, [%{role: "user", content: "A"}],
               cache: true,
               retry_on: [:empty]
             )

    assert {:ok, "answer A"} = Completion.extract_content(a)
    assert calls() == 0
  end

  test "a picture's answer that reasoned against reasoning: off is not stored for anyone",
       %{ep: ep} do
    reasoned =
      chat("a cat", %{
        "provider" => "Host A",
        "usage" => %{
          "prompt_tokens" => 10,
          "completion_tokens" => 50,
          "completion_tokens_details" => %{"reasoning_tokens" => 40},
          "cost" => 0.002
        }
      })

    answers([reasoned, chat("a cat", %{"provider" => "Host B"})])

    image = %{
      data: <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 2, 3>>,
      content_type: "image/jpeg"
    }

    opts = [cache: true, reasoning_enabled: false]

    # A caller that does not ask again takes it, and it is not stored ...
    assert {:ok, _} = PhoenixKitAI.describe_image(ep.uuid, [image], opts)
    assert calls() == 1

    # ... so one that does ask again is not handed it from the cache.
    assert {:ok, _} =
             PhoenixKitAI.describe_image(ep.uuid, [image], [
               {:retry_on, [:unexpected_reasoning]} | opts
             ])

    assert calls() == 1
  end
end
