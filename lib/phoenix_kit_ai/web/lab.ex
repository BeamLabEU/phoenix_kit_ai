defmodule PhoenixKitAI.Web.Lab do
  @moduledoc """
  What the AI → Lab tabs share: the frame (the tab bar and the history
  column, `lab/1`), the history's state and events, who may see which item,
  and the addresses.

  Tabs: One-shot (`PhoenixKitAI.Web.Experiments`: one message to several
  models, kept as a *run*) and Conversation, in two modes: turn by turn
  (`PhoenixKitAI.Web.LabChat`: one model per chat, typed or
  voice messages, text or spoken replies) and Live
  (`PhoenixKitAI.Web.LabLive`: a live voice call with xAI's voice agent).
  Both are kept as a *chat* (a live one with `input["live"]`). The history
  lists the current tab's items; "All" lists both kinds, and an item opens
  in its own tab and mode.

  A tab's LiveView calls `mount_history/2`, routes the history events
  (`"history_search"`, `"history_all"`, `"star"`, `"history_cleanup"`) to
  `handle_history/3`,
  `:reload_history` to `reload/1`, and renders `lab/1` with its content in
  the inner block.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitAI.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]
  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]

  alias PhoenixKit.Utils.{Number, Routes}
  alias PhoenixKitAI.{Capabilities, Endpoint, Experiments, Transcription}
  alias PhoenixKitAI.Web.Access

  # ── addresses ────────────────────────────────────────────────────────

  @doc "A tab's address, or an item's in its tab."
  def path(:compose), do: Routes.path("/admin/ai/lab")
  def path(:chat), do: Routes.path("/admin/ai/lab/chat")
  def path(:live), do: Routes.path("/admin/ai/lab/live")

  def path(%{kind: "chat", input: %{"live" => true}, uuid: uuid}), do: path(:live, uuid)
  def path(%{kind: "chat", uuid: uuid}), do: path(:chat, uuid)
  def path(%{uuid: uuid}), do: path(:compose, uuid)

  def path(:compose, uuid), do: Routes.path("/admin/ai/lab/#{uuid}")
  def path(:chat, uuid), do: Routes.path("/admin/ai/lab/chat/#{uuid}")
  def path(:live, uuid), do: Routes.path("/admin/ai/lab/live/#{uuid}")

  # ── money ────────────────────────────────────────────────────────────

  @smallest_cost Decimal.new("0.00001")

  @doc """
  A cost as the Lab shows it, in the page's language: up to five decimals,
  trailing zeros dropped. An answer can cost a fraction of a hundred-thousandth
  of a dollar, which reads "< $0.00001", not "$0".
  """
  @spec money(Decimal.t()) :: String.t()
  def money(%Decimal{} = dollars) do
    if Decimal.gt?(dollars, 0) and Decimal.eq?(Decimal.round(dollars, 5), 0),
      do: "< " <> usd(@smallest_cost),
      else: usd(dollars)
  end

  defp usd(dollars),
    do: Number.format_money(dollars, "USD", decimals: 0, max_decimals: 5, locale: :current)

  # ── who sees what ────────────────────────────────────────────────────

  @doc """
  Whose items the history lists: everyone's (`nil`) for an Owner and for
  `ai.view_usage` (who sees every request's content anyway), otherwise
  one's own.
  """
  def history_user(socket) do
    if Access.can?(socket, "ai.view_usage"),
      do: nil,
      else: PhoenixKitWeb.Actor.uuid(socket) || :nobody
  end

  def may_see?(socket, exp) do
    case history_user(socket) do
      nil -> true
      user -> exp.user_uuid == user
    end
  end

  @doc """
  Whether the person may change or delete `exp`: their own item, or any item
  for someone who may manage AI (an Owner, or a holder of `ai.manage`).
  Seeing everyone's history (`ai.view_usage`) is a right to read it, not to
  delete, rename, star or continue other people's runs and chats.
  """
  def may_change?(socket, exp) do
    actor = PhoenixKitWeb.Actor.uuid(socket)
    # Another person's item: the right to manage AI as it is now, in the
    # page's scope and the session's (`Access.may_manage?/1`), so a right
    # taken away while the page is open stops the next write, not only once
    # the scope-change notice arrives. Each Lab page keeps its session
    # reference (`Access.assign_session/2` in its mount).
    (actor != nil and exp.user_uuid == actor) or Access.may_manage?(socket)
  end

  @doc "The item by uuid when the person may see it, else nil."
  def visible(socket, uuid) do
    with %{} = exp <- Experiments.get(uuid),
         true <- may_see?(socket, exp),
         do: exp,
         else: (_ -> nil)
  end

  # ── history ──────────────────────────────────────────────────────────

  @doc "The history's assigns for a tab (`:compose` or `:chat`)."
  def mount_history(socket, tab) do
    socket
    |> Phoenix.Component.assign(
      lab_tab: tab,
      history_q: "",
      history_starred: false,
      history_all: false,
      history_timer: nil
    )
    |> load_history()
  end

  def load_history(socket) do
    a = socket.assigns

    kind =
      cond do
        a.history_all -> nil
        a.lab_tab == :chat -> "chat"
        true -> "compose"
      end

    Phoenix.Component.assign(socket,
      history:
        Experiments.list(
          user: history_user(socket),
          kind: kind,
          q: a.history_q,
          starred: a.history_starred,
          limit: 60
        )
    )
  end

  @doc "The history's events; `{:noreply, socket}`."
  def handle_history("history_search", params, socket) do
    q = if is_binary(params["q"]), do: String.slice(params["q"], 0, 200), else: ""

    {:noreply,
     socket
     |> Phoenix.Component.assign(history_q: q, history_starred: params["starred"] == "true")
     |> load_history()}
  end

  def handle_history("history_all", _params, socket) do
    {:noreply,
     socket
     |> Phoenix.Component.assign(history_all: !socket.assigns.history_all)
     |> load_history()}
  end

  def handle_history("star", %{"uuid" => uuid}, socket) when is_binary(uuid) do
    with %{} = exp <- visible(socket, uuid), true <- may_change?(socket, exp) do
      Experiments.update_meta(exp, %{"starred" => !exp.starred})
    end

    {:noreply, load_history(socket)}
  end

  @cleanup_days [30, 90, 365]

  # "Clean up": the person's own items not touched for the days picked,
  # starred ones kept; clicked, never by itself.
  def handle_history("history_cleanup", %{"days" => days} = params, socket) do
    with user when is_binary(user) <- PhoenixKitWeb.Actor.uuid(socket),
         days when days in @cleanup_days <- parse_days(days),
         {:ok, %{deleted: n, trashed: t}} <-
           Experiments.delete_older(user, days, files: params["files"] == "true") do
      {:noreply,
       socket
       |> Phoenix.LiveView.put_flash(:info, cleanup_text(n, t, days))
       |> load_history()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_history(_event, _params, socket), do: {:noreply, socket}

  defp parse_days(days) when is_binary(days) do
    case Integer.parse(days) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_days(_days), do: nil

  defp cleanup_text(0, _trashed, days),
    do:
      gettext(
        "Nothing of yours older than %{days} days was left to delete (starred items are kept).",
        days: days
      )

  defp cleanup_text(n, trashed, days) do
    ngettext(
      "Deleted 1 item older than %{days} days.",
      "Deleted %{count} items older than %{days} days.",
      n,
      days: days
    ) <> files_text(trashed)
  end

  @doc """
  Deletes an item from its page's Delete menu (`delete_menu/1`): with its
  files when `params["files"]` is `"true"`. `{:ok, socket}` with a notice
  of the files trashed, or `:error` when it could not be deleted.
  """
  def delete_item(socket, exp, params) do
    files? = is_map(params) and params["files"] == "true"

    case Experiments.delete(exp, files: files?) do
      :ok ->
        {:ok, socket}

      {:ok, trashed} ->
        {:ok,
         Phoenix.LiveView.put_flash(socket, :info, gettext("Deleted.") <> files_text(trashed))}

      _error ->
        :error
    end
  end

  defp files_text(0), do: ""

  defp files_text(n),
    do:
      " " <>
        ngettext(
          "1 file moved to the trash in Storage.",
          "%{count} files moved to the trash in Storage.",
          n
        )

  @doc """
  An item changed somewhere: the history is read again, at most every
  0.8 s (`:reload_history` comes back to the LiveView, which calls
  `reload/1`).
  """
  def schedule_reload(socket) do
    if socket.assigns[:history_timer],
      do: socket,
      else:
        Phoenix.Component.assign(socket,
          history_timer: Process.send_after(self(), :reload_history, 800)
        )
  end

  def reload(socket),
    do: socket |> Phoenix.Component.assign(history_timer: nil) |> load_history()

  # ── the frame ────────────────────────────────────────────────────────

  @doc """
  The Lab's frame: the tab bar across the page, the history on the left
  and the tab's content (the inner block) on the right.
  """
  attr(:tab, :atom, required: true)
  attr(:history, :list, required: true)
  attr(:history_q, :string, required: true)
  attr(:history_starred, :boolean, required: true)
  attr(:history_all, :boolean, required: true)
  attr(:current_uuid, :string, default: nil)
  attr(:viewer, :any, default: nil, doc: "The scope: whose time zone the history's times are in.")
  slot(:inner_block, required: true)

  def lab(assigns) do
    ~H"""
    <div class="px-4 py-4 space-y-4">
      <div role="tablist" id="ai-lab-tabs" class="tabs tabs-box w-full bg-base-200">
        <.link
          :for={{key, label, icon} <- tabs()}
          navigate={path(key)}
          role="tab"
          class={["tab gap-2", key == @tab && "tab-active"]}
          aria-selected={to_string(key == @tab)}
        >
          <.icon name={icon} class="w-4 h-4" /> {label}
        </.link>
      </div>

      <div class="grid gap-4 xl:grid-cols-[280px_minmax(0,1fr)]">
        <aside class="card bg-base-100 border border-base-300 xl:h-[calc(100vh-11rem)] xl:sticky xl:top-20 overflow-hidden flex flex-col">
          <div class="p-3 border-b border-base-300 space-y-2">
            <button type="button" class="btn btn-sm btn-primary w-full" phx-click="new">
              <.icon name="hero-plus" class="w-4 h-4" />
              {new_label(@tab)}
            </button>
            <form
              id="lab-history-search"
              phx-change="history_search"
              phx-submit="history_search"
              class="space-y-1"
            >
              <input
                type="search"
                name="q"
                value={@history_q}
                placeholder={gettext("Search titles, notes and messages")}
                class="input input-sm input-bordered w-full"
                phx-debounce="300"
              />
              <div class="flex items-center gap-3">
                <label class="label cursor-pointer justify-start gap-2 py-0">
                  <input type="checkbox" name="starred" value="true" checked={@history_starred} class="checkbox checkbox-xs" />
                  <span class="label-text text-xs">{gettext("Starred only")}</span>
                </label>
                <button
                  type="button"
                  phx-click="history_all"
                  class={["btn btn-xs ml-auto", if(@history_all, do: "btn-active", else: "btn-ghost")]}
                  aria-pressed={to_string(@history_all)}
                  id="lab-history-all"
                >
                  {gettext("All")}
                </button>
              </div>
            </form>
          </div>
          <ul class="overflow-y-auto flex-1 p-2 space-y-1" id="lab-history">
            <li :if={@history == []} class="text-sm opacity-60 p-2">{gettext("Nothing kept yet.")}</li>
            <li :for={e <- @history} id={"lab-item-" <> e.uuid}>
              <div class={[
                "rounded-lg px-2 py-1.5 hover:bg-base-200 flex gap-2 items-start",
                @current_uuid == e.uuid && "bg-base-200"
              ]}>
                <.link navigate={path(e)} class="flex-1 min-w-0">
                  <span class="flex items-center gap-1 text-sm">
                    <.icon
                      name={kind_icon(e)}
                      class="w-3.5 h-3.5 shrink-0 opacity-50"
                    />
                    <span class={["truncate", !e.label && "opacity-80"]}>{title(e)}</span>
                  </span>
                  <span class="block text-xs opacity-60 truncate" title={item_line(e)}>
                    {item_line(e)} · {PhoenixKit.Utils.Date.for_viewer(e.inserted_at, @viewer, as: :short, empty: "—")}
                    <span :if={e.parent_uuid}> · {gettext("rerun")}</span>
                  </span>
                </.link>
                <button
                  type="button"
                  class="btn btn-ghost btn-xs btn-square"
                  phx-click="star"
                  phx-value-uuid={e.uuid}
                  aria-label={if e.starred, do: gettext("Unstar"), else: gettext("Star")}
                >
                  <.icon
                    name={if e.starred, do: "hero-star-solid", else: "hero-star"}
                    class={if e.starred, do: "w-4 h-4 text-warning", else: "w-4 h-4"}
                  />
                </button>
              </div>
            </li>
          </ul>
          <details id="lab-cleanup" class="border-t border-base-300 px-3 py-2 text-xs">
            <summary class="cursor-pointer opacity-70">{gettext("Clean up")}</summary>
            <form id="lab-cleanup-form" phx-submit="history_cleanup" class="space-y-2 pt-2">
              <p class="opacity-70">
                {gettext("Deletes your own runs and chats older than the days below; starred ones are kept. Nothing is deleted by itself.")}
              </p>
              <label class="select select-xs w-full">
                <select name="days" aria-label={gettext("Older than")}>
                  <option value="30">{gettext("Older than 30 days")}</option>
                  <option value="90" selected>{gettext("Older than 90 days")}</option>
                  <option value="365">{gettext("Older than a year")}</option>
                </select>
              </label>
              <label class="label cursor-pointer justify-start gap-2 py-0">
                <input type="checkbox" name="files" value="true" class="checkbox checkbox-xs" />
                <span class="label-text text-xs">{gettext("Their files too (to the trash in Storage)")}</span>
              </label>
              <button type="submit" class="btn btn-xs btn-outline btn-error w-full"
                data-confirm={gettext("Delete your unstarred runs and chats older than the age picked?")}>
                {gettext("Delete old items")}
              </button>
            </form>
          </details>
        </aside>

        <div class="space-y-4 min-w-0">
          {render_slot(@inner_block)}
        </div>
      </div>
    </div>
    """
  end

  @doc """
  An item's Delete menu: delete it and keep its files in the AI Lab
  library, or delete it with the files only it used (they go to the trash
  in Storage). Sends `"delete"`, with `files: "true"` for the second, and
  `uuid` when given.
  """
  attr(:id, :string, required: true)
  attr(:uuid, :string, default: nil)
  attr(:chat, :boolean, default: false)
  attr(:label, :boolean, default: false, doc: "show the word Delete beside the icon")

  def delete_menu(assigns) do
    ~H"""
    <div class="dropdown dropdown-end" id={@id}>
      <div tabindex="0" role="button" class="btn btn-ghost btn-xs text-error" aria-label={gettext("Delete")} title={gettext("Delete")}>
        <.icon name="hero-trash" class="w-4 h-4" /><span :if={@label}>{gettext("Delete")}</span>
      </div>
      <ul tabindex="0" class="dropdown-content menu z-20 mt-1 w-64 rounded-box bg-base-100 border border-base-300 shadow p-1 text-sm">
        <li>
          <button type="button" phx-click="delete" phx-value-uuid={@uuid} id={@id <> "-keep"}
            data-confirm={
              if @chat,
                do: gettext("Delete this chat? Its files stay in the AI Lab library."),
                else: gettext("Delete this run and its answers? Its files stay in the AI Lab library.")
            }>
            {gettext("Delete, keep its files")}
          </button>
        </li>
        <li>
          <button type="button" phx-click="delete" phx-value-uuid={@uuid} phx-value-files="true" id={@id <> "-files"}
            data-confirm={
              if @chat,
                do: gettext("Delete this chat, and move the files only it used to the trash in Storage?"),
                else: gettext("Delete this run and its answers, and move the files only it used to the trash in Storage?")
            }>
            {gettext("Delete with its files")}
          </button>
        </li>
      </ul>
    </div>
    """
  end

  defp new_label(:chat), do: gettext("New chat")
  defp new_label(_tab), do: gettext("New run")

  defp kind_icon(%{kind: "chat", input: %{"live" => true}}), do: "hero-phone"
  defp kind_icon(%{kind: "chat"}), do: "hero-chat-bubble-left-right"
  defp kind_icon(_item), do: "hero-squares-2x2"

  defp tabs do
    [
      {:compose, gettext("One-shot"), "hero-squares-2x2"},
      {:chat, gettext("Conversation"), "hero-chat-bubble-left-right"}
    ]
  end

  @doc """
  The Conversation tab's two modes: turn by turn (several models, typed or
  voice messages) and Live (a live voice call).
  """
  attr(:live, :boolean, default: false)

  def conversation_modes(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-3 mb-3" id="lab-conversation-modes">
      <div class="join" role="group" aria-label={gettext("Conversation mode")}>
        <.link
          navigate={path(:chat)}
          class={["btn btn-sm join-item gap-1", if(@live, do: "btn-outline", else: "btn-primary")]}
          aria-current={if(!@live, do: "page")}
        >
          <.icon name="hero-chat-bubble-left-right" class="w-4 h-4" /> {gettext("Turn by turn")}
        </.link>
        <.link
          navigate={path(:live)}
          class={["btn btn-sm join-item gap-1", if(@live, do: "btn-primary", else: "btn-outline")]}
          aria-current={if(@live, do: "page")}
        >
          <.icon name="hero-phone" class="w-4 h-4" /> {gettext("Live")}
        </.link>
      </div>
      <span class="text-xs opacity-70">
        {if @live,
          do: gettext("Talk and hear the answer as it is spoken; interrupt any time. One model (xAI's voice agent)."),
          else: gettext("Type or record a message; the switches under the conversation say what each reply is made of.")}
      </span>
    </div>
    """
  end

  @doc "An item's title: its label, else the start of what was asked."
  def title(%{label: label}) when is_binary(label) and label != "", do: label

  def title(%{kind: "chat", input: input}) do
    case input["turns"] do
      [%{"text" => text} | _] when is_binary(text) and text != "" -> String.slice(text, 0, 70)
      _ -> if(input["live"], do: gettext("(live call)"), else: gettext("(new chat)"))
    end
  end

  def title(%{input: input}) do
    case to_string(input["message"]) |> String.slice(0, 70) do
      "" -> gettext("(files only)")
      text -> text
    end
  end

  defp item_line(%{kind: "chat", input: %{"live" => true}} = e),
    do:
      gettext("Live call") <>
        " · " <> ngettext("%{count} message", "%{count} messages", length(e.input["turns"] || []))

  defp item_line(%{kind: "chat"} = e) do
    turns = length(e.input["turns"] || [])

    models =
      case e.results do
        [one] -> one.model || ""
        many -> ngettext("%{count} model", "%{count} models", length(many))
      end

    ngettext("%{count} message", "%{count} messages", turns) <> " · " <> models
  end

  defp item_line(e), do: ngettext("%{count} model", "%{count} models", length(e.results))

  # ── model pickers ────────────────────────────────────────────────────

  @doc """
  The models the capability cache knows for an endpoint's connection, as
  `{id, label}` sorted by name; the label has the prices per 1M tokens
  where the catalogue gives them. `[]` before the first catalogue read.
  """
  def model_choices(%Endpoint{} = endpoint) do
    endpoint
    |> Capabilities.resolved_base_url()
    |> Capabilities.catalogue()
    |> Enum.map(fn {id, caps} -> {id, choice_label(id, caps)} end)
    |> Enum.sort_by(fn {id, label} -> {String.downcase(label), id} end)
  end

  def model_choices(_endpoint), do: []

  @doc "The speaking models among an endpoint's (openai/gpt-audio, …)."
  def speaking_choices(endpoint),
    do: Enum.filter(model_choices(endpoint), fn {id, _} -> Experiments.speaking_model?(id) end)

  @doc "The models of an endpoint's connection that make pictures."
  def picture_choices(%Endpoint{} = endpoint) do
    drawing =
      endpoint
      |> Capabilities.resolved_base_url()
      |> Capabilities.catalogue()
      |> Enum.filter(fn {_id, caps} -> Map.get(caps, :image_output) == :yes end)
      |> MapSet.new(fn {id, _} -> id end)

    Enum.filter(model_choices(endpoint), fn {id, _} -> id in drawing end)
  end

  def picture_choices(_endpoint), do: []

  @doc """
  The models of an endpoint's connection that can write speech down: the
  ones whose catalogue says they hear audio, and speech-to-text models
  (`Experiments.hears/2`).
  """
  def hearing_choices(%Endpoint{} = endpoint) do
    hearing =
      endpoint
      |> Capabilities.resolved_base_url()
      |> Capabilities.catalogue()
      |> Enum.filter(fn {id, caps} ->
        case Map.get(caps, :audio_input, :unknown) do
          :unknown -> Transcription.transport(endpoint, model: id) == :transcriptions
          hears -> hears == :yes
        end
      end)
      |> MapSet.new(fn {id, _} -> id end)

    Enum.filter(model_choices(endpoint), fn {id, _} -> id in hearing end)
  end

  def hearing_choices(_endpoint), do: []

  defp choice_label(id, %Capabilities{name: name} = caps) do
    base = if is_binary(name) and name != "", do: name, else: id

    case {caps.prompt_price, caps.completion_price} do
      {p, c} when is_number(p) and is_number(c) -> "#{base} · $#{per_m(p)} / $#{per_m(c)}"
      _ -> base
    end
  end

  defp choice_label(id, _caps), do: id

  defp per_m(price), do: :erlang.float_to_binary(price * 1_000_000 * 1.0, [:compact, decimals: 2])

  @doc """
  The voices of OpenAI's speaking models (what OpenRouter's gpt-audio
  takes). No provider lists them over an API, so they are named here.
  """
  def openai_voices,
    do: ~w(alloy ash ballad coral echo fable nova onyx sage shimmer verse marin cedar)

  attr(:endpoints, :list, required: true)
  attr(:connections, :list, default: [])

  attr(:rev, :integer,
    default: 0,
    doc: "Bumped when the catalogue changed, to draw the lists again."
  )

  attr(:hearing, :boolean,
    default: false,
    doc: "List only the models that can write speech down (a transcript)."
  )

  @doc "One list of models per endpoint and per connection, for the pickers' `list=`."
  def model_lists(assigns) do
    ~H"""
    <datalist :for={e <- redraw(@endpoints, @rev)} id={"lab-models-" <> e.uuid} data-rev={@rev}>
      <option :for={{id, label} <- choices(e, @hearing)} value={id}>{label}</option>
    </datalist>
    <datalist :for={c <- redraw(@connections, @rev)} id={"lab-models-c-" <> c.uuid} data-rev={@rev}>
      <option :for={{id, label} <- choices(Experiments.connection_endpoint(c.uuid, nil), @hearing)} value={id}>{label}</option>
    </datalist>
    """
  end

  defp choices(endpoint, true), do: hearing_choices(endpoint)
  defp choices(endpoint, _all), do: model_choices(endpoint)

  # The lists depend on the catalogue too: naming `rev` makes a refresh
  # redraw them (change tracking sees only the assigns an expression names).
  defp redraw(list, _rev), do: list

  @doc """
  A picker's value for a target: `"c:<uuid>"` for a model straight from a
  connection, else the endpoint's uuid.
  """
  def source_value(%{"connection_uuid" => uuid}) when is_binary(uuid) and uuid != "",
    do: "c:" <> uuid

  def source_value(%{"endpoint_uuid" => uuid}) when is_binary(uuid), do: uuid
  def source_value(_target), do: ""

  @doc """
  A target from a picker row (`source` and `model`; `endpoint_uuid` still
  read). With the row's `previous` target, a changed endpoint or connection
  starts with an empty model: the old model belongs to the old choice.
  """
  def target_from(row, previous \\ nil)

  def target_from(row, previous) when is_map(row) do
    model = String.trim(text(row["model"]))

    model =
      if is_map(previous) and source_value(previous) not in ["", source_of(row)],
        do: "",
        else: model

    case text(row["source"] || row["endpoint_uuid"]) do
      "c:" <> uuid -> %{"connection_uuid" => uuid, "model" => model}
      "e:" <> uuid -> %{"endpoint_uuid" => uuid, "model" => model}
      uuid -> %{"endpoint_uuid" => uuid, "model" => model}
    end
  end

  defp source_of(row), do: text(row["source"] || row["endpoint_uuid"])

  @doc "Whether a target names something to ask (a connection needs a model too)."
  def target_set?(%{"connection_uuid" => uuid, "model" => m}),
    do: uuid not in [nil, ""] and m not in [nil, ""]

  def target_set?(%{"endpoint_uuid" => uuid}), do: uuid not in [nil, ""]
  def target_set?(_target), do: false

  @doc """
  Keeps the model lists current: follows the capability cache's refreshes
  (`{:capabilities_refreshed, _}`; the page bumps `catalogue_rev`), and asks
  for one when a connection's catalogue is thin — after a restart the cache
  holds only the endpoints' own models until the next refresh (6 hours).
  """
  def watch_catalogue(connections) do
    PhoenixKitAI.Capabilities.subscribe()

    thin? =
      Enum.any?(connections, fn c ->
        case Experiments.connection_endpoint(c.uuid, nil) do
          nil -> false
          e -> length(e |> Capabilities.resolved_base_url() |> Capabilities.catalogue()) < 10
        end
      end)

    if thin?, do: PhoenixKitAI.Capabilities.refresh_after_change()
    :ok
  end

  @doc "The AI connections a model can be picked from directly."
  def connections, do: Experiments.connections()

  defp text(v) when is_binary(v), do: v
  defp text(_v), do: ""

  attr(:name, :string, required: true, doc: "The field's name prefix, e.g. t[0].")
  attr(:target, :map, required: true)
  attr(:endpoints, :list, required: true)
  attr(:connections, :list, default: [])
  attr(:disabled, :boolean, default: false)

  attr(:hearing, :boolean,
    default: false,
    doc: "Offer only the endpoints whose model can write speech down (a transcript)."
  )

  @doc """
  One model of a run or chat: the endpoint first (its own model is the
  default), then optionally another model on the same connection, picked
  from its catalogue or typed. For a transcript (`hearing`), the endpoints
  whose model is known not to hear are left out (the row's own stays).
  """
  def model_row(assigns) do
    conn_uuid = assigns.target["connection_uuid"]

    assigns =
      assign(assigns,
        value: source_value(assigns.target),
        connection?: conn_uuid not in [nil, ""],
        list:
          if(conn_uuid in [nil, ""],
            do:
              assigns.target["endpoint_uuid"] && "lab-models-" <> assigns.target["endpoint_uuid"],
            else: "lab-models-c-" <> conn_uuid
          ),
        # An endpoint's model is its own (an older run may name another).
        shown:
          (assigns.target["model"] not in [nil, ""] && assigns.target["model"]) ||
            Enum.find_value(
              assigns.endpoints,
              &(&1.uuid == assigns.target["endpoint_uuid"] && &1.model)
            ) || ""
      )

    ~H"""
    <div class="flex flex-wrap gap-2 items-center flex-1 min-w-0">
      <.source_select name={@name <> "[source]"} value={@value} endpoints={row_endpoints(@endpoints, @hearing, @value)} connections={@connections}
        disabled={@disabled} class="select select-sm w-56" />
      <.model_input
        :if={@connection?}
        id={"lab-model-" <> String.replace(@name, ~r/[^a-z0-9]+/i, "-")}
        name={@name <> "[model]"}
        value={@target["model"]}
        list={@list}
        warn={@target["model"] in [nil, ""]}
        placeholder={gettext("Pick or type a model")}
        label={gettext("Model")}
        disabled={@disabled}
        class="flex-1 min-w-48"
      />
      <%!-- an endpoint's model is its own; an older run's other model is kept --%>
      <input :if={!@connection?} type="hidden" name={@name <> "[model]"} value={@target["model"]} />
      <span :if={!@connection?} class="flex-1 min-w-48 font-mono text-xs opacity-70 truncate px-1" title={@shown}>
        {@shown}
      </span>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:list, :string, default: nil, doc: "The id of the <datalist> of models.")
  attr(:placeholder, :string, default: nil)
  attr(:label, :string, required: true)
  attr(:warn, :boolean, default: false)
  attr(:disabled, :boolean, default: false)
  attr(:size, :string, default: "sm", values: ~w(xs sm))
  attr(:debounce, :string, default: "400")
  attr(:class, :string, default: nil)
  attr(:rest, :global)

  @doc """
  A model box: a dropdown of the endpoint's or connection's models
  (`PhoenixKitAIModelCombo`, reading the `<datalist>` named by `list`) that
  also takes any typed id.
  """
  def model_input(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="PhoenixKitAIModelCombo"
      data-options-from={@list}
      data-empty-text={gettext("No model list for this choice yet: type a model")}
      data-none-text={gettext("No match: the text is used as typed")}
      class={["relative", @class]}
    >
      <input
        type="text"
        name={@name}
        value={@value}
        class={[
          "input input-bordered w-full font-mono text-xs pr-7",
          @size == "xs" && "input-xs",
          @size == "sm" && "input-sm",
          @warn && "input-warning"
        ]}
        placeholder={@placeholder}
        aria-label={@label}
        autocomplete="off"
        disabled={@disabled}
        phx-debounce={@debounce}
        {@rest}
      />
      <button
        type="button"
        data-combo-toggle
        tabindex="-1"
        class="absolute right-1 top-1/2 -translate-y-1/2 btn btn-ghost btn-xs btn-square min-h-0 h-5 w-5"
        aria-label={gettext("Show the models")}
        disabled={@disabled}
      >
        <.icon name="hero-chevron-down" class="w-3.5 h-3.5" />
      </button>
      <ul
        id={@id <> "-list"}
        data-combo-list
        phx-update="ignore"
        class="hidden absolute left-0 top-full mt-1 z-50 w-full min-w-72 max-h-72 overflow-y-auto flex-nowrap menu menu-sm bg-base-100 rounded-box shadow-lg border border-base-300"
      >
      </ul>
    </div>
    """
  end

  attr(:name, :string, required: true)
  attr(:value, :string, required: true)
  attr(:endpoints, :list, required: true)
  attr(:connections, :list, default: [])
  attr(:disabled, :boolean, default: false)
  attr(:class, :string, default: "select select-sm")
  attr(:blank, :string, default: nil, doc: "A first choice with no value, when given.")
  attr(:rest, :global)

  @doc """
  Where a model is asked: one of the endpoints, or any model straight from
  an AI connection (`"c:<uuid>"`), for trying one before making an endpoint.
  """
  def source_select(assigns) do
    assigns =
      assign(assigns,
        groups: key_groups(assigns.endpoints, assigns.connections),
        # A choice that is no longer listed (deleted, switched off) stays the
        # select's value: without it the browser shows the first option, and the
        # form's next event would move the conversation there.
        gone?: assigns.value not in [nil, ""] and not listed?(assigns)
      )

    ~H"""
    <span class={@class}>
    <select name={@name} disabled={@disabled} aria-label={gettext("Endpoint or connection")} {@rest}>
      <option :if={@blank} value="" selected={@value == ""}>{@blank}</option>
      <option :if={@gone?} value={@value} selected>{gettext("No longer available")}</option>
      <optgroup :for={g <- @groups} label={g.label}>
        <option :for={e <- g.endpoints} value={e.uuid} selected={e.uuid == @value}>{e.name}</option>
        <option :if={g.connection} value={"c:" <> g.connection.uuid} selected={"c:" <> g.connection.uuid == @value}>
          {gettext("Any model, no endpoint (%{key})", key: g.connection.name)}
        </option>
      </optgroup>
    </select>
    </span>
    """
  end

  defp listed?(%{value: "c:" <> uuid} = a), do: Enum.any?(a.connections, &(&1.uuid == uuid))
  defp listed?(%{value: uuid} = a), do: Enum.any?(a.endpoints, &(&1.uuid == uuid))

  # The choices grouped by the key (connection) they call with: a key's
  # endpoints, then "any model" on it; endpoints whose key is not a
  # listed connection (an older endpoint keeping its own key) come last.
  defp key_groups(endpoints, connections) do
    by_key =
      Enum.map(connections, fn c ->
        %{
          label: gettext("Key: %{key}", key: c.name),
          connection: c,
          endpoints: Enum.filter(endpoints, &(&1.integration_uuid == c.uuid))
        }
      end)

    known = MapSet.new(connections, & &1.uuid)

    case Enum.reject(endpoints, &MapSet.member?(known, &1.integration_uuid)) do
      [] -> by_key
      rest -> by_key ++ [%{label: gettext("Other endpoints"), connection: nil, endpoints: rest}]
    end
  end

  attr(:img, :map, required: true, doc: "A kept picture: its name and, when known, size.")
  attr(:src, :string, required: true)
  attr(:href, :string, default: nil)
  attr(:max, :integer, default: 256, doc: "The tallest it is shown, in pixels.")

  @doc """
  A picture of an answer, its place held at its own shape before it loads
  (a skeleton until then): no jump when it arrives. A picture saved without
  its size is held as a square.
  """
  def picture(assigns) do
    {w, h} = fit(assigns.img, assigns.max)
    assigns = assign(assigns, w: w, h: h)

    ~H"""
    <button
      type="button"
      class="block max-w-full cursor-zoom-in"
      phx-click="lightbox"
      phx-value-src={@href || @src}
      phx-value-name={@img["name"] || ""}
      aria-label={gettext("Enlarge %{name}", name: @img["name"] || gettext("picture"))}
    >
      <img
        src={@src}
        width={@w}
        height={@h}
        alt={@img["name"] || ""}
        class="skeleton block max-w-full h-auto rounded-box object-contain border border-base-300"
      />
    </button>
    """
  end

  attr(:lightbox, :map, default: nil, doc: "%{src, name} of the picture shown, or nil.")

  @doc """
  A picture enlarged over the page (`picture/1`'s click): Escape, the
  backdrop or × closes it; it can be opened alone or downloaded. The page
  handles `"lightbox"` / `"lightbox_close"` with `lightbox_event/3`.
  """
  def lightbox(assigns) do
    ~H"""
    <.modal
      :if={@lightbox}
      id="lab-lightbox"
      show
      on_close="lightbox_close"
      max_width="full"
      max_height="90vh"
      class="w-auto p-3 bg-base-100"
    >
        <div class="flex items-center gap-2 mb-2">
          <p id="lab-lightbox-title" class="flex-1 truncate text-sm font-medium">{@lightbox.name}</p>
          <a href={@lightbox.src} target="_blank" rel="noopener" class="btn btn-ghost btn-sm gap-1">
            <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" /> {gettext("Open alone")}
          </a>
          <a href={@lightbox.src} download={@lightbox.name} class="btn btn-ghost btn-sm gap-1">
            <.icon name="hero-arrow-down-tray" class="w-4 h-4" /> {gettext("Download")}
          </a>
          <button type="button" class="btn btn-ghost btn-sm btn-square" phx-click="lightbox_close" aria-label={gettext("Close")}>
            <.icon name="hero-x-mark" class="w-5 h-5" />
          </button>
        </div>
        <img src={@lightbox.src} alt={@lightbox.name} class="block max-h-[82vh] max-w-full mx-auto rounded-box object-contain" />
    </.modal>
    """
  end

  @doc """
  The lightbox's events for a page: `{:ok, socket}` when the event was one
  of them. Only an address of this site or https is shown.
  """
  def lightbox_event("lightbox", %{"src" => src} = params, socket) when is_binary(src) do
    if (String.starts_with?(src, "/") and not String.starts_with?(src, "//")) or
         String.starts_with?(src, "https://") do
      name =
        if is_binary(params["name"]) and params["name"] != "",
          do: params["name"],
          else: gettext("Picture")

      {:ok, Phoenix.Component.assign(socket, lightbox: %{src: src, name: name})}
    else
      {:ok, socket}
    end
  end

  def lightbox_event("lightbox_close", _params, socket),
    do: {:ok, Phoenix.Component.assign(socket, lightbox: nil)}

  # A "lightbox" event without a usable `src` (a crafted one) opens nothing;
  # any other event is not the lightbox's.
  def lightbox_event("lightbox", _params, socket), do: {:ok, socket}
  def lightbox_event(_event, _params, _socket), do: :other

  # Shown at most `max` tall and 1.5 × `max` wide, never larger than it is.
  defp fit(%{"width" => w, "height" => h}, max)
       when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    scale = Enum.min([max / h, max * 1.5 / w, 1.0])
    {round(w * scale), round(h * scale)}
  end

  defp fit(_img, max), do: {max, max}

  attr(:outputs, :list, required: true, doc: "What is coming: text, image, audio.")

  @doc "Where an answer will be, shaped like it, while the model works."
  def answer_skeleton(assigns) do
    ~H"""
    <div class="space-y-2 w-64 max-w-full" role="status">
      <span class="sr-only">{gettext("Answering…")}</span>
      <div :if={"image" in @outputs} class="skeleton w-full aspect-square"></div>
      <div :if={"audio" in @outputs} class="skeleton h-10 w-full"></div>
      <div :if={"text" in @outputs or @outputs == []} class="space-y-1.5">
        <div class="skeleton h-3 w-full"></div>
        <div class="skeleton h-3 w-11/12"></div>
        <div class="skeleton h-3 w-3/5"></div>
      </div>
    </div>
    """
  end

  attr(:title, :string, required: true)
  slot(:actions)

  @doc """
  The models section's head: its title, a new endpoint (the form in a new
  tab; the page's list refreshes when it is saved), the Endpoints tab, the
  page's own actions, and the two columns' names.
  """
  def models_head(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <span class="text-sm font-medium flex-1">{@title}</span>
      <a href={PhoenixKitAI.Routes.ai_path() <> "/endpoints/new"} target="_blank" rel="noopener" class="btn btn-xs btn-ghost">
        <.icon name="hero-plus-circle" class="w-3.5 h-3.5" /> {gettext("New endpoint")}
      </a>
      <.link navigate={PhoenixKitAI.Routes.ai_path() <> "/endpoints"} class="btn btn-xs btn-ghost">
        <.icon name="hero-cog-6-tooth" class="w-3.5 h-3.5" /> {gettext("Endpoints")}
      </.link>
      {render_slot(@actions)}
    </div>
    <div class="flex gap-2 text-xs opacity-60 px-1">
      <span class="w-56">{gettext("Endpoint or connection")}</span>
      <span class="flex-1">{gettext("Model")}</span>
    </div>
    """
  end

  @doc "The enabled endpoints, for a page that lists them (after one is saved)."
  def enabled_endpoints do
    {endpoints, _} = PhoenixKitAI.list_endpoints(enabled: true, page: 1, page_size: 100)
    endpoints
  end

  @doc "Those of the endpoints that can answer: a speech-only provider's only read aloud."
  def answering_endpoints(endpoints),
    do: Enum.reject(endpoints, &PhoenixKitAI.Endpoint.speech_only?(&1.provider))

  # For a transcript: the endpoints whose model may hear, and the row's own.
  defp row_endpoints(endpoints, true, value),
    do:
      Enum.filter(
        answering_endpoints(endpoints),
        &(&1.uuid == value or Experiments.hears(&1, nil) != :no)
      )

  defp row_endpoints(endpoints, _all, _value), do: answering_endpoints(endpoints)

  defp speech_only?(%{provider: provider}), do: PhoenixKitAI.Endpoint.speech_only?(provider)
  defp speech_only?(_endpoint), do: false

  defp voice_picked(%{form: form}) do
    case form["voice_source"] do
      source when is_binary(source) and source != "" -> Experiments.source_endpoint(source, nil)
      _ -> nil
    end
  end

  @doc "What is wrong with an upload, in words."
  def upload_error(:too_large), do: gettext("The file is too large: 100 MB at most.")
  def upload_error(:too_many_files), do: gettext("Too many files at once: 10 at most.")
  def upload_error(_other), do: gettext("The file could not be uploaded.")

  attr(:prefix, :string, required: true, doc: "The form's name prefix: f or s.")
  attr(:form, :map, required: true)

  attr(:endpoint, :any,
    required: true,
    doc: "The answering model's endpoint (the default reader's)."
  )

  attr(:endpoints, :list, default: [], doc: "Endpoints that may read instead.")
  attr(:connections, :list, default: [], doc: "Connections whose speaking models may read.")
  attr(:model_label, :string, required: true)

  @doc "The speaking model and voice of spoken answers, as lists to pick from."
  def speech_fields(assigns) do
    assigns =
      assign(assigns,
        speakers: speaking_choices(voice_picked(assigns) || assigns.endpoint),
        picked: voice_picked(assigns),
        # The voices of a speech-only provider are its own: its endpoint's
        # default voice reads.
        own_voice?: speech_only?(voice_picked(assigns)),
        voices: openai_voices()
      )

    ~H"""
    <div class="grid gap-2 sm:grid-cols-3">
      <label :if={@endpoints != [] or @connections != []} class="flex flex-col gap-1">
        <span class="text-xs">{gettext("Read by")}</span>
        <.source_select name={@prefix <> "[voice_source]"} value={@form["voice_source"] || ""} endpoints={@endpoints}
          connections={@connections} blank={gettext("The answering model's endpoint")} class="select select-sm w-full" />
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-xs">{@model_label}</span>
        <span class="select select-sm w-full font-mono text-xs">
        <select name={@prefix <> "[voice_model]"}>
          <option value="" selected={@form["voice_model"] in [nil, ""]}>
            {if @picked && @picked.model, do: gettext("Its own model: %{model}", model: @picked.model), else: "openai/gpt-audio-mini (" <> gettext("default") <> ")"}
          </option>
          <option
            :for={{id, label} <- @speakers}
            :if={id != "openai/gpt-audio-mini"}
            value={id}
            selected={@form["voice_model"] == id}
          >
            {label}
          </option>
          <option
            :if={@form["voice_model"] not in [nil, ""] and not Enum.any?(@speakers, fn {id, _} -> id == @form["voice_model"] end)}
            value={@form["voice_model"]}
            selected
          >
            {@form["voice_model"]}
          </option>
        </select>
        </span>
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-xs">{gettext("Voice")}</span>
        <span class="select select-sm w-full">
        <select name={@prefix <> "[voice]"}>
          <option value="" selected={@own_voice? or @form["voice"] in [nil, ""]}>
            {if @own_voice?, do: gettext("The endpoint's default voice"), else: gettext("Default (alloy)")}
          </option>
          <option :for={v <- @voices} :if={!@own_voice?} value={v} selected={@form["voice"] == v}>{String.capitalize(v)}</option>
        </select>
        </span>
      </label>
    </div>
    """
  end
end
