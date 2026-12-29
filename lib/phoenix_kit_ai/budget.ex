defmodule PhoenixKitAI.Budget do
  @moduledoc """
  Spend caps over the trailing 24 hours and the current calendar month,
  checked before every provider call.

  Usage rows already carry cost, endpoint and user; a cap is a sum over
  a window plus a refusal. Four scopes, each a module setting in US
  dollars (a decimal string, `"5"` or `"0.10"`) where `0` or blank means no
  cap; the usage rows' `cost` is summed and compared as it is:

  | setting | scope | window |
  |---|---|---|
  | `ai_daily_cap` | every call the module makes (`:global`) | trailing 24 hours |
  | `ai_monthly_cap` | every call the module makes (`:global_month`) | calendar month |
  | `ai_daily_cap_per_endpoint` | calls on one endpoint (`:endpoint`) | trailing 24 hours |
  | `ai_daily_cap_per_user` | calls attributed to a `user_uuid:`, else a `subject_key:` (`:user`) | trailing 24 hours |

  The monthly cap is the same sum as the global daily one over a longer
  window: from the local midnight that starts the current month to now, in
  the site time zone (Settings → `time_zone`; the month window of
  `PhoenixKitAI.TaskLimits.windows/2`). It is calendar, not rolling: it
  starts again at zero on the first of the month. Both site-wide caps can be
  set together ("$8 a day, $100 a month"); whichever is reached first refuses.
  A value that is set but not a number reads as no cap, with a warning (once
  per node).

  Because it scans a month of rows, the monthly sum is reused for 30 seconds
  (`config :phoenix_kit_ai, budget_month_cache_ttl: milliseconds`, `0` =
  off), except from 90% of the cap up to it, where it is reused for 2 seconds
  at most: spend can pass the cap by 30 seconds of calls only while it is far
  below it. When the scan fails, the last good sum of the month is used (zero
  if there is none), calls do not scan again for 5 seconds, and a sum that has
  grown 10 minutes old is logged again every 10 minutes.

  The released versions kept these caps under `ai_daily_budget*` in integer
  millionths of a dollar (`"5000000"` was $5). The module's migration chain
  copies them to the keys above in dollars and leaves the old keys alone. A
  scope whose old key is still set while its new key is missing (the migration
  has not run) refuses every call with `{:error, {:budget_unmigrated, scope}}`
  rather than read millionths as dollars, which would loosen the cap a million
  times over.

  Beside the money, `ai_daily_calls_per_user` caps how many calls one user
  may make in the same trailing day (a count, `0` = no cap; scope
  `:user_calls`). A cheap model makes a money cap meaningless as a limit on
  how much one person can use, and a count says it directly.

  It counts **successful** calls (cached answers included — each writes a
  zero-cost success row); failed provider calls cost nothing and do not
  count. Like the money cap it reads the usage rows by `user_uuid`, or by
  `subject_key` for a call that names a `subject_key:` and no user.

  `ai_budget_warn_percent` (default 80) marks when a scope is close: the
  call still runs, but a `Logger.warning` and a
  `[:phoenix_kit_ai, :budget, :warning]` telemetry event fire once per
  crossing per scope (the flag clears when spend drops back under the
  line). Its `spent` / `limit` measurements are in the scope's unit: dollars
  (floats — a measurement must be a number), or a call count for
  `:user_calls` — check the `scope` metadata before adding them up.

  Once a cap is reached every verb returns `{:error, {:budget_exceeded,
  scope}}` without a provider call — cached answers included: a cap is a
  stop switch, so a runaway site goes quiet rather than half-quiet. The
  daily windows are rolling, not a calendar day: spend from 23:00 still
  counts at 09:00. The check reads the usage table plus the calls let through
  and not yet written to it (`PhoenixKitAI.Reservations`, an estimate, on
  this node). Calls held to the same cap are admitted one at a time: one
  person's under the person's lock, and everyone's under the cap's own lock
  while a site-wide or per-endpoint cap is set (`shared_lock_keys/1`), so
  two people cannot both pass on the same spend. An estimate can still fall
  short of the real cost, and each node counts its own calls. It also fails
  open — a database error reads as zero spend and no cap (for the monthly cap,
  as the last good sum) — because the module would otherwise refuse everything
  on a blip. A warning names the exception, once per outage per scope per node.

  The per-user caps bite when the caller passes `user_uuid:` (a PhoenixKit
  user uuid: the usage row has a foreign key on it) or `subject_key:` (any
  string naming who asks — an anonymous visitor's own id, an API client; the
  row's `subject_key`, module chain V7). With both, the user is the subject
  — unless the uuid names no user, whose rows carry the `subject_key`: then
  the subject is.
  A `user_uuid:` that names no user is written to the row's `subject_key`
  (and `metadata["unresolved_refs"]`), but on its own it still counts toward
  no per-user cap: pass the visitor's id as `subject_key:` to cap visitors
  one by one, or set `config :phoenix_kit_ai, unknown_user_as_subject: true`
  to have such a `user_uuid:` count as that subject (off by default, so a
  host passing visitor ids as `user_uuid:` is not newly capped).
  """

  import Ecto.Query

  require Logger

  alias PhoenixKitAI.{Endpoint, Money, Request}

  @scopes [:global, :global_month, :endpoint, :user, :user_calls]
  @money_scopes [:global, :global_month, :endpoint, :user]
  @user_scopes [:user, :user_calls]
  @settings %{
    global: "ai_daily_cap",
    global_month: "ai_monthly_cap",
    endpoint: "ai_daily_cap_per_endpoint",
    user: "ai_daily_cap_per_user",
    user_calls: "ai_daily_calls_per_user"
  }
  # The released versions' money caps, integer millionths of a dollar. The
  # monthly cap is newer than the move to dollars and has no old key.
  @legacy_settings %{
    global: "ai_daily_budget",
    endpoint: "ai_daily_budget_per_endpoint",
    user: "ai_daily_budget_per_user"
  }
  @warn_setting "ai_budget_warn_percent"
  @zone_setting "time_zone"
  # How long the month's spend sum is reused: the sum scans a whole month of
  # rows, which a busy site cannot afford on every call.
  @month_cache_ttl_ms 30_000
  # From this share of the cap up, the cached sum is reused for a couple of
  # seconds only: a 30 second window of spend can cross the cap from there.
  @month_zone_percent 90
  @month_zone_ttl_ms 2_000
  # After a failed month scan, how long calls stop retrying it (they serve the
  # last good sum, or zero) instead of each running the slow query again.
  @month_failure_backoff_ms 5_000
  # How long a running scan holds the others off when they have a sum to serve.
  @month_scan_lease_ms 5_000
  # A sum served after failed scans is reported again (once per interval) when
  # it is at least this old.
  @stale_notice_ms 10 * 60_000
  @default_warn_percent 80
  @window_seconds 24 * 60 * 60

  @type scope :: :global | :global_month | :endpoint | :user | :user_calls
  @typedoc "Dollars (a `Decimal`) for a money scope, a call count for `:user_calls`."
  @type amount :: Decimal.t() | non_neg_integer()
  @type status :: %{
          scope: scope(),
          spent: amount(),
          limit: amount(),
          remaining: Decimal.t() | integer()
        }

  @doc "The setting key for a scope's cap."
  @spec setting(scope()) :: String.t()
  def setting(scope) when scope in @scopes, do: Map.fetch!(@settings, scope)

  @doc "The settings keys the released versions kept the money caps under (millionths)."
  @spec legacy_settings() :: %{scope() => String.t()}
  def legacy_settings, do: @legacy_settings

  @doc """
  `:ok` when every configured cap has room, `{:error, {:budget_exceeded,
  scope}}` for the first scope that is reached, `{:error, {:budget_unmigrated,
  scope}}` for a cap still in the released versions' settings only. Emits the
  warning for scopes past the warn percent; `status/2` does not.

  `now` is the moment the windows are taken at. A caller that records the
  refusal (`GuardEvents.budget_refused/4`) passes the same one, so a check
  just before midnight and its event just after fall in one month.
  """
  @spec check(Endpoint.t(), keyword(), DateTime.t()) ::
          :ok | {:error, {:budget_exceeded | :budget_unmigrated, scope()}}
  def check(%Endpoint{} = endpoint, opts, now \\ DateTime.utc_now()) do
    limits = limits()

    case Enum.find(@money_scopes, &(limits[&1] == :unmigrated)) do
      nil ->
        who = who(opts, limits)
        entries = status(endpoint, who, limits, now)
        unread = take_unread()

        for %{scope: scope} = entry <- entries,
            scope not in unread,
            do: maybe_warn(entry, endpoint, who, now)

        case Enum.find(entries, &reached?/1) do
          %{scope: scope} -> {:error, {:budget_exceeded, scope}}
          nil -> :ok
        end

      scope ->
        log_unmigrated(scope)
        {:error, {:budget_unmigrated, scope}}
    end
  end

  @doc """
  Spent / limit / remaining for every scope that has a cap (the user scope
  only when `user_uuid:` or `subject_key:` is given), with no warnings or refusals — hosts show
  it, `check/2` acts on it. It fills the monthly sum's cache and reads through
  it: the monthly `:global_month` spend can be up to 30 seconds old (2 seconds
  from 90% of the cap up). Takes an endpoint struct or uuid.
  Money is dollars (`Decimal`), `:user_calls` a count. A scope still in the
  released versions' settings only is left out (`check/2` refuses on it).
  """
  @spec status(Endpoint.t() | String.t(), keyword()) :: [status()]
  def status(endpoint_uuid, opts) when is_binary(endpoint_uuid) do
    case PhoenixKitAI.get_endpoint(endpoint_uuid) do
      %Endpoint{} = endpoint -> status(endpoint, opts)
      _ -> []
    end
  end

  def status(%Endpoint{} = endpoint, opts) do
    limits = limits()
    entries = status(endpoint, who(opts, limits), limits, DateTime.utc_now())
    take_unread()
    entries
  end

  # A `user_uuid:` that is not a uuid (a visitor's own id) has no user scope:
  # the usage table's column is a uuid, so its sum could only fail — and was
  # logged as the database failing. A `subject_key:` is the per-user scopes'
  # subject when there is no user.
  #
  # What calls already let through are expected to cost is counted as spent
  # (`PhoenixKitAI.Reservations`), so calls running at the same time cannot
  # all pass on the same spend.
  defp status(endpoint, who, limits, now) do
    for scope <- @scopes,
        limit = limits[scope],
        positive?(limit),
        scope not in @user_scopes or who != nil,
        # A model asked straight through a connection has no endpoint to cap.
        scope != :endpoint or endpoint.uuid != nil do
      # What is in flight is read before the journal: a call whose row is
      # written (and its reservation ended) between the two reads is then
      # counted twice for a moment, never not at all.
      flight = PhoenixKitAI.Reservations.in_flight(flight_key(scope, endpoint, who))
      spent = add_in_flight(spent(scope, endpoint, who, limit, now), scope, flight)
      %{scope: scope, spent: spent, limit: limit, remaining: subtract(limit, spent)}
    end
  end

  defp add_in_flight(spent, scope, flight) do
    case {scope, spent} do
      {:user_calls, n} when is_integer(n) -> n + flight.requests
      {_, %Decimal{} = d} -> Decimal.add(d, flight.money)
      {_, other} -> other
    end
  end

  defp flight_key(scope, _endpoint, _who) when scope in [:global, :global_month], do: :all
  defp flight_key(:endpoint, %Endpoint{uuid: uuid}, _who), do: {:endpoint, uuid}
  defp flight_key(_user_scope, _endpoint, who), do: {:who, who}

  @doc """
  Whom a call's per-person caps count (`{:user, uuid}`, `{:subject, key}` or
  nil), as `check/3` decides it.
  """
  @spec who(keyword()) :: {:user, String.t()} | {:subject, String.t()} | nil
  def who(opts), do: who(opts, limits())

  @doc """
  The key one person's calls are admitted under one at a time
  (`PhoenixKitAI.Reservations.lock/2`): the identity the caps and the
  reservations count (`who/1`) — the user, else the visitor's subject — else
  the endpoint. Deriving it from `who/1` keeps the lock and the cap in
  agreement where they used to part: a `user_uuid:` that names no user counts
  under the call's `subject_key:`, so the lock takes the subject too (one
  users lookup, only while a per-user cap is set and both are named — the
  same lookup `who/1` itself makes).
  """
  @spec lock_key(Endpoint.t(), keyword()) :: term()
  def lock_key(%Endpoint{uuid: uuid}, opts) do
    case who(opts) do
      nil -> {:endpoint, uuid}
      {:user, user} -> {:who, user}
      {:subject, subject} -> {:who, subject}
    end
  end

  @doc """
  The locks beside the person's (`lock_key/2`) that a call on `endpoint` is
  admitted under (`PhoenixKitAI.Reservations.lock_all/2`): `:all` while a
  site-wide cap (daily or monthly) is set, `{:endpoint, uuid}` while the
  per-endpoint cap is. Two people checked against the same shared cap then
  take the same lock, so they cannot both pass on the same spend; with no
  shared cap set, calls of different people are admitted side by side.
  """
  @spec shared_lock_keys(Endpoint.t()) :: [term()]
  def shared_lock_keys(%Endpoint{uuid: uuid}) do
    limits = limits()

    if(positive?(limits[:global]) or positive?(limits[:global_month]), do: [:all], else: []) ++
      if(uuid != nil and positive?(limits[:endpoint]), do: [{:endpoint, uuid}], else: [])
  end

  # Whom the per-user scopes count: a PhoenixKit user, else the call's
  # external subject, else nobody. With both, the user — when there is one:
  # a uuid that names no user has its rows written without it (under the
  # call's `subject_key`), so counting it would count nothing, and the
  # caller who named a subject would never be capped. That costs one users
  # lookup while a per-user cap is set, for a call naming both — and, with
  # `unknown_user_as_subject` on, for every call naming a user (the uuid is
  # its own subject then).
  defp who(opts, limits) do
    subject = PhoenixKitAI.Request.subject_key(opts[:subject_key])
    # Opt-in: a `user_uuid:` that is no user counts as the subject its rows
    # are written under (`config :phoenix_kit_ai, unknown_user_as_subject:`).
    as_subject =
      if unknown_user_as_subject?(), do: PhoenixKitAI.Request.subject_key(opts[:user_uuid])

    case user_uuid(opts[:user_uuid]) do
      nil when is_binary(subject) -> {:subject, subject}
      nil when is_binary(as_subject) -> {:subject, as_subject}
      nil -> nil
      uuid -> user_or_subject(uuid, subject || as_subject, limits)
    end
  end

  defp user_or_subject(uuid, nil, _limits), do: {:user, uuid}

  defp user_or_subject(uuid, subject, limits) do
    if user_capped?(limits) and not user?(uuid), do: {:subject, subject}, else: {:user, uuid}
  end

  @doc """
  Whether a `user_uuid:` that names no PhoenixKit user counts for the
  per-user caps as the subject its rows carry (`config :phoenix_kit_ai,
  unknown_user_as_subject: true`; default `false`, where such a call
  selects no per-user cap unless it names a `subject_key:`).
  """
  @spec unknown_user_as_subject?() :: boolean()
  def unknown_user_as_subject?,
    do: Application.get_env(:phoenix_kit_ai, :unknown_user_as_subject, false) == true

  defp user_capped?(limits), do: Enum.any?(@user_scopes, &positive?(limits[&1]))

  # A failing lookup reads as a user: the call is counted as it was before.
  defp user?(uuid) do
    PhoenixKit.RepoHelper.repo().exists?(
      from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^uuid)
    )
  rescue
    _ -> true
  end

  defp user_uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp user_uuid(_value), do: nil

  @doc """
  The cap for a scope: dollars (`Decimal`) for a money scope, a call count for
  `:user_calls`; `0` = none (also for a cap not migrated yet).
  """
  @spec limit(scope()) :: amount()
  def limit(scope) when scope in @scopes do
    case limits()[scope] do
      :unmigrated -> Decimal.new(0)
      limit -> limit
    end
  end

  @doc "The warn threshold as a percentage of a cap (default 80)."
  @spec warn_percent() :: pos_integer()
  def warn_percent do
    case count(settings()[@warn_setting]) do
      0 -> @default_warn_percent
      percent -> percent
    end
  end

  @doc """
  Sets a scope's cap: dollars for a money scope — a `Decimal` or a dollar
  string (`"5"`, `"0.10"`) — or a call count for `:user_calls`; `0` removes
  it. A money cap given as any other integer or as a float is refused with
  `{:error, :ambiguous_amount}`: the released API took integer millionths of a
  dollar, and `set_limit(:global, 5_000_000)` must not become a $5,000,000 cap.
  """
  @spec set_limit(scope(), Decimal.t() | String.t() | non_neg_integer()) ::
          {:ok, term()} | {:error, term()}
  def set_limit(:user_calls, amount) when is_integer(amount) and amount >= 0,
    do: write(:user_calls, Integer.to_string(amount))

  def set_limit(scope, amount) when scope in @money_scopes do
    case Money.amount(amount) do
      {:ok, dollars} -> write(scope, Money.to_json(dollars))
      {:error, :ambiguous_amount} = error -> error
      :error -> {:error, :invalid_amount}
    end
  end

  def set_limit(_scope, _amount), do: {:error, :invalid_amount}

  defp write(scope, value),
    do: PhoenixKit.Settings.update_setting_with_module(setting(scope), value, "ai")

  @doc false
  # Forgets every "already warned" flag (tests). The pattern also matches the
  # other `{Budget, key, id}` entries in the flags table: the month's cached
  # sum and its failure backoff, the read-failure flags and the unparsable-cap
  # note, so this resets all of them.
  @spec reset_warnings() :: :ok
  def reset_warnings do
    :ets.match_delete(PhoenixKitAI.RequestCache.flags_table(), {{__MODULE__, :_, :_}, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # One cached batch read for the settings; the settings cache is
  # invalidated on every write, so `set_limit/2` takes effect at once.
  defp settings do
    keys =
      Map.values(@settings) ++ Map.values(@legacy_settings) ++ [@warn_setting, @zone_setting]

    PhoenixKit.Settings.get_settings_cached(keys, %{})
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  # scope => dollars (`Decimal`) | count | `:unmigrated`
  defp limits do
    values = settings()

    Map.new(@scopes, fn
      :user_calls ->
        {:user_calls, count(values[@settings.user_calls])}

      scope ->
        {scope, money_limit(scope, values[@settings[scope]], values[@legacy_settings[scope]])}
    end)
  end

  # The new key decides when it holds an amount; when it is missing, blank or
  # not a number, an old key that still holds a cap means the migration has
  # not run (a hand-edited blank must not drop the cap). A value that is set
  # but not a number and drops the cap anyway (no old key behind it) is
  # warned about, for every money scope — a typo must not silently switch a
  # cap off.
  defp money_limit(scope, value, legacy) do
    case Money.to_decimal(value) do
      {:ok, dollars} ->
        if Decimal.negative?(dollars), do: Decimal.new(0), else: dollars

      :error ->
        if Money.legacy_amount?(legacy) do
          :unmigrated
        else
          log_unparsable(scope, value)
          Decimal.new(0)
        end
    end
  end

  defp count(value) when is_integer(value) and value >= 0, do: value

  defp count(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, _} when int >= 0 -> int
      _ -> 0
    end
  end

  defp count(_other), do: 0

  defp positive?(%Decimal{} = amount), do: Decimal.compare(amount, 0) == :gt
  defp positive?(amount) when is_integer(amount), do: amount > 0
  defp positive?(_), do: false

  defp subtract(%Decimal{} = limit, spent), do: Decimal.sub(limit, spent)
  defp subtract(limit, spent), do: limit - spent

  defp reached?(%{remaining: %Decimal{} = remaining}), do: Decimal.compare(remaining, 0) != :gt
  defp reached?(%{remaining: remaining}), do: remaining <= 0

  # A cap that is set but not a number reads as no cap (fail open), so say so:
  # once per node and per distinct bad value (compared by hash, so the value
  # itself is not kept or logged). Blank is "no cap" on purpose.
  defp log_unparsable(scope, value) do
    if is_binary(value) and String.trim(value) != "" and Money.to_decimal(value) == :error do
      table = PhoenixKitAI.RequestCache.flags_table()
      key = {__MODULE__, :unparsable, scope}
      hash = :erlang.phash2(value)

      if :ets.lookup(table, key) != [{key, hash}] do
        :ets.insert(table, {key, hash})

        Logger.warning(
          "[PhoenixKitAI] #{@settings[scope]} is set but is not a number: the #{scope} " <>
            "spend cap is NOT enforced until it is a dollar amount such as \"100\" or \"0.10\""
        )
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  # Once per node, not on every refused call.
  defp log_unmigrated(scope) do
    key = {__MODULE__, :unmigrated, scope}
    table = PhoenixKitAI.RequestCache.flags_table()

    unless :ets.member(table, key) do
      :ets.insert(table, {key, true})

      Logger.error(
        "[PhoenixKitAI] the #{scope} spend cap is still in #{@legacy_settings[scope]} " <>
          "(millionths of a dollar) and not in #{@settings[scope]} (dollars): every AI call " <>
          "is refused until `mix phoenix_kit.update` has run the module's migrations"
      )
    end
  rescue
    _ -> :ok
  end

  # Dollars spent in the scope's window (a nil cost counts as zero), or for
  # :user_calls the number of calls. Only the read is shielded: the window is
  # computed outside, and a failing read is logged (once per outage per scope
  # per node) and reads as nothing spent. The month's sum handles its own
  # failures (`month_sum/3`): it falls back to the last good sum.
  defp spent(scope, endpoint, who, limit, now),
    do: read_spent(scope, window_start(scope, now), endpoint, who, limit)

  defp read_spent(:global_month, since, endpoint, who, limit) do
    guarded(:global_month, fn ->
      month_sum(since, limit, fn -> money(:global_month, since, endpoint, who) end)
    end)
  end

  defp read_spent(:user_calls, since, _endpoint, who, _limit),
    do: read(:user_calls, fn -> calls(since, who) end)

  defp read_spent(scope, since, endpoint, who, _limit),
    do: read(scope, fn -> money(scope, since, endpoint, who) end)

  @doc false
  # A database read of `scope`: its value, with the scope's read-failure flag
  # cleared; a failure is logged and reads as nothing spent. Only a real
  # database read belongs here — a sum served from the month cache proves
  # nothing about the database, and another scope's read proves nothing about
  # this one.
  def read(scope, fun), do: guarded(scope, fn -> fun.() |> read_ok(scope) end)

  defp guarded(scope, fun) do
    fun.()
  rescue
    error -> read_failed(scope, inspect(error.__struct__))
  catch
    :exit, _ -> read_failed(scope, "exit")
  end

  # Reads as nothing spent, so a call goes on (fail open), and marks the
  # scope unread for the check under way (`take_unread/0`): the warn step
  # neither sets nor clears its flag on a sum it never read, or every outage
  # warned again for a crossing it had already warned about.
  defp read_failed(scope, class) do
    log_read_failed(scope, class)
    mark_unread(scope)
    if scope == :user_calls, do: 0, else: Decimal.new(0)
  end

  defp mark_unread(scope),
    do: Process.put({__MODULE__, :unread}, [scope | Process.get({__MODULE__, :unread}, [])])

  # The scopes the last `status/4` could not read, the mark cleared.
  defp take_unread, do: Process.delete({__MODULE__, :unread}) || []

  # Once per outage per scope on this node, not on every call while the
  # database is down: the scope's flag clears on its next successful read, so a
  # later outage is logged again.
  defp log_read_failed(scope, class) do
    key = {__MODULE__, :read_failed, scope}
    table = PhoenixKitAI.RequestCache.flags_table()

    unless :ets.member(table, key) do
      :ets.insert(table, {key, true})

      Logger.warning(
        "[PhoenixKitAI] the #{scope} spend cap could not read the usage table (#{class}): " <>
          "the cap is not enforced on a fresh sum while reads fail " <>
          "(further failures of this scope are not logged on this node)"
      )
    end
  rescue
    _ -> :ok
  end

  # The flag is only written on a failure, so look before deleting: this runs
  # for every scope of every call, and a delete takes the table's write lock.
  defp read_ok(value, scope) do
    table = PhoenixKitAI.RequestCache.flags_table()
    key = {__MODULE__, :read_failed, scope}
    if :ets.member(table, key), do: :ets.delete(table, key)
    value
  rescue
    ArgumentError -> value
  end

  # The month's sum, reused for a short while. The key holds the month start,
  # so a new month (or another time zone) never sees the old sum. TTL 0, or
  # anything but a positive integer, turns the cache off (a bad TTL must not
  # raise and read as "nothing spent"); a failed read then reads as nothing
  # spent, like the other scopes.
  #
  # With the cache on:
  # - From 90% of the cap up to it, a sum is reused for 2 seconds at most: a
  #   30 second window of calls is only safe while the cap is far away, and
  #   how far is "far" does not depend on the notification setting. (At the cap
  #   nothing more is spent, so the full TTL stays.)
  # - A failed scan is never stored as a sum. The last good sum of the same
  #   month (even an expired one) is served instead, or zero when there is
  #   none, and for a few seconds calls do not scan again. A sum that old is
  #   logged again every few minutes (`log_stale/3`).
  # - A scan with an earlier sum to fall back on leaves a short lease behind
  #   (`month_scanning`): callers arriving meanwhile serve that sum instead of
  #   scanning too. The lease lapses on its own, so a scanner that crashes
  #   leaves nothing behind. With no earlier sum every caller scans, there is
  #   nothing else to answer with.
  @doc false
  def month_sum(since, limit, fun) do
    ttl = Application.get_env(:phoenix_kit_ai, :budget_month_cache_ttl, @month_cache_ttl_ms)

    if is_integer(ttl) and ttl > 0 do
      table = PhoenixKitAI.RequestCache.flags_table()
      now = System.monotonic_time(:millisecond)
      entry = cache_read(table, since)

      if fresh_entry?(entry, now, limit, ttl),
        do: elem(entry, 0),
        else: scan_month(table, since, entry, now, fun)
    else
      fun.() |> read_ok(:global_month)
    end
  end

  defp fresh_entry?({sum, scanned_at}, now, limit, ttl),
    do: now - scanned_at < entry_ttl(sum, limit, ttl)

  defp fresh_entry?(nil, _now, _limit, _ttl), do: false

  defp entry_ttl(sum, limit, ttl) do
    zone_start = Decimal.div(Decimal.mult(limit, @month_zone_percent), 100)

    if Decimal.lt?(sum, zone_start) or not Decimal.lt?(sum, limit),
      do: ttl,
      else: min(ttl, @month_zone_ttl_ms)
  end

  defp scan_month(table, since, entry, now, fun) do
    cond do
      until?(table, :month_failed, since, now) ->
        log_stale(entry, now)
        stale_sum(entry)

      entry != nil and not take_lease(table, since, now) ->
        stale_sum(entry)

      true ->
        case run_scan(fun) do
          {:ok, sum} ->
            read_ok(sum, :global_month)
            cache_write(table, since, sum, now)
            sum

          {:failed, class} ->
            put_until(table, :month_failed, since, System.monotonic_time(:millisecond))
            log_read_failed(:global_month, class)
            log_stale(entry, now)
            stale_sum(entry)
        end
    end
  end

  # The scan lease, taken atomically: callers arriving together used to each
  # see no lease and each scan. True when this caller holds it — a new one,
  # or one that had lapsed (taken over by a compare-and-swap, so of two
  # callers finding it lapsed only one scans). A held lease costs one lookup.
  defp take_lease(table, since, now) do
    key = {__MODULE__, :month_scanning, since}
    until = now + @month_scan_lease_ms

    cond do
      :ets.insert_new(table, {key, until}) ->
        true

      until?(table, :month_scanning, since, now) ->
        false

      true ->
        spec = [
          {{:"$1", :"$2"}, [{:==, :"$1", {:const, key}}, {:"=<", :"$2", now}], [{{:"$1", until}}]}
        ]

        :ets.select_replace(table, spec) == 1
    end
  rescue
    ArgumentError -> true
  end

  defp run_scan(fun) do
    {:ok, fun.()}
  rescue
    error -> {:failed, inspect(error.__struct__)}
  catch
    :exit, _ -> {:failed, "exit"}
  end

  defp stale_sum({sum, _scanned_at}), do: sum

  # No good sum to fall back on: zero, like any failed read, and not a read.
  defp stale_sum(nil) do
    mark_unread(:global_month)
    Decimal.new(0)
  end

  # The first failure is logged by `log_read_failed/2`; this is the reminder
  # that the sum in use keeps getting older, since spend after it is not
  # counted: at most once per interval, from the time the sum is that old.
  defp log_stale({_sum, scanned_at}, now) when now - scanned_at >= @stale_notice_ms do
    table = PhoenixKitAI.RequestCache.flags_table()
    key = {__MODULE__, :stale_notice, :global_month}

    last =
      case :ets.lookup(table, key) do
        [{_key, at}] -> at
        _ -> nil
      end

    if is_nil(last) or now - last >= @stale_notice_ms do
      :ets.insert(table, {key, now})

      Logger.warning(
        "[PhoenixKitAI] the global_month spend cap is still using a monthly sum that is " <>
          "#{div(now - scanned_at, 60_000)} minutes old because the usage table keeps " <>
          "failing: spend since then is not counted"
      )
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp log_stale(_entry, _now), do: :ok

  defp cache_read(table, since) do
    case :ets.lookup(table, {__MODULE__, :month_spent, since}) do
      [{_key, {sum, scanned_at}}] -> {sum, scanned_at}
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp until?(table, kind, since, now) do
    case :ets.lookup(table, {__MODULE__, kind, since}) do
      [{_key, until}] -> until > now
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  # A failure ends the scan's lease and starts the backoff.
  defp put_until(table, :month_failed, since, from) do
    :ets.delete(table, {__MODULE__, :month_scanning, since})
    :ets.insert(table, {{__MODULE__, :month_failed, since}, from + @month_failure_backoff_ms})
  rescue
    ArgumentError -> true
  end

  # Entries for other month starts are dead weight: drop them. A good scan
  # also ends a backoff and its own lease. `scanned_at` is the instant the scan
  # began, so the age of the sum is never understated.
  defp cache_write(table, since, sum, scanned_at) do
    for kind <- [:month_spent, :month_failed, :month_scanning] do
      :ets.select_delete(table, [
        {{{__MODULE__, kind, :"$1"}, :_}, [{:"=/=", :"$1", {:const, since}}], [true]}
      ])
    end

    :ets.delete(table, {__MODULE__, :month_failed, since})

    # A slow scan that ends last must not replace a newer sum with its older one.
    case cache_read(table, since) do
      {_sum, newer} when newer > scanned_at -> true
      _ -> :ets.insert(table, {{__MODULE__, :month_spent, since}, {sum, scanned_at}})
    end

    # The lease is released last, once the sum is stored: released before the
    # insert, a caller arriving in between would find the old expired entry,
    # take the lease and scan the month a second time.
    :ets.delete(table, {__MODULE__, :month_scanning, since})
  rescue
    ArgumentError -> true
  end

  # The monthly cap counts from the start of the site's calendar month, the
  # window `TaskLimits` uses; the others look at the trailing 24 hours.
  defp window_start(:global_month, now) do
    zone = settings()[@zone_setting] || "0"
    PhoenixKitAI.TaskLimits.windows(now, zone).month |> elem(0)
  end

  defp window_start(_scope, now), do: DateTime.add(now, -@window_seconds, :second)

  # Successful calls only, like the money sum: a failed call costs nothing
  # and is not the user's doing. Same literal status, same partial index.
  defp calls(since, who) do
    from(r in Request,
      where: r.inserted_at >= ^since and r.status == "success",
      select: count(r.uuid)
    )
    |> where_who(who)
    |> PhoenixKit.RepoHelper.repo().one()
    |> Kernel.||(0)
  end

  defp money(scope, since, endpoint, who) do
    # `"success"` must stay a literal, not `^status`: core (V193) indexes this
    # sum with partial indexes `WHERE status = 'success'`, and Postgres can only
    # use them when it can prove the query's condition matches — which it
    # cannot for a bound parameter once a prepared statement goes generic.
    query =
      from(r in Request,
        where: r.inserted_at >= ^since and r.status == "success",
        select: coalesce(sum(r.cost), 0)
      )

    query =
      case scope do
        :global -> query
        :global_month -> query
        :endpoint -> where(query, [r], r.endpoint_uuid == ^endpoint.uuid)
        :user -> where_who(query, who)
      end

    query |> PhoenixKit.RepoHelper.repo().one() |> Money.sum()
  end

  defp where_who(query, {:user, uuid}), do: where(query, [r], r.user_uuid == ^uuid)
  defp where_who(query, {:subject, key}), do: where(query, [r], r.subject_key == ^key)

  # Warn once per crossing: the flag is an ETS row per scope key and clears
  # when spend drops back under the line (a new day, or month).
  defp maybe_warn(%{spent: spent, limit: limit, scope: scope}, endpoint, who, now) do
    table = PhoenixKitAI.RequestCache.flags_table()
    key = {__MODULE__, scope, scope_id(scope, endpoint, who, now)}
    percent = percent_of(spent, limit)
    over? = percent >= warn_percent()
    warned? = :ets.member(table, key)

    cond do
      over? and not warned? ->
        :ets.insert(table, {key, true})

        Logger.warning(
          "[PhoenixKitAI] budget #{scope} at #{percent}% " <>
            "(#{show(spent)} of #{show(limit)} #{window_label(scope)})"
        )

        :telemetry.execute(
          [:phoenix_kit_ai, :budget, :warning],
          %{spent: measure(spent), limit: measure(limit)},
          Map.merge(%{scope: scope, endpoint_uuid: endpoint.uuid}, who_metadata(who))
        )

      not over? and warned? ->
        :ets.delete(table, key)

      true ->
        :ok
    end
  rescue
    _ -> :ok
  end

  # The whole percent of a cap spent, rounded down.
  defp percent_of(%Decimal{} = spent, limit) do
    spent
    |> Decimal.mult(100)
    |> Decimal.div(limit)
    |> Decimal.round(0, :floor)
    |> Decimal.to_integer()
  end

  defp percent_of(spent, limit), do: div(spent * 100, max(limit, 1))

  defp window_label(:global_month), do: "this month"
  defp window_label(_scope), do: "in 24h"

  defp show(%Decimal{} = dollars), do: "$" <> Decimal.to_string(dollars, :normal)
  defp show(calls), do: "#{calls} calls"

  defp measure(%Decimal{} = dollars), do: Decimal.to_float(dollars)
  defp measure(calls), do: calls

  # Telemetry names the user as it always did (nil when there is none) and
  # the subject only when the per-user scopes count one.
  defp who_metadata({:user, uuid}), do: %{user_uuid: uuid}
  defp who_metadata({:subject, key}), do: %{user_uuid: nil, subject_key: key}
  defp who_metadata(nil), do: %{user_uuid: nil}

  defp scope_id(:global, _endpoint, _user, _now), do: :all

  # The month's own flag: a node that warned last month and made no check
  # under the line since still warns for this month's crossing.
  defp scope_id(:global_month, _endpoint, _user, now),
    do: {:month, window_start(:global_month, now)}

  defp scope_id(:endpoint, endpoint, _user, _now), do: endpoint.uuid
  defp scope_id(:user, _endpoint, user, _now), do: user
  defp scope_id(:user_calls, _endpoint, user, _now), do: user
end
