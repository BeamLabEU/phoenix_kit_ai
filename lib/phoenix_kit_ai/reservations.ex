defmodule PhoenixKitAI.Reservations do
  @moduledoc """
  What calls already let through but not yet written to the journal are
  expected to cost, so the spend caps (`PhoenixKitAI.Budget`), the task
  limits (`PhoenixKitAI.TaskLimits`) and a host's call policy count them:
  without it, calls running at the same time all pass a check made before
  any of them cost anything (One-shot's twelve models, an Automation run
  over many items) and a limit is passed by what they cost together.

  The call gate (`authorize/5` in `PhoenixKitAI`) checks and reserves in one
  step, one at a time per person (`lock/2`: per user, per visitor's
  `subject_key`, else per endpoint), so two calls of one person cannot both
  pass on the same spend. A reservation is the call's expected cost
  (`estimate/3`: the typical cost of the model's recent calls of that kind,
  else its price for a typical call), one request, and its typical tokens,
  under the keys it counts toward (`keys/3`). It ends when the call's row is
  written (`release_current/0`, from the usage-row writer), when the
  calling process ends, or after `@ttl_ms` at the latest.

  Per node, like `PhoenixKitAI.Limiter`: in a cluster each node counts its
  own calls in flight. Without the process (a host not starting the
  module's children) nothing is reserved and the checks read the journal
  alone, as before.
  """

  use GenServer

  import Ecto.Query

  alias PhoenixKitAI.{CallCost, Endpoint, Request}

  @table :phoenix_kit_ai_reservations
  @estimates :phoenix_kit_ai_reservation_estimates
  # A call never takes longer than this (chat's timeout with retries is
  # well under it); a reservation still there is dropped.
  @ttl_ms 15 * 60_000
  @sweep_ms 60_000
  @estimate_ttl_ms 10 * 60_000
  # "No priced call yet" is kept briefly, and forgotten when one is written.
  @no_estimate_ttl_ms 60_000
  @stack :phoenix_kit_ai_reservation_stack

  # ── reserving ──────────────────────────────────────────────────────

  @doc """
  Runs `fun` while holding the spending lock of `key` on this node, so the
  checks and the reservation of one person's call are one step.
  """
  @spec lock(term(), (-> result)) :: result when result: var
  def lock(key, fun), do: :global.trans({{__MODULE__, key}, self()}, fun, [node()])

  @doc """
  Reserves `amount` (dollars) and `tokens` under `keys` for the calling
  process; the reservation is also pushed on the process's own stack, for
  `release_current/0`. `nil` (and nothing pushed) when the process is not
  running.
  """
  @spec reserve([term()], Decimal.t(), non_neg_integer()) :: reference() | nil
  def reserve(keys, %Decimal{} = amount, tokens) when is_list(keys) do
    if running?() do
      ref = make_ref()
      expires = System.monotonic_time(:millisecond) + @ttl_ms
      :ets.insert(@table, {ref, self(), keys, amount, tokens, expires})
      GenServer.cast(__MODULE__, {:watch, self()})
      Process.put(@stack, [ref | Process.get(@stack, [])])
      ref
    end
  end

  @doc "Ends a reservation."
  @spec release(reference() | nil) :: :ok
  def release(nil), do: :ok

  def release(ref) do
    if running?(), do: :ets.delete(@table, ref)
    :ok
  end

  @doc """
  Ends the calling process's latest reservation: its call's row was just
  written. Calls inside a call (a check of an edit) reserve and write in
  that order, so the latest is the one whose row this is.
  """
  @spec release_current() :: :ok
  def release_current do
    case Process.get(@stack, []) do
      [ref | rest] ->
        Process.put(@stack, rest)
        release(ref)

      [] ->
        :ok
    end
  end

  @doc """
  The calling process's latest reservation, taken off its stack WITHOUT
  ending it: handed to the async row writer (`PhoenixKitAI.RequestLog`),
  which ends it once the row is written — releasing at enqueue would leave
  the call counted neither in flight nor in the journal for the queue delay.
  `nil` when the process holds none.

  The row stops belonging to the calling process: a short-lived caller (a
  Task, an Oban job) can exit before the writer reaches its row, and the
  sweep of a dead process's reservations would end this one early. From here
  it ends with `release/1` or its time limit.
  """
  @spec take_current() :: reference() | nil
  def take_current do
    case Process.get(@stack, []) do
      [ref | rest] ->
        Process.put(@stack, rest)
        if running?(), do: :ets.update_element(@table, ref, {2, :handed_over})
        ref

      [] ->
        nil
    end
  end

  @doc """
  What is in flight under `key`: `%{money: Decimal, requests: n, tokens: n}`.
  """
  @spec in_flight(term()) :: %{
          money: Decimal.t(),
          requests: non_neg_integer(),
          tokens: non_neg_integer()
        }
  def in_flight(key) do
    zero = %{money: Decimal.new(0), requests: 0, tokens: 0}

    if running?() do
      now = System.monotonic_time(:millisecond)

      :ets.foldl(&add_live(&1, &2, key, now), zero, @table)
    else
      zero
    end
  end

  defp add_live({_ref, _pid, keys, amount, tokens, expires}, acc, key, now) do
    if expires > now and key in keys,
      do: %{
        money: Decimal.add(acc.money, amount),
        requests: acc.requests + 1,
        tokens: acc.tokens + tokens
      },
      else: acc
  end

  @doc """
  The keys a call counts toward: everything (`:all`), its endpoint, its
  person (`{:who, {:user, uuid} | {:subject, key}}`), its task and its
  person in the task.
  """
  @spec keys(Endpoint.t(), term(), String.t() | nil, String.t() | nil) :: [term()]
  def keys(%Endpoint{uuid: endpoint_uuid}, who, task_key, user_uuid) do
    [:all, {:endpoint, endpoint_uuid}] ++
      if(who, do: [{:who, who}], else: []) ++
      if(task_key, do: [{:task, task_key}], else: []) ++
      if(task_key && user_uuid, do: [{:task_user, task_key, user_uuid}], else: [])
  end

  # ── estimating ─────────────────────────────────────────────────────

  @doc """
  What a call is expected to cost and how many tokens it is expected to
  use: the average of the model's last 50 successful calls of that kind
  over 30 days (kept 10 minutes), else the model's price for 1 500 tokens in
  and `max_tokens` (else 1 000) out, else nothing.
  """
  @spec estimate(Endpoint.t(), keyword(), String.t() | nil) :: {Decimal.t(), non_neg_integer()}
  def estimate(%Endpoint{} = endpoint, opts, request_type) do
    model = opts[:model] || endpoint.model

    case typical(model, request_type) do
      {%Decimal{} = cost, tokens} ->
        {cost, tokens}

      _ ->
        out = opts[:max_tokens] || endpoint.max_tokens || 1_000

        case CallCost.for_call(endpoint, model, nil, 1_500, out) do
          {%Decimal{} = cost, _meta} -> {cost, 1_500 + out}
          _ -> {Decimal.new(0), 1_500 + out}
        end
    end
  rescue
    _ -> {Decimal.new(0), 0}
  end

  defp typical(model, request_type) do
    key = {model, request_type}
    now = System.monotonic_time(:millisecond)

    case running?() && :ets.lookup(@estimates, key) do
      [{^key, nil, at}] when now - at < @no_estimate_ttl_ms ->
        nil

      [{^key, {_cost, _tokens} = value, at}] when now - at < @estimate_ttl_ms ->
        value

      false ->
        nil

      _ ->
        # "None" is kept too: a model nothing prices would otherwise have its
        # month of rows read on every call. Its first priced call ends that
        # (`learn/1`).
        value = read_typical(model, request_type)
        :ets.insert(@estimates, {key, value, now})
        value
    end
  end

  @doc """
  A usage row was written: when it is a model's first priced call of its kind,
  "no typical cost" is forgotten, so the next estimate reads the journal.
  """
  @spec learn(Request.t()) :: :ok
  def learn(%Request{status: "success", cost: %Decimal{} = cost} = request) do
    if Decimal.positive?(cost) and running?() do
      # The table is a set keyed by {model, request_type}: a lookup and a
      # delete of the "no estimate" note is O(1), where a match_delete would
      # scan every model's entry on each successful row.
      key = {request.model, request.request_type}

      case :ets.lookup(@estimates, key) do
        [{^key, nil, _at}] -> :ets.delete(@estimates, key)
        _ -> :ok
      end
    end

    :ok
  end

  def learn(_request), do: :ok

  defp read_typical(model, request_type) do
    since = DateTime.add(DateTime.utc_now(), -30, :day)

    recent =
      from(r in Request,
        where:
          r.model == ^model and r.request_type == ^request_type and r.status == "success" and
            not is_nil(r.cost) and r.cost > 0 and r.inserted_at >= ^since,
        order_by: [desc: r.inserted_at],
        limit: 50,
        select: %{cost: r.cost, tokens: r.total_tokens}
      )

    case PhoenixKit.RepoHelper.repo().one(
           from(s in subquery(recent), select: {avg(s.cost), avg(s.tokens), count(s.cost)})
         ) do
      {_cost, _tokens, 0} -> nil
      {cost, tokens, _n} -> {Decimal.round(Decimal.new(cost), 18), round_tokens(tokens)}
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp round_tokens(nil), do: 0
  defp round_tokens(%Decimal{} = d), do: d |> Decimal.round() |> Decimal.to_integer()
  defp round_tokens(n) when is_number(n), do: round(n)

  # ── the process ────────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def running?, do: :ets.whereis(@table) != :undefined

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(@estimates, [:named_table, :set, :public, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{watched: MapSet.new()}}
  end

  @impl true
  def handle_cast({:watch, pid}, state) do
    if MapSet.member?(state.watched, pid) do
      {:noreply, state}
    else
      Process.monitor(pid)
      {:noreply, %{state | watched: MapSet.put(state.watched, pid)}}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    :ets.match_delete(@table, {:_, pid, :_, :_, :_, :_})
    {:noreply, %{state | watched: MapSet.delete(state.watched, pid)}}
  end

  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@table, [{{:_, :_, :_, :_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end
