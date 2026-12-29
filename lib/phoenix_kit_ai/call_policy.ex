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

  The call carries `estimated_cost` (what this call is expected to cost,
  `PhoenixKitAI.Reservations.estimate/3`) and `in_flight_cost` (what the
  same person's calls already running are expected to cost): a balance
  check is `spent + in_flight_cost + estimated_cost <= credit`. A person's
  calls are admitted one at a time on a node, so two of them cannot both
  pass on the same balance.

  Keep the policy quick (a local read, no HTTP request): it runs while the
  call holds its admission locks, and with a site-wide cap set
  (`PhoenixKitAI.Budget.shared_lock_keys/1`) every other call on the node
  waits for it.

  The other half — what a call cost, once known — is a usage sink
  (`config :phoenix_kit_ai, usage_sinks: [MyApp.AICredits]`,
  `handle_ai_usage/1` with the journal row: its `cost`, `user_uuid`,
  `subject_key`, `metadata["task"]`). An estimate is an estimate: a call can
  cost more than expected, so a balance can still go a little below zero.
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
          source: String.t() | nil,
          estimated_cost: Decimal.t(),
          in_flight_cost: Decimal.t()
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
    {estimate, _tokens} = PhoenixKitAI.Reservations.estimate(endpoint, opts, row_type(verb))

    in_flight =
      case PhoenixKitAI.Budget.who(opts) do
        nil -> Decimal.new(0)
        who -> PhoenixKitAI.Reservations.in_flight({:who, who}).money
      end

    %{
      estimated_cost: estimate,
      in_flight_cost: in_flight,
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

  defp row_type(:complete), do: "chat"
  defp row_type(:embed), do: "embedding"
  defp row_type(:speak), do: "tts"
  defp row_type(:generate_image), do: "image"
  defp row_type(verb) when verb in [:edit_image, :process_image], do: "image_edit"
  defp row_type(verb) when verb in [:describe_image, :extract_text, :compare_images], do: "vision"
  defp row_type(:transcribe), do: "transcription"
  defp row_type(verb), do: to_string(verb)

  defp task_key(key) when is_binary(key), do: key
  defp task_key(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp task_key(_key), do: nil
end
