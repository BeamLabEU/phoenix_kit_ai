defmodule PhoenixKitAI.Web.LabVoice do
  @moduledoc """
  AI → Lab, the Voice tab: xAI's realtime voice (`PhoenixKitAI.Web.LiveVoice`,
  its own LiveView process) inside the Lab's frame. Each session is kept as
  a *voice* item (the lines spoken, the voice, the endpoint); reopened from
  the history, its lines can be spoken again and new ones are added to it.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Web.{Lab, MessageShape}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Experiments.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: gettext("Lab"),
       page_section: gettext("AI"),
       page_section_path: PhoenixKitAI.Routes.ai_path(),
       page_crumbs: [],
       current_path: Lab.path(:voice),
       item: nil
     )
     |> Lab.mount_history(:voice)}
  end

  @impl true
  def handle_params(%{"uuid" => uuid}, _url, socket) do
    case Lab.visible(socket, uuid) do
      %{kind: "voice"} = item ->
        {:noreply, assign(socket, item: item)}

      %{} = other ->
        {:noreply, push_navigate(socket, to: Lab.path(other))}

      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("That voice session no longer exists."))
         |> push_patch(to: Lab.path(:voice))}
    end
  end

  def handle_params(_params, _url, socket), do: {:noreply, socket}

  @doc false
  def phoenix_kit_scope_changed(socket), do: Lab.load_history(socket)

  @impl true
  def handle_event("new", _params, socket),
    do: {:noreply, push_navigate(socket, to: Lab.path(:voice))}

  def handle_event(event, params, socket), do: Lab.handle_history(event, params, socket)

  @impl true
  def handle_info({:experiment_updated, _uuid}, socket),
    do: {:noreply, Lab.schedule_reload(socket)}

  def handle_info(:reload_history, socket), do: {:noreply, Lab.reload(socket)}

  # The panel kept its first line as a new item: the address follows it
  # (a patch, so the panel and its connection stay).
  def handle_info({:voice_item, uuid}, socket) when is_binary(uuid) do
    if socket.assigns.item,
      do: {:noreply, socket},
      else:
        {:noreply,
         socket
         |> assign(item: Lab.visible(socket, uuid))
         |> push_patch(to: Lab.path(:voice, uuid))}
  end

  def handle_info(msg, socket) do
    Logger.debug("[PhoenixKitAI.Web.LabVoice] unexpected message: #{MessageShape.describe(msg)}")
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Lab.lab
      tab={:voice}
      history={@history}
      history_q={@history_q}
      history_starred={@history_starred}
      history_all={@history_all}
      current_uuid={@item && @item.uuid}
    >
      <div class="card bg-base-100 border border-base-300" id="live-voice-panel">
        <div class="card-body p-4 gap-2">
          <h2 class="font-semibold">{gettext("Live voice (xAI)")}</h2>
          <p class="text-xs opacity-60">
            {gettext("Type and hear it spoken as it streams. What you type is kept in the history; the audio is not.")}
          </p>
          {live_render(@socket, PhoenixKitAI.Web.LiveVoice,
            id: "live-voice-view",
            session:
              PhoenixKitWeb.CSP.nested_session(%{
                "item_uuid" => @item && @item.uuid,
                "user_uuid" => PhoenixKitWeb.Actor.uuid(@socket)
              })
          )}
        </div>
      </div>
    </Lab.lab>
    """
  end
end
