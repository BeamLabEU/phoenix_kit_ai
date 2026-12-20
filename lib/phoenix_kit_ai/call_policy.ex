defmodule PhoenixKitAI.CallPolicy do
  @moduledoc """
  The host's own say over a call that spends: a prepaid credit, a plan's
  quota, a ban — anything the module's caps and task limits do not know
  about. Asked in the call gate after the module's own checks (the task's
  limits, the spend caps) and before any request, for every verb that
  spends, a cache hit included, and for live calls before they start and
  every 15 seconds while they last.

      config :phoenix_kit_ai, call_policy: MyApp.AICredits

      defmodule MyApp.AICredits do
        @behaviour PhoenixKitAI.CallPolicy

        @impl true
        def admit_ai_call(%{user_uuid: nil, subject_key: nil}), do: :ok

        def admit_ai_call(call) do
          if MyApp.Credits.balance(call.user_uuid || call.subject_key) > 0,
            do: :ok,
            else: {:error, :no_credit}
        end
      end

  A refusal is `{:error, {:policy_refused, reason}}` to the caller and a
  refusal row in the journal (`metadata.refused`, the reason inspected); a
  reason that is a string is shown as it is (`PhoenixKitAI.Errors`). A
  policy that raises, throws, exits or answers anything else refuses the
  call (`{:policy_refused, :policy_failed}`, logged), unless
  `config :phoenix_kit_ai, call_policy_on_error: :allow`: a credit check
  that fails should not hand out free calls.

  The other half — what a call cost, once known — is a usage sink
  (`config :phoenix_kit_ai, usage_sinks: [MyApp.AICredits]`,
  `handle_ai_usage/1` with the journal row: its `cost`, `user_uuid`,
  `subject_key`, `metadata["task"]`). A policy decides on the spend so far:
  calls already running are not counted until they end, so a balance can go
  below zero by what runs at the same time.
  """

  require Logger

  alias PhoenixKitAI.Endpoint

  @typedoc "What a policy is told about the call."
  @type call :: %{
          verb: atom(),
          endpoint_uuid: String.t() | nil,
          endpoint_name: String.t() | nil,
          provider: String.t() | nil,
          model: String.t() | nil,
          user_uuid: String.t() | nil,
          subject_key: String.t() | nil,
          task: String.t() | nil,
          run: String.t() | nil,
          step: String.t() | nil,
          source: String.t() | nil
        }

  @callback admit_ai_call(call()) :: :ok | {:error, term()}

  @doc "The configured policy's answer for a call; `:ok` without one."
  @spec check(Endpoint.t(), keyword(), atom()) :: :ok | {:error, {:policy_refused, term()}}
  def check(%Endpoint{} = endpoint, opts, verb) do
    case Application.get_env(:phoenix_kit_ai, :call_policy) do
      nil -> :ok
      module when is_atom(module) -> ask(module, describe(endpoint, opts, verb))
      _other -> failed(:invalid_config)
    end
  end

  @doc "What a policy is told about a call (public for tests)."
  @spec describe(Endpoint.t(), keyword(), atom()) :: call()
  def describe(%Endpoint{} = endpoint, opts, verb) do
    %{
      verb: verb,
      endpoint_uuid: endpoint.uuid,
      endpoint_name: endpoint.name,
      provider: endpoint.provider,
      model: opts[:model] || endpoint.model,
      user_uuid: opts[:user_uuid],
      subject_key: PhoenixKitAI.Request.subject_key(opts[:subject_key]),
      task: task_key(opts[:task]),
      run: opts[:run],
      step: opts[:step],
      source: opts[:source]
    }
  end

  defp ask(module, call) do
    case module.admit_ai_call(call) do
      :ok -> :ok
      {:error, reason} -> {:error, {:policy_refused, reason}}
      _other -> failed(:invalid_answer)
    end
  rescue
    e -> failed({:raised, e.__struct__})
  catch
    kind, _reason -> failed({kind, :policy})
  end

  defp failed(why) do
    Logger.error("[PhoenixKitAI.CallPolicy] the call policy failed: #{inspect(why)}")

    if Application.get_env(:phoenix_kit_ai, :call_policy_on_error, :refuse) == :allow,
      do: :ok,
      else: {:error, {:policy_refused, :policy_failed}}
  end

  defp task_key(key) when is_binary(key), do: key
  defp task_key(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp task_key(_key), do: nil
end
