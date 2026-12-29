defmodule PhoenixKitAI.ChatStubCase do
  @moduledoc """
  A `PhoenixKitAI.DataCase` whose provider is a `Req.Test` stub answering chat
  calls in turn, with an OpenRouter endpoint (`ep`) and helpers to count the
  provider calls and read the usage rows.
  """

  require Ecto.Query

  alias PhoenixKitAI.Request
  alias PhoenixKitAI.Test.Repo

  @doc "The usage rows of `ep`, oldest first."
  def rows(ep) do
    Repo.all(
      Ecto.Query.from(r in Request,
        where: r.endpoint_uuid == ^ep.uuid,
        order_by: [asc: r.inserted_at]
      )
    )
  end

  defmacro __using__(_opts) do
    quote do
      use PhoenixKitAI.DataCase, async: false

      @moduletag :capture_log

      @model "x/model"

      setup do
        PhoenixKitAI.enable_system()
        PhoenixKitAI.RequestCache.clear()
        PhoenixKitAI.Budget.reset_warnings()

        Application.put_env(:phoenix_kit_ai, :req_options,
          plug: {Req.Test, __MODULE__},
          retry: false
        )

        on_exit(fn ->
          Application.delete_env(:phoenix_kit_ai, :req_options)
          PhoenixKitAI.RequestCache.clear()
        end)

        {:ok, ep} = endpoint("openrouter")
        %{ep: ep}
      end

      def endpoint(provider) do
        PhoenixKitAI.create_endpoint(%{
          name: "Cost-EP-#{System.unique_integer([:positive])}",
          provider: provider,
          model: @model,
          api_key: "sk-test-key"
        })
      end

      def chat(content, extra \\ %{}, choice \\ %{}) do
        Map.merge(
          %{
            "model" => @model,
            "choices" => [
              Map.merge(%{"message" => %{"role" => "assistant", "content" => content}}, choice)
            ],
            "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "cost" => 0.001}
          },
          extra
        )
      end

      # Answers in turn (the last repeats); each request is told to the test.
      def answers(replies) do
        {:ok, agent} = Agent.start_link(fn -> replies end)
        test = self()

        Req.Test.stub(__MODULE__, fn conn ->
          send(test, :provider_called)

          reply =
            Agent.get_and_update(agent, fn
              [last] -> {last, [last]}
              [next | rest] -> {next, rest}
            end)

          Req.Test.json(conn, reply)
        end)
      end

      def calls(n \\ 0) do
        receive do
          :provider_called -> calls(n + 1)
        after
          0 -> n
        end
      end

      def rows(ep), do: PhoenixKitAI.ChatStubCase.rows(ep)

      def hi, do: [%{role: "user", content: "Hi"}]
    end
  end
end
