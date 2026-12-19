defmodule PhoenixKitAI.Web.Lab do
  @moduledoc """
  What the AI → Lab tabs share: the frame (the tab bar and the history
  column, `lab/1`), the history's state and events, who may see which item,
  and the addresses.

  Tabs: One-shot (`PhoenixKitAI.Web.Experiments`: one message to several
  models, kept as a *run*) and Conversation, in two modes: turn by turn
  (`PhoenixKitAI.Web.LabChat`: one to four models side by side, typed or
  voice messages, text or spoken replies) and Live
  (`PhoenixKitAI.Web.LabLive`: a live voice call with xAI's voice agent).
  Both are kept as a *chat* (a live one with `input["live"]`). The history
  lists the current tab's items; "All" lists both kinds, and an item opens
  in its own tab and mode.

  A tab's LiveView calls `mount_history/2`, routes the history events
  (`"history_search"`, `"history_all"`, `"star"`) to `handle_history/3`,
  `:reload_history` to `reload/1`, and renders `lab/1` with its content in
  the inner block.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitAI.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAI.Experiments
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
    with %{} = exp <- visible(socket, uuid) do
      Experiments.update_meta(exp, %{"starred" => !exp.starred})
    end

    {:noreply, load_history(socket)}
  end

  def handle_history(_event, _params, socket), do: {:noreply, socket}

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
                  <span class="block text-xs opacity-60">
                    {item_line(e)} · {Calendar.strftime(e.inserted_at, "%d.%m %H:%M")}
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
        </aside>

        <div class="space-y-4 min-w-0">
          {render_slot(@inner_block)}
        </div>
      </div>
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
          else: gettext("Type or record a message; one to four models answer side by side, in text or aloud.")}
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

  defp item_line(%{kind: "chat"} = e) do
    turns = length(e.input["turns"] || [])

    ngettext("%{count} message", "%{count} messages", turns) <>
      " · " <> ngettext("%{count} model", "%{count} models", length(e.results))
  end

  defp item_line(%{kind: "chat", input: %{"live" => true}} = e),
    do:
      gettext("Live call") <>
        " · " <> ngettext("%{count} message", "%{count} messages", length(e.input["turns"] || []))

  defp item_line(e), do: ngettext("%{count} model", "%{count} models", length(e.results))
end
