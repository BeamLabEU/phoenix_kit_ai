defmodule PhoenixKitAI.Web.Endpoints do
  @moduledoc """
  LiveView for AI endpoints management.

  This module provides a comprehensive interface for managing AI endpoints
  in PhoenixKit. Each endpoint is a unified configuration containing
  provider credentials, model selection, and generation parameters.

  ## Features

  - **Endpoint Management**: Add, edit, delete, enable/disable AI endpoints
  - **Usage Statistics**: View request history and token usage
  - **Journal retention**: the periods the journal is kept, the nightly
    cleanup's outcome and a cleanup by hand (`PhoenixKitAI.Web.JournalRetention`)

  ## Route

  This LiveView is mounted at `{prefix}/admin/ai` and requires
  appropriate admin permissions.
  """

  alias PhoenixKitAI.Web.Dates
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Format
  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.Web.Access
  alias PhoenixKitAI.Web.AuthHelpers
  alias PhoenixKitAI.Web.Components.JournalRetentionCard
  alias PhoenixKitAI.Web.Components.MessageContent
  alias PhoenixKitAI.Web.JournalRetention
  alias PhoenixKitAI.Web.MessageShape
  alias PhoenixKitAI.Web.SortHelpers

  @usage_refresh_ms 500

  @retention_events JournalRetention.events()

  @valid_usage_sort_fields ~w(inserted_at endpoint_name model total_tokens latency_ms cost status)

  # Static field list (atoms only) — used for compile-time validation
  # of incoming `?sort=…` params. Labels live in `sort_options/0` below
  # so `gettext/1` sees a literal string at extract time.
  @sort_field_keys [
    :sort_order,
    :inserted_at,
    :name,
    :enabled,
    :model,
    :usage,
    :tokens,
    :cost,
    :last_used
  ]

  @valid_sort_fields Enum.map(@sort_field_keys, &Atom.to_string/1)

  @doc false
  # The count a noun after an abbreviated total agrees with: "1.5K tokens" is
  # many in every language, whatever the exact total's last digits would pick
  # (1 501 is Russian's singular).
  @spec plural_count(integer() | nil) :: non_neg_integer()
  def plural_count(n) when is_integer(n) and n >= 1000, do: 5
  def plural_count(n) when is_integer(n), do: n
  def plural_count(_n), do: 0

  defp sort_options do
    [
      {:sort_order, gettext("Manual")},
      {:inserted_at, gettext("Created")},
      {:name, gettext("Name")},
      {:enabled, gettext("Status")},
      {:model, gettext("Model")},
      {:usage, gettext("Requests")},
      {:tokens, gettext("Tokens")},
      {:cost, gettext("Cost")},
      {:last_used, gettext("Last used")}
    ]
  end

  # Breadcrumb title/subtitle for the active tab. Kept in sync with
  # `handle_params/3` on every navigation so the shared breadcrumb bar
  # never shows stale text after switching tabs (unlike @page_title,
  # which used to be set once in mount/3 and never touched again).
  # The header bar draws the trail (`Admin Panel / AI / Endpoints`) from
  # `page_section` + `page_title`, so the title names this page only.
  defp tab_title_and_subtitle("usage") do
    {gettext("Usage"), gettext("Monitor API requests, token usage, and costs")}
  end

  defp tab_title_and_subtitle(_tab) do
    {gettext("Endpoints"),
     gettext("Artificial intelligence — manage provider endpoints and API configurations")}
  end

  @page_size 20
  # `PhoenixKit.Utils.Reorder`'s cap on one drag's payload.
  @manual_page_size 500

  @manage_endpoints "ai.manage_endpoints"
  @view_usage "ai.view_usage"

  @impl true
  def mount(_params, session, socket) do
    current_path = get_current_path(socket, session)
    project_title = Settings.get_project_title()

    # Subscribe to real-time updates
    if connected?(socket) do
      AI.subscribe_endpoints()
      AI.subscribe_requests()
      # The journal's retention periods and the outcome of its cleanups.
      Settings.subscribe()
    end

    # Default to the endpoints tab; `handle_params/3` re-derives both for the
    # tab actually requested.
    {page_title, page_subtitle} = tab_title_and_subtitle("endpoints")

    # No DB queries here — `mount/3` runs twice (HTTP + WebSocket).
    # `has_endpoints` and the data load happen in `handle_params/3`.
    socket =
      socket
      |> Access.assign_session(session)
      |> JournalRetention.assign_defaults()
      |> assign(:current_path, current_path)
      |> assign(:page_section, gettext("AI"))
      |> assign(:page_section_path, PhoenixKitAI.Routes.ai_path())
      |> assign(:page_crumbs, [])
      |> assign(:page_title, page_title)
      |> assign(:page_subtitle, page_subtitle)
      |> assign(:project_title, project_title)
      # The page sits on the base `ai` key; what the sub-keys gate is
      # checked here and again in every event below.
      |> assign(:can_manage_endpoints, Access.can?(socket, @manage_endpoints))
      |> assign(:can_view_usage, Access.can?(socket, @view_usage))
      |> assign(:endpoints, [])
      |> assign(:endpoint_stats, %{})
      |> assign(:integrations_by_uuid, %{})
      |> assign(:has_endpoints, false)
      |> assign(:sort_by, :inserted_at)
      |> assign(:sort_dir, :desc)
      |> assign(:sort_options, sort_options())
      |> assign(:endpoints_page, 1)
      |> assign(:page_size, @page_size)
      |> assign(:total_endpoints, 0)
      |> assign(:active_tab, "endpoints")
      |> assign(:usage_loaded, false)
      |> assign(:usage_stats, nil)
      |> assign(:usage_requests, [])
      |> assign(:usage_page, 1)
      |> assign(:usage_total_requests, 0)
      |> assign(:selected_request, nil)
      # Usage tab filters and sorting
      |> assign(:usage_sort_by, :inserted_at)
      |> assign(:usage_refresh_timer, nil)
      |> assign(:usage_sort_dir, :desc)
      |> assign(:usage_filter_endpoint, nil)
      |> assign(:usage_filter_model, nil)
      |> assign(:usage_filter_status, nil)
      |> assign(:usage_filter_source, nil)
      |> assign(:usage_filter_date, "7d")
      |> assign(:usage_filter_options, %{endpoints: [], models: [], statuses: [], sources: []})

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    # Redirect /admin/ai to /admin/ai/endpoints
    if socket.assigns.live_action == :index do
      # Build locale-aware redirect path from the current URI
      base_path = URI.parse(uri).path |> String.trim_trailing("/")

      {:noreply, push_navigate(socket, to: base_path <> "/endpoints", replace: true)}
    else
      # Determine active tab from live_action
      tab =
        case socket.assigns.live_action do
          :usage -> "usage"
          :endpoints -> "endpoints"
          _ -> "endpoints"
        end

      # Update current_path based on actual URI for proper nav highlighting
      current_path = URI.parse(uri).path

      {page_title, page_subtitle} = tab_title_and_subtitle(tab)

      socket =
        socket
        |> assign(:active_tab, tab)
        |> assign(:current_path, current_path)
        |> assign(:page_title, page_title)
        |> assign(:page_subtitle, page_subtitle)

      # Apply tab-specific params
      # Re-read on every patch, not only at mount: core refreshes the scope
      # live, and the filters and sorting of the Usage tab are patches.
      can_view_usage = Access.can?(socket, @view_usage)
      socket = assign(socket, :can_view_usage, can_view_usage)

      socket =
        case tab do
          "endpoints" ->
            {sort_by, sort_dir, page} = parse_sort_params(params)

            socket
            |> assign(:sort_by, sort_by)
            |> assign(:sort_dir, manual_dir(sort_by, sort_dir))
            |> assign(:endpoints_page, page)
            |> maybe_reload_endpoints(tab)
            |> JournalRetention.assign_retained_since()

          "usage" when not can_view_usage ->
            leave_usage(socket)

          "usage" ->
            {sort_by, sort_dir, filters} = parse_usage_params(params)

            socket
            |> assign(:usage_sort_by, sort_by)
            |> assign(:usage_sort_dir, sort_dir)
            |> assign(:usage_filter_endpoint, filters.endpoint)
            |> assign(:usage_filter_model, filters.model)
            |> assign(:usage_filter_status, filters.status)
            |> assign(:usage_filter_source, filters.source)
            |> assign(:usage_filter_date, filters.date)
            |> load_retention()
            |> load_usage_data()

          _ ->
            socket
        end

      {:noreply, socket}
    end
  end

  defp parse_sort_params(params) do
    SortHelpers.parse_sort_params(params,
      valid_fields: @valid_sort_fields,
      default_sort: :inserted_at,
      # Newest first, matching the value mount assigns before handle_params
      # runs (PR #9 review, L2: the two defaults disagreed).
      default_dir: :desc
    )
  end

  # Manual order has one direction. The selector hides its direction
  # button there, and a drag writes positions 1..N in the order shown, so
  # a list shown descending would save the reverse of what was dropped.
  defp manual_dir(:sort_order, _dir), do: :asc
  defp manual_dir(_sort_by, dir), do: dir

  defp parse_usage_params(params) do
    sort_by =
      case params["sort"] do
        field when is_binary(field) and field in @valid_usage_sort_fields ->
          String.to_existing_atom(field)

        _ ->
          :inserted_at
      end

    sort_dir =
      case params["dir"] do
        "asc" -> :asc
        "desc" -> :desc
        _ -> :desc
      end

    filters = %{
      endpoint: parse_endpoint_filter(params["endpoint"]),
      model: parse_string_param(params["model"]),
      status: parse_string_param(params["status"]),
      source: parse_string_param(params["source"]),
      date: parse_date_filter(params["date"])
    }

    {sort_by, sort_dir, filters}
  end

  @valid_date_filters ~w(today 7d 30d all)

  defp parse_date_filter(nil), do: "7d"
  defp parse_date_filter(""), do: "7d"
  defp parse_date_filter(value) when value in @valid_date_filters, do: value
  defp parse_date_filter(_), do: "7d"

  # Endpoint filter — always a UUID string in the current schema
  # (`Request.endpoint_uuid`). Earlier versions of this column were
  # an integer ID, which is why this helper used to coerce numeric
  # strings to integers. Now the consumer (`maybe_filter_by/3` on
  # `:endpoint_uuid`) only accepts binary, so we keep the value as
  # a string. Empty / nil → nil so `maybe_filter_by` skips the clause.
  defp parse_endpoint_filter(nil), do: nil
  defp parse_endpoint_filter(""), do: nil
  defp parse_endpoint_filter(value) when is_binary(value), do: value

  defp parse_string_param(nil), do: nil
  defp parse_string_param(""), do: nil
  defp parse_string_param(value), do: value

  defp build_usage_url(sort_by, sort_dir, assigns) do
    # Only include date in URL if it's not the default
    date_param =
      if assigns[:usage_filter_date] != "7d", do: assigns[:usage_filter_date], else: nil

    params =
      [
        {"sort", Atom.to_string(sort_by)},
        {"dir", Atom.to_string(sort_dir)}
      ]
      |> maybe_add_url_param("endpoint", assigns[:usage_filter_endpoint])
      |> maybe_add_url_param("model", assigns[:usage_filter_model])
      |> maybe_add_url_param("status", assigns[:usage_filter_status])
      |> maybe_add_url_param("source", assigns[:usage_filter_source])
      |> maybe_add_url_param("date", date_param)

    query = URI.encode_query(params)
    PhoenixKitAI.Routes.ai_path() <> "/usage?#{query}"
  end

  # The retention card is read when the tab first opens; later it follows
  # the settings broadcasts, so a filter change keeps what is being typed.
  defp load_retention(%{assigns: %{usage_loaded: true}} = socket), do: socket
  defp load_retention(socket), do: JournalRetention.load(socket)

  defp maybe_add_url_param(params, _key, nil), do: params
  defp maybe_add_url_param(params, key, value), do: params ++ [{key, to_string(value)}]

  defp maybe_reload_endpoints(socket, "endpoints") do
    reload_endpoints(socket)
  end

  defp maybe_reload_endpoints(socket, _tab), do: socket

  # ===========================================
  # ENDPOINT ACTIONS
  # ===========================================

  # The list sits on the base `ai` key; changing endpoints needs
  # ai.manage_endpoints and reading requests ai.view_usage, re-checked on
  # every event against the scope as it is now (core refreshes it live).
  @manage_events ~w(toggle_endpoint delete_endpoint reorder_endpoints)
  @usage_events ~w(load_more_requests show_request_details)

  @impl true
  def handle_event(event, params, socket) when event in @manage_events do
    if Access.can?(socket, @manage_endpoints),
      do: manage_event(event, params, socket),
      else: {:noreply, deny(socket)}
  end

  def handle_event(event, params, socket) when event in @usage_events do
    if Access.can?(socket, @view_usage),
      do: usage_event(event, params, socket),
      else: {:noreply, deny(socket)}
  end

  @impl true
  def handle_event("sort", %{"by" => field}, socket) do
    current_sort_by = socket.assigns.sort_by
    field = SortHelpers.parse_sort_field(field, @valid_sort_fields, current_sort_by)
    current_sort_dir = socket.assigns.sort_dir

    # Toggle direction if same field, otherwise default to desc
    sort_dir =
      if field == current_sort_by do
        if current_sort_dir == :asc, do: :desc, else: :asc
      else
        :desc
      end

    # Reset to page 1 when sorting changes, update URL with sort params
    path = PhoenixKitAI.Routes.ai_path() <> "/endpoints?sort=#{field}&dir=#{sort_dir}"
    {:noreply, push_patch(socket, to: path)}
  end

  # `<.sort_selector>` event. The field select sends `sort_by` only; the
  # direction button sends `sort_dir` only. Each missing param is read
  # from `socket.assigns` so two events in flight can't clobber each
  # other (race-free by construction). See sort_selector moduledoc.
  @impl true
  def handle_event("sort_form", params, socket) do
    field_str = params["sort_by"] || Atom.to_string(socket.assigns.sort_by)
    dir_str = params["sort_dir"] || Atom.to_string(socket.assigns.sort_dir)
    field = SortHelpers.parse_sort_field(field_str, @valid_sort_fields, socket.assigns.sort_by)
    dir = manual_dir(field, SortHelpers.parse_sort_dir(dir_str, socket.assigns.sort_dir))
    path = PhoenixKitAI.Routes.ai_path() <> "/endpoints?sort=#{field}&dir=#{dir}"
    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, ""} when page > 0 ->
        sort_by = socket.assigns.sort_by
        sort_dir = socket.assigns.sort_dir

        path = build_endpoints_url(sort_by, sort_dir, page)
        {:noreply, push_patch(socket, to: path)}

      _ ->
        {:noreply, socket}
    end
  end

  # ===========================================
  # USAGE TAB
  # ===========================================

  @impl true
  def handle_event("usage_sort", %{"by" => field}, socket) do
    current_sort_by = socket.assigns.usage_sort_by
    field = SortHelpers.parse_sort_field(field, @valid_usage_sort_fields, current_sort_by)
    current_sort_dir = socket.assigns.usage_sort_dir

    sort_dir =
      if field == current_sort_by do
        if current_sort_dir == :asc, do: :desc, else: :asc
      else
        :desc
      end

    path = build_usage_url(field, sort_dir, socket.assigns)
    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("usage_filter", params, socket) do
    # Extract values with defaults (some fields may be hidden when < 2 options)
    endpoint = Map.get(params, "endpoint", "")
    model = Map.get(params, "model", "")
    status = Map.get(params, "status", "")
    source = Map.get(params, "source", "")
    date = Map.get(params, "date", "7d")

    # Build new assigns for URL generation
    new_assigns = %{
      usage_sort_by: socket.assigns.usage_sort_by,
      usage_sort_dir: socket.assigns.usage_sort_dir,
      usage_filter_endpoint: if(endpoint == "", do: nil, else: parse_endpoint_filter(endpoint)),
      usage_filter_model: if(model == "", do: nil, else: model),
      usage_filter_status: if(status == "", do: nil, else: status),
      usage_filter_source: if(source == "", do: nil, else: source),
      usage_filter_date: if(date == "", do: "7d", else: date)
    }

    path = build_usage_url(new_assigns.usage_sort_by, new_assigns.usage_sort_dir, new_assigns)
    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("clear_usage_filters", _params, socket) do
    path =
      build_usage_url(socket.assigns.usage_sort_by, socket.assigns.usage_sort_dir, %{
        usage_filter_endpoint: nil,
        usage_filter_model: nil,
        usage_filter_status: nil,
        usage_filter_source: nil,
        usage_filter_date: "7d"
      })

    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("close_request_details", _params, socket) do
    {:noreply, assign(socket, :selected_request, nil)}
  end

  # ===========================================
  # JOURNAL RETENTION
  # ===========================================

  @impl true
  def handle_event(event, params, socket) when event in @retention_events,
    do: JournalRetention.handle_event(event, params, socket)

  @impl true
  def handle_async(name, result, socket)
      when name in [:retention_save_preview, :retention_run_preview],
      do: JournalRetention.handle_async(name, result, socket)

  # ===========================================
  # PUBSUB HANDLERS - Real-time updates
  # ===========================================

  @impl true
  def handle_info({event, _endpoint}, socket)
      when event in [:endpoint_created, :endpoint_updated, :endpoint_deleted] do
    # Reload endpoints list when any endpoint changes
    {:noreply, reload_endpoints(socket)}
  end

  # A request was logged. Reloading the usage tab runs the request list
  # and the dashboard aggregates, and a busy site logs many requests a
  # second, so the reload is coalesced: the first message starts a timer
  # and the ones arriving before it fires are covered by that one reload.
  # A refresh reads every row on screen again, up to twice a second: past
  # this many pages it goes back to them, and "Load more" goes on from there.
  @max_refresh_pages 25

  @impl true
  def handle_info({:request_created, _request}, socket) do
    if socket.assigns.active_tab == "usage" and is_nil(socket.assigns.usage_refresh_timer) do
      timer = Process.send_after(self(), :refresh_usage, @usage_refresh_ms)
      {:noreply, assign(socket, :usage_refresh_timer, timer)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:refresh_usage, socket) do
    socket = assign(socket, :usage_refresh_timer, nil)

    cond do
      socket.assigns.active_tab != "usage" ->
        {:noreply, socket}

      # The live scope lost ai.view_usage while the tab was open: stop
      # showing requests at once and leave the tab, rather than reload.
      not Access.can?(socket, @view_usage) ->
        {:noreply, leave_usage(socket)}

      true ->
        {:noreply,
         socket
         |> reload_usage_requests(socket.assigns.usage_page |> max(1) |> min(@max_refresh_pages))
         |> update_usage_stats()}
    end
  end

  # Core's settings topic: the retention card's two settings are drawn from
  # the value in the message; after a cleanup the journal is shown again.
  # Every other setting is skipped quietly here, before the catch-all logs.
  @impl true
  def handle_info({:setting_changed, key, value}, socket) do
    if JournalRetention.setting?(key),
      do: {:noreply, retention_changed(socket, key, value)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_info({:setting_deleted, key}, socket) do
    if JournalRetention.setting?(key),
      do: {:noreply, retention_changed(socket, key, nil)},
      else: {:noreply, socket}
  end

  # A stamp's broadcast asks for the cleanup job to be read again once its
  # attempt is closed (`JournalRetention.handle_setting/3`).
  @impl true
  def handle_info(:retention_job_reread, socket),
    do: {:noreply, JournalRetention.reread_job(socket)}

  # Catch-all for unmatched messages (PubSub from other modules, late
  # replies after navigation, etc.). Log at :debug per the workspace
  # sync precedent — never silently swallow a message we didn't expect.
  @impl true
  def handle_info(msg, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.Endpoints] unhandled handle_info: #{MessageShape.describe(msg)}"
    end)

    {:noreply, socket}
  end

  # ===========================================
  # PRIVATE HELPERS
  # ===========================================

  defp retention_changed(socket, key, value) do
    case JournalRetention.handle_setting(socket, key, value) do
      {:last_run, socket} -> reload_after_cleanup(socket)
      {:periods, socket} -> socket
    end
  end

  defp reload_after_cleanup(%{assigns: %{active_tab: "usage", usage_loaded: true}} = socket),
    do: socket |> reload_usage_requests() |> update_usage_stats()

  defp reload_after_cleanup(%{assigns: %{active_tab: "endpoints"}} = socket),
    do: reload_endpoints(socket)

  defp reload_after_cleanup(socket), do: socket

  defp reload_endpoints_and_presence(socket) do
    socket = reload_endpoints(socket)
    assign(socket, :has_endpoints, not Enum.empty?(socket.assigns.endpoints))
  end

  defp reload_endpoints(socket) do
    sort_by = socket.assigns.sort_by
    sort_dir = socket.assigns.sort_dir

    # Manual order shows every endpoint on one page: a drag rewrites the
    # positions of the rows shown to 1..N, which on a later page would tie
    # with the first page's.
    {page, page_size} =
      if sort_by == :sort_order,
        do: {1, @manual_page_size},
        else: {socket.assigns.endpoints_page, @page_size}

    list = fn page ->
      AI.list_endpoints(sort_by: sort_by, sort_dir: sort_dir, page: page, page_size: page_size)
    end

    # A page past the end (its last row was just deleted, or an old link)
    # shows the last page that has rows, as the Prompts list does.
    {page, {endpoints, total}} =
      case list.(page) do
        {[], total} when total > 0 and page > 1 ->
          last = ceil(total / page_size)
          {last, list.(last)}

        result ->
          {page, result}
      end

    endpoint_stats = AI.get_endpoint_usage_stats()

    # Map of integration_uuid → connection (`%{name, data}`) for every
    # provider this module supports. Loaded once so per-endpoint
    # rendering can pull both the health status AND the integration
    # name + masked api_key without an N+1 of
    # `Integrations.connected?/1` / `get_credentials/1` calls. An
    # endpoint whose `integration_uuid` is not a key in this map is
    # an orphan (the integration row was deleted) — including a
    # Mistral- or DeepSeek-bound endpoint whose connection lives under
    # a non-openrouter provider key.
    integrations_by_uuid =
      Endpoint.valid_providers()
      |> Enum.flat_map(&PhoenixKit.Integrations.list_connections/1)
      |> Map.new(fn conn -> {conn.uuid, conn} end)

    socket
    |> assign(:endpoints, endpoints)
    |> assign(:endpoint_stats, endpoint_stats)
    |> assign(:integrations_by_uuid, integrations_by_uuid)
    |> assign(:total_endpoints, total)
    |> assign(:endpoints_page, page)
    |> assign(:page_size, page_size)
    |> assign(:has_endpoints, total > 0)
  end

  defp build_endpoints_url(sort_by, sort_dir, page) do
    base = PhoenixKitAI.Routes.ai_path() <> "/endpoints?sort=#{sort_by}&dir=#{sort_dir}"

    if page > 1 do
      base <> "&page=#{page}"
    else
      base
    end
  end

  defp load_usage_data(socket) do
    # Only load stats and filter options on first load
    socket =
      if socket.assigns.usage_loaded do
        socket
      else
        stats = AI.get_dashboard_stats()
        filter_options = AI.get_request_filter_options()

        socket
        |> assign(:usage_loaded, true)
        |> assign(:usage_stats, stats)
        |> assign(:usage_filter_options, filter_options)
      end

    # Always reload requests with current filters/sort
    reload_usage_requests(socket)
  end

  # `pages` is how many pages of 20 to load as the first page: 1 after a
  # filter or sort change, and the number already loaded on a live refresh,
  # so rows brought in with "Load more" stay on screen.
  defp reload_usage_requests(socket, pages \\ 1) do
    opts =
      [
        page: 1,
        page_size: 20 * pages,
        sort_by: socket.assigns.usage_sort_by,
        sort_dir: socket.assigns.usage_sort_dir,
        preload: [:prompt]
      ]
      |> maybe_add_filter(:endpoint_uuid, socket.assigns.usage_filter_endpoint)
      |> maybe_add_filter(:model, socket.assigns.usage_filter_model)
      |> maybe_add_filter(:status, socket.assigns.usage_filter_status)
      |> maybe_add_filter(:source, socket.assigns.usage_filter_source)
      |> maybe_add_filter(
        :since,
        date_filter_to_datetime(
          socket.assigns.usage_filter_date,
          socket.assigns[:phoenix_kit_current_scope]
        )
      )

    {requests, total} = AI.list_requests(opts)

    socket
    |> assign(:usage_requests, requests)
    |> assign(:usage_total_requests, total)
    |> assign(:usage_page, pages)
  end

  defp update_usage_stats(socket) do
    stats = AI.get_dashboard_stats()
    filter_options = AI.get_request_filter_options()

    socket
    |> assign(:usage_stats, stats)
    |> assign(:usage_filter_options, filter_options)
  end

  defp maybe_add_filter(opts, _key, nil), do: opts
  defp maybe_add_filter(opts, _key, ""), do: opts
  defp maybe_add_filter(opts, key, value), do: Keyword.put(opts, key, value)

  # Convert date filter string to DateTime for the :since filter
  # "Today" is the viewer's: from their midnight, in their time zone.
  defp date_filter_to_datetime("today", viewer), do: Dates.day_start(viewer)
  defp date_filter_to_datetime(other, _viewer), do: date_filter_to_datetime(other)

  defp date_filter_to_datetime("7d") do
    UtilsDate.utc_now()
    |> DateTime.add(-7, :day)
  end

  defp date_filter_to_datetime("30d") do
    UtilsDate.utc_now()
    |> DateTime.add(-30, :day)
  end

  defp date_filter_to_datetime("all"), do: nil
  defp date_filter_to_datetime(_), do: nil

  defp get_current_path(socket, session) do
    case socket.assigns do
      %{__changed__: _, current_path: path} when is_binary(path) -> path
      _ -> session["current_path"] || PhoenixKitAI.Routes.ai_path()
    end
  end

  defp format_bytes(bytes), do: Format.bytes(bytes, unknown: "-")

  # Activity attribution — passed through to AI.update_endpoint/3 and
  # AI.delete_endpoint/2 so the mutation is logged against the right
  # actor. See PhoenixKitAI moduledoc for the activity logging pattern.
  defp actor_opts(socket), do: AuthHelpers.actor_opts(socket)

  attr(:source, :string, default: nil)

  # A usage row's cost that came from a price the provider did not report:
  # entered by hand on the endpoint, or Anthropic's built-in list price.
  defp cost_source_badge(%{source: "manual"} = assigns) do
    ~H"""
    <span
      data-cost-source="manual"
      class="badge badge-ghost badge-xs h-auto ml-1"
      title={gettext("Counted from the price entered by hand on the endpoint")}
    >
      {gettext("entered by hand")}
    </span>
    """
  end

  defp cost_source_badge(%{source: "table"} = assigns) do
    ~H"""
    <span
      data-cost-source="table"
      class="badge badge-ghost badge-xs h-auto ml-1"
      title={gettext("Counted from the built-in list price, which may be out of date")}
    >
      {gettext("list price")}
    </span>
    """
  end

  defp cost_source_badge(assigns), do: ~H""

  defp manage_event("toggle_endpoint", %{"uuid" => uuid}, socket) do
    # Same stale-row handling as `delete_endpoint` below.
    with %Endpoint{} = endpoint <- AI.get_endpoint(uuid),
         {:ok, updated} <-
           AI.update_endpoint(endpoint, %{enabled: !endpoint.enabled}, actor_opts(socket)) do
      message =
        if updated.enabled,
          do: gettext("Endpoint enabled"),
          else: gettext("Endpoint disabled")

      {:noreply,
       socket
       |> reload_endpoints()
       |> put_flash(:info, message)}
    else
      nil ->
        {:noreply,
         socket
         |> reload_endpoints_and_presence()
         |> put_flash(:error, gettext("Endpoint not found"))}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update endpoint"))}
    end
  end

  defp manage_event("delete_endpoint", %{"uuid" => uuid}, socket) do
    # The row can be gone already (deleted in another tab while this
    # list was open): say so and refresh the list, rather than raise.
    with %Endpoint{} = endpoint <- AI.get_endpoint(uuid),
         {:ok, _} <- AI.delete_endpoint(endpoint, actor_opts(socket)) do
      {:noreply,
       socket
       |> reload_endpoints_and_presence()
       |> put_flash(:info, gettext("Endpoint deleted"))}
    else
      nil ->
        {:noreply,
         socket
         |> reload_endpoints_and_presence()
         |> put_flash(:error, gettext("Endpoint not found"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to delete endpoint"))}
    end
  end

  defp manage_event("reorder_endpoints", %{"ordered_ids" => ordered_ids} = params, socket)
       when is_list(ordered_ids) do
    moved_id = params["moved_id"]

    case AI.reorder_endpoints(ordered_ids, actor_opts(socket)) do
      :ok ->
        {:noreply,
         socket
         |> push_event("sortable:flash", %{uuid: moved_id, status: "ok"})
         |> reload_endpoints()}

      {:error, :too_many_uuids} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Too many endpoints to reorder at once."))
         |> push_event("sortable:flash", %{uuid: moved_id, status: "error"})
         |> reload_endpoints()}
    end
  end

  defp usage_event("load_more_requests", _params, socket) do
    page = socket.assigns.usage_page + 1

    opts =
      [
        page: page,
        page_size: 20,
        sort_by: socket.assigns.usage_sort_by,
        sort_dir: socket.assigns.usage_sort_dir,
        preload: [:prompt]
      ]
      |> maybe_add_filter(:endpoint_uuid, socket.assigns.usage_filter_endpoint)
      |> maybe_add_filter(:model, socket.assigns.usage_filter_model)
      |> maybe_add_filter(:status, socket.assigns.usage_filter_status)
      |> maybe_add_filter(:source, socket.assigns.usage_filter_source)
      |> maybe_add_filter(
        :since,
        date_filter_to_datetime(
          socket.assigns.usage_filter_date,
          socket.assigns[:phoenix_kit_current_scope]
        )
      )

    {new_requests, _total} = AI.list_requests(opts)

    socket =
      socket
      |> assign(:usage_page, page)
      |> assign(:usage_requests, socket.assigns.usage_requests ++ new_requests)

    {:noreply, socket}
  end

  defp usage_event("show_request_details", %{"uuid" => uuid}, socket) do
    request = Enum.find(socket.assigns.usage_requests, fn r -> to_string(r.uuid) == uuid end)

    {:noreply, assign(socket, :selected_request, request)}
  end

  @doc """
  Core calls this when the viewer's scope changes under the open page (a
  grant or revoke, a role switch) and it decides the page may stay — which it
  does for a lost `ai.view_usage`, since the page is on the base `ai` key.
  Every sub-key gate is recomputed here; a lost `ai.view_usage` on the Usage
  tab drops the loaded requests and the open request and leaves the tab.
  """
  @spec phoenix_kit_scope_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def phoenix_kit_scope_changed(socket) do
    can_view_usage = Access.can?(socket, @view_usage)

    socket =
      socket
      |> assign(:can_manage_endpoints, Access.can?(socket, @manage_endpoints))
      |> JournalRetention.refresh_access()

    cond do
      can_view_usage ->
        assign(socket, :can_view_usage, true)

      socket.assigns.active_tab == "usage" ->
        leave_usage(socket)

      true ->
        assign(socket, can_view_usage: false, usage_requests: [], selected_request: nil)
    end
  end

  # Drops every loaded request (the template renders the tab only while
  # `@can_view_usage` holds) and goes to the endpoint list.
  defp leave_usage(socket) do
    socket
    |> assign(
      can_view_usage: false,
      usage_requests: [],
      usage_stats: nil,
      selected_request: nil,
      usage_loaded: false
    )
    |> put_flash(:error, gettext("You don't have permission to see AI usage."))
    |> push_navigate(to: PhoenixKitAI.Routes.ai_path() <> "/endpoints")
  end

  defp deny(socket),
    do: put_flash(socket, :error, gettext("You don't have permission to do that."))
end
