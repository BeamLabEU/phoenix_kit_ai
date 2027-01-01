defmodule PhoenixKitAI.Web.LabLive do
  @moduledoc """
  AI → Lab, Conversation tab, Live: a live voice call with xAI's voice agent
  (`PhoenixKitAI.Web.LiveTalk`, its own LiveView process) inside the Lab's
  frame, in the same chat card as turn by turn. Each call is kept as a
  conversation (`input["live"]`) with the words and the audio of both sides;
  reopened from the history it shows them, and Start begins a new call.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Web.{Lab, MessageShape}

  @impl true
  def mount(_params, session, socket) do
    # The session the page runs in, for `Lab.may_change?/2` to check a
    # manager's right again on every write (`Access.may_manage?/1`).
    socket = PhoenixKitAI.Web.Access.assign_session(socket, session)

    if connected?(socket), do: Experiments.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: gettext("Lab"),
       page_section: gettext("AI"),
       page_section_path: PhoenixKitAI.Routes.ai_path(),
       page_crumbs: [],
       current_path: Lab.path(:live),
       item: nil,
       may_change: true,
       own_item: nil,
       panel_id: "live-talk-new"
     )
     |> Lab.mount_history(:chat)}
  end

  @impl true
  def handle_params(%{"uuid" => uuid}, _url, socket) do
    case Lab.visible(socket, uuid) do
      %{kind: "chat", input: %{"live" => true}} = item ->
        {:noreply,
         socket
         |> assign(item: item, may_change: Lab.may_change?(socket, item))
         |> panel_for(uuid)}

      %{} = other ->
        {:noreply, push_navigate(socket, to: Lab.path(other))}

      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("That conversation no longer exists."))
         |> push_patch(to: Lab.path(:live))}
    end
  end

  def handle_params(_params, _url, socket),
    do: {:noreply, socket |> assign(item: nil) |> panel_for(nil)}

  # The call panel is mounted again (a new id) only for another item: the
  # item the running call created keeps the panel, and its connection.
  defp panel_for(%{assigns: %{own_item: uuid}} = socket, uuid) when is_binary(uuid), do: socket

  defp panel_for(socket, uuid),
    do: assign(socket, own_item: nil, panel_id: "live-talk-" <> (uuid || "new"))

  # The panel read its right to change the call at mount: a lost (or
  # gained) right mounts it again, under another id.
  defp recheck_change(socket, item) do
    may = Lab.may_change?(socket, item)

    if may == socket.assigns.may_change,
      do: socket,
      else:
        assign(socket,
          may_change: may,
          own_item: nil,
          panel_id: "live-talk-#{item.uuid}-#{if may, do: "rw", else: "ro"}"
        )
  end

  @doc false
  # Like the chat page: recompute the gate and drop what is no longer allowed
  # — the open conversation (its words and audio) stays rendered otherwise,
  # and the panel keeps writing to it.
  def phoenix_kit_scope_changed(socket) do
    socket = Lab.load_history(socket)

    case socket.assigns.item do
      %{} = item ->
        if Lab.may_see?(socket, item),
          do: recheck_change(socket, item),
          else: socket |> assign(item: nil) |> panel_for(nil) |> push_patch(to: Lab.path(:live))

      _ ->
        socket
    end
  end

  @impl true
  def handle_event("new", _params, socket),
    do: {:noreply, push_navigate(socket, to: Lab.path(:live))}

  # Leaves by navigation, so a call still running on it ends (and is billed).
  def handle_event("delete", params, socket) do
    with %{} = item <- socket.assigns.item,
         true <- Lab.may_change?(socket, item),
         {:ok, socket} <- Lab.delete_item(socket, item, params) do
      {:noreply, push_navigate(socket, to: Lab.path(:live))}
    else
      _ -> {:noreply, socket}
    end
  end

  # The clean-up can delete the conversation open here; its panel would go
  # on writing to it.
  def handle_event("history_cleanup" = event, params, socket) do
    {:noreply, socket} = Lab.handle_history(event, params, socket)

    if socket.assigns.item && Experiments.get(socket.assigns.item.uuid) == nil,
      do: {:noreply, push_navigate(socket, to: Lab.path(:live))},
      else: {:noreply, socket}
  end

  def handle_event(event, params, socket), do: Lab.handle_history(event, params, socket)

  @impl true
  def handle_info({:experiment_updated, _uuid}, socket),
    do: {:noreply, Lab.schedule_reload(socket)}

  def handle_info(:reload_history, socket), do: {:noreply, Lab.reload(socket)}

  # The call was kept as a new conversation: the address follows it, as a
  # patch, so the call panel and its connection stay.
  def handle_info({:live_item, uuid}, socket) when is_binary(uuid) do
    {:noreply,
     socket
     |> assign(item: Lab.visible(socket, uuid), own_item: uuid)
     |> push_patch(to: Lab.path(:live, uuid))}
  end

  def handle_info(msg, socket) do
    Logger.debug("[PhoenixKitAI.Web.LabLive] unexpected message: #{MessageShape.describe(msg)}")
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Lab.lab
      viewer={@phoenix_kit_current_scope}
      tab={:chat}
      history={@history}
      history_q={@history_q}
      history_starred={@history_starred}
      history_all={@history_all}
      current_uuid={@item && @item.uuid}
    >
      <Lab.conversation_modes live={true} />
      <div :if={@item} class="flex justify-end">
        <Lab.delete_menu id="lab-live-delete" chat label />
      </div>
      <div id="live-call-panel">
        {live_render(@socket, PhoenixKitAI.Web.LiveTalk,
          id: @panel_id,
          session:
            PhoenixKitWeb.CSP.nested_session(%{
              "item_uuid" => @item && @item.uuid,
              "user_uuid" => PhoenixKitWeb.Actor.uuid(@phoenix_kit_current_scope),
              # The panel is a process of its own, which starts with no locale.
              "core_locale" => Gettext.get_locale(PhoenixKitWeb.Gettext),
              "locale" => Gettext.get_locale(PhoenixKitAI.Gettext),
              # Seeing a call is not continuing or renaming it (`Lab.may_change?/2`).
              "may_change" => @may_change
            })
        )}
      </div>
    </Lab.lab>
    """
  end
end
