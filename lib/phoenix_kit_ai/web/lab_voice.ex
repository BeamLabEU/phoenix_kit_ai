defmodule PhoenixKitAI.Web.LabVoice do
  @moduledoc """
  AI → Lab, the Voice tab: xAI's realtime voice (`PhoenixKitAI.Web.LiveVoice`,
  its own LiveView process) inside the Lab's frame. Nothing here is kept;
  the history column lists every run and chat, which open in their tabs.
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
       current_path: Lab.path(:voice)
     )
     |> Lab.mount_history(:voice)}
  end

  @doc false
  def phoenix_kit_scope_changed(socket), do: Lab.load_history(socket)

  @impl true
  def handle_event(event, params, socket), do: Lab.handle_history(event, params, socket)

  @impl true
  def handle_info({:experiment_updated, _uuid}, socket),
    do: {:noreply, Lab.schedule_reload(socket)}

  def handle_info(:reload_history, socket), do: {:noreply, Lab.reload(socket)}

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
    >
      <div class="card bg-base-100 border border-base-300" id="live-voice-panel">
        <div class="card-body p-4 gap-2">
          <h2 class="font-semibold">{gettext("Live voice (xAI)")}</h2>
          <p class="text-xs opacity-60">
            {gettext("Type and hear it spoken as it streams. Not kept in the history.")}
          </p>
          {live_render(@socket, PhoenixKitAI.Web.LiveVoice, id: "live-voice-view")}
        </div>
      </div>
    </Lab.lab>
    """
  end
end
