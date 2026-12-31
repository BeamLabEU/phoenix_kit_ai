defmodule PhoenixKitAI.Web.Reviews do
  @moduledoc """
  LiveView of the review envelope (`PhoenixKitAI.Reviews`): the AI results
  apps have put up for a person's word, filtered by status (pending by
  default) and kind: pending ones oldest first, as a queue is worked, the
  others newest first. Every holder of the base `ai` permission
  sees the list; confirming or rejecting needs `ai.review` or `ai.manage`
  (or an Owner),
  checked again on every event against the scope as it is now
  (`PhoenixKitAI.Web.Access`) and once more by `Reviews.decide/3`. A
  decision runs the app's `on_decide` handler for the kind; when the handler
  refuses, the review stays pending and the page says so.

  The list shows 50 reviews at a time; "Load more" (or scrolling to the
  end) shows the next ones. A row's summary is the kind's handler's
  `summary/1` when it has one, else the payload's top-level fields, one
  per line; the whole payload is one click away under every row.

  Mounted at `{prefix}/admin/ai/reviews`.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Number
  alias PhoenixKitAI.{Review, Reviews}
  alias PhoenixKitAI.Web.Access
  alias PhoenixKitAI.Web.MessageShape

  @page_size 50
  @statuses ~w(pending confirmed rejected all)
  # The fallback summary: at most this many top-level fields, each value
  # cut to this many characters.
  @summary_fields 8
  @summary_value_chars 200
  # The most of a payload's JSON one row shows.
  @payload_max 20_000
  # The most rows the page holds. Each reload reads the list again from the
  # top, so without a ceiling a long scroll kept growing every reload.
  @max_shown 1000
  # A handler's summary is cut to this many characters.
  @summary_max 2_000
  @reload_delay_ms 500

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket), do: Reviews.subscribe()

    socket =
      socket
      |> Access.assign_session(session)
      |> assign(:current_path, PhoenixKitAI.Routes.ai_path() <> "/reviews")
      |> assign(:page_section, gettext("AI"))
      |> assign(:page_section_path, PhoenixKitAI.Routes.ai_path())
      |> assign(:page_crumbs, [])
      |> assign(:page_title, gettext("Reviews"))
      |> assign(
        :page_subtitle,
        gettext("AI results waiting for a person to confirm or reject them")
      )
      |> assign(:project_title, Settings.get_project_title())
      |> assign(:can_manage, false)
      |> assign(:status, "pending")
      |> assign(:kind, nil)
      |> assign(:reviews, [])
      |> assign(:limit, @page_size)
      |> assign(:total, 0)
      |> assign(:pending_count, 0)
      |> assign(:load_error, false)
      |> assign(:reload_scheduled, false)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    status = if params["status"] in @statuses, do: params["status"], else: "pending"
    kind = if is_binary(params["kind"]) and params["kind"] != "", do: params["kind"]

    {:noreply,
     socket
     |> assign(:current_path, URI.parse(uri).path)
     |> assign(:status, status)
     |> assign(:kind, kind)
     |> assign(:limit, @page_size)
     |> assign(:can_manage, Access.may_review?(socket))
     |> load()}
  end

  @doc "Recomputes the right to decide when core updates the viewer's scope."
  @spec phoenix_kit_scope_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def phoenix_kit_scope_changed(socket),
    do: assign(socket, :can_manage, Access.may_review?(socket))

  @impl true
  def handle_event("decide", %{"uuid" => uuid, "decision" => decision} = params, socket)
      when decision in ["confirmed", "rejected"] do
    case Access.review_scope(socket) do
      {:ok, scope} ->
        result = Reviews.decide(uuid, decision, scope: scope, note: params["note"])
        {:noreply, socket |> flash_result(result) |> load()}

      :error ->
        {:noreply,
         socket
         |> assign(:can_manage, false)
         |> put_flash(:error, gettext("You may not decide AI reviews"))}
    end
  end

  def handle_event("decide", _params, socket), do: {:noreply, socket}

  # The next page: the list is read again with a larger limit, so rows
  # decided or added meanwhile are neither skipped nor shown twice. The
  # limit grows from what is shown, so a review added between the list and
  # its count cannot leave the button doing nothing.
  def handle_event("load_more", _params, socket) do
    shown = length(socket.assigns.reviews)

    if shown < socket.assigns.total and shown < @max_shown do
      {:noreply, socket |> assign(:limit, min(shown + @page_size, @max_shown)) |> load()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  # A batch of reviews created at once would reload the page once per
  # review: changes are gathered for a moment and the page reloads once.
  def handle_info({event, _uuid}, socket) when event in [:review_created, :review_decided] do
    if socket.assigns.reload_scheduled do
      {:noreply, socket}
    else
      Process.send_after(self(), :reload_reviews, @reload_delay_ms)
      {:noreply, assign(socket, :reload_scheduled, true)}
    end
  end

  def handle_info(:reload_reviews, socket),
    do: {:noreply, socket |> assign(:reload_scheduled, false) |> load()}

  def handle_info(msg, socket) do
    Logger.debug("[PhoenixKitAI.Web.Reviews] unhandled message: #{MessageShape.describe(msg)}")
    {:noreply, socket}
  end

  defp flash_result(socket, {:ok, %Review{status: "confirmed"}}),
    do: put_flash(socket, :info, gettext("Review confirmed"))

  defp flash_result(socket, {:ok, %Review{}}),
    do: put_flash(socket, :info, gettext("Review rejected"))

  defp flash_result(socket, {:error, {:already_decided, _status}}),
    do: put_flash(socket, :error, gettext("This review has already been decided"))

  defp flash_result(socket, {:error, {:on_decide_failed, _reason}}),
    do:
      put_flash(
        socket,
        :error,
        gettext("The app could not apply this decision; the review is still pending")
      )

  defp flash_result(socket, {:error, :forbidden}),
    do: put_flash(socket, :error, gettext("You may not decide AI reviews"))

  defp flash_result(socket, {:error, _reason}),
    do: put_flash(socket, :error, gettext("The review could not be decided"))

  defp load(socket) do
    filters =
      [kind: socket.assigns.kind]
      |> then(fn f ->
        if socket.assigns.status == "all", do: f, else: [{:status, socket.assigns.status} | f]
      end)

    socket
    |> assign(
      :reviews,
      filters
      |> list(socket.assigns.limit, list_order(socket.assigns.status))
      # A row that moved between two chunks would otherwise show twice.
      |> Enum.uniq_by(& &1.review.uuid)
    )
    |> assign(:total, Reviews.count(filters))
    |> assign(:pending_count, Reviews.count(status: "pending"))
    |> assign(:load_error, false)
  rescue
    error ->
      Logger.warning(
        "[PhoenixKitAI.Web.Reviews] reviews not loaded: #{inspect(error.__struct__)}"
      )

      # Said on the page: an empty list alone would read as an empty queue.
      socket |> assign(:reviews, []) |> assign(:total, 0) |> assign(:load_error, true)
  end

  # `Reviews.list/1` returns at most 500 rows a call, so a longer list is
  # read in pages of that size.
  @list_chunk 500

  defp list(filters, limit, order, offset \\ 0) do
    size = min(limit - offset, @list_chunk)
    rows = filters |> Kernel.++(limit: size, offset: offset, order: order) |> Reviews.list()
    count = length(rows)
    rows = Enum.map(rows, &shown_row/1)

    if count == size and offset + size < limit,
      do: rows ++ list(filters, limit, order, offset + size),
      else: rows
  end

  # What a row shows, worked out once when it is read: the payload (which can
  # carry megabytes) and the metadata are not kept in the page's memory, only
  # the summary and the payload's cut JSON.
  defp shown_row(%Review{} = review) do
    %{
      review: %{review | payload: nil, metadata: nil},
      summary: review |> summary() |> cut_text(@summary_max),
      payload_json: payload_json(review.payload)
    }
  end

  defp cut_text(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end

  # The pending ones are a queue: the oldest first, so none waits unseen
  # behind a stream of new ones.
  defp list_order("pending"), do: :oldest_first
  defp list_order(_status), do: :newest_first

  defp status_label("pending"), do: gettext("Pending")
  defp status_label("confirmed"), do: gettext("Confirmed")
  defp status_label("rejected"), do: gettext("Rejected")
  defp status_label("all"), do: gettext("All")

  defp review_badge_class("pending"), do: "badge-warning"
  defp review_badge_class("confirmed"), do: "badge-success"
  defp review_badge_class(_), do: "badge-ghost"

  defp filter_path(status, kind) do
    query =
      URI.encode_query(Enum.reject([status: status, kind: kind], fn {_, v} -> is_nil(v) end))

    PhoenixKitAI.Routes.ai_path() <> "/reviews?" <> query
  end

  @doc false
  # The text a row shows: the kind's handler's `summary/1`, else the
  # payload's top-level fields as `key: value` lines.
  @spec summary(Review.t()) :: String.t()
  def summary(%Review{kind: kind} = review) do
    with module when not is_nil(module) <- Reviews.review_handler(kind),
         true <- function_exported?(module, :summary, 1),
         text when is_binary(text) <- safe_summary(module, review) do
      text
    else
      _ -> payload_summary(review.payload)
    end
  end

  defp safe_summary(module, review) do
    module.summary(review)
  rescue
    _ -> nil
  end

  @doc false
  # The fallback summary: one `key: value` line per top-level field, in key
  # order, a nested value as compact JSON, each cut; past the first
  # `@summary_fields` fields, a line says how many more there are.
  @spec payload_summary(term()) :: String.t()
  def payload_summary(payload)
      when is_map(payload) and not is_struct(payload) and map_size(payload) > 0 do
    fields = Enum.sort_by(payload, fn {key, _} -> key_text(key) end)
    {shown, rest} = Enum.split(fields, @summary_fields)

    lines = Enum.map(shown, fn {key, value} -> "#{key_text(key)}: #{field_text(value)}" end)

    more =
      if rest == [],
        do: [],
        else: [ngettext("…and %{count} more field", "…and %{count} more fields", length(rest))]

    Enum.join(lines ++ more, "\n")
  end

  def payload_summary(payload) when payload in [nil, %{}], do: ""
  def payload_summary(payload), do: field_text(payload)

  defp key_text(key) when is_binary(key), do: key
  defp key_text(key) when is_atom(key) or is_number(key), do: to_string(key)
  defp key_text(key), do: inspect(key)

  defp field_text(value) when is_binary(value), do: cut(value)
  defp field_text(nil), do: "—"
  defp field_text(value) when is_number(value) or is_boolean(value), do: to_string(value)

  defp field_text(value) do
    value |> JSON.encode!() |> cut()
  rescue
    _ -> cut(inspect(value))
  end

  defp cut(text) do
    if String.length(text) > @summary_value_chars,
      do: String.slice(text, 0, @summary_value_chars) <> "…",
      else: text
  end

  @doc false
  # The whole payload, indented, for the row's "Payload" disclosure; nil
  # when there is nothing to show.
  @spec payload_json(term()) :: String.t() | nil
  def payload_json(payload) when payload in [nil, %{}], do: nil

  def payload_json(payload) do
    payload |> PhoenixKitAI.Json.encode_pretty!() |> cut_payload()
  rescue
    _ ->
      payload |> inspect(pretty: true, limit: 200, printable_limit: @payload_max) |> cut_payload()
  end

  # Fifty rows a page, and a payload can carry megabytes (frames kept as data): what the
  # page shows of each is cut.
  # Counted in characters, as it is cut (bytes first: the cheap check that
  # settles most payloads).
  defp cut_payload(text) do
    if byte_size(text) > @payload_max and String.length(text) > @payload_max,
      do: String.slice(text, 0, @payload_max) <> "\n…",
      else: text
  end

  @impl true
  def render(assigns) do
    assigns = assigns |> assign(:statuses, @statuses) |> assign(:max_shown, @max_shown)

    ~H"""
    <div class="flex flex-col gap-4" id="ai-reviews">
      <div class="flex flex-wrap items-center gap-2">
        <div role="tablist" class="tabs tabs-boxed">
          <.link
            :for={status <- @statuses}
            patch={filter_path(status, @kind)}
            role="tab"
            id={"ai-reviews-filter-#{status}"}
            class={["tab", @status == status && "tab-active"]}
          >
            {status_label(status)}
            <span :if={status == "pending" and @pending_count > 0} class="badge badge-sm ml-1">
              {Number.format(@pending_count, locale: :current)}
            </span>
          </.link>
        </div>
        <span :if={@kind} class="badge badge-outline gap-1">
          {@kind}
          <.link patch={filter_path(@status, nil)} aria-label={gettext("Show every kind")}>×</.link>
        </span>
      </div>

      <p :if={not @can_manage} id="ai-reviews-read-only" class="text-sm text-base-content/70">
        {gettext("You can see the reviews; deciding them needs the permission to decide AI reviews.")}
      </p>

      <div :if={@load_error} id="ai-reviews-load-error" role="alert" class="alert alert-error">
        {gettext("The reviews could not be loaded.")}
      </div>

      <p :if={@reviews == [] and not @load_error} id="ai-reviews-empty" class="text-base-content/70">
        {gettext("No reviews here.")}
      </p>

      <div
        :for={%{review: review, summary: summary, payload_json: payload_json} <- @reviews}
        id={"ai-review-#{review.uuid}"}
        data-status={review.status}
        class="card bg-base-100 shadow-sm"
      >
        <div class="card-body gap-2 p-4">
          <div class="flex flex-wrap items-center gap-2 text-sm">
            <span class={["badge", review_badge_class(review.status)]}>{status_label(review.status)}</span>
            <.link patch={filter_path(@status, review.kind)} class="font-medium link link-hover">
              {review.kind}
            </.link>
            <span :if={review.subject_type || review.subject_id} class="text-base-content/70">
              {review.subject_type} {review.subject_id}
            </span>
            <span class="ml-auto text-base-content/60">{PhoenixKit.Utils.Date.for_viewer(review.inserted_at, @phoenix_kit_current_scope, empty: "—")}</span>
          </div>

          <p class="text-sm break-words whitespace-pre-line" data-summary>{summary}</p>

          <%!-- Its open state is the browser's: a re-render (a new review, the
               next page, a decision) would otherwise close it. --%>
          <details
            :if={payload_json}
            id={"ai-review-payload-#{review.uuid}"}
            class="text-xs"
            data-payload
            phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}
          >
            <summary class="cursor-pointer text-base-content/60">{gettext("Payload")}</summary>
            <pre class="mt-1 max-h-96 overflow-auto rounded bg-base-200 p-2 whitespace-pre-wrap break-all">{payload_json}</pre>
          </details>

          <p :if={review.status != "pending"} class="text-xs text-base-content/60">
            {gettext("Decided %{at}", at: PhoenixKit.Utils.Date.for_viewer(review.decided_at, @phoenix_kit_current_scope, empty: "—"))}
            <span :if={review.decision_note}>— {review.decision_note}</span>
          </p>

          <form
            :if={@can_manage and review.status == "pending"}
            phx-submit="decide"
            class="flex flex-wrap items-center gap-2"
            id={"ai-review-form-#{review.uuid}"}
          >
            <%!-- Enter in the note field submits a form with its first submit
                 button; a disabled one makes the browser do nothing, so a
                 decision (which cannot be changed) takes a click on its button. --%>
            <button type="submit" disabled hidden tabindex="-1" aria-hidden="true"></button>
            <input type="hidden" name="uuid" value={review.uuid} />
            <input
              type="text"
              name="note"
              maxlength="1000"
              class="input input-sm input-bordered flex-1 min-w-48"
              placeholder={gettext("Note (optional)")}
            />
            <button type="submit" name="decision" value="confirmed" class="btn btn-sm btn-success">
              {gettext("Confirm")}
            </button>
            <button type="submit" name="decision" value="rejected" class="btn btn-sm btn-ghost">
              {gettext("Reject")}
            </button>
          </form>
        </div>
      </div>

      <p
        :if={@total > length(@reviews) and length(@reviews) >= @max_shown}
        id="ai-reviews-capped"
        class="text-sm text-base-content/70"
      >
        {gettext("Showing the first %{shown} of %{total}. Decide some, or pick a kind, to see the rest.",
          shown: Number.format(length(@reviews), locale: :current),
          total: Number.format(@total, locale: :current)
        )}
      </p>

      <.load_more
        id="ai-reviews-load-more"
        loaded={length(@reviews)}
        total={min(@total, @max_shown)}
        noun_plural={gettext("reviews")}
        cursor={"reviews-#{@status}-#{@kind}-#{@limit}"}
        infinite
      />
    </div>
    """
  end
end
