defmodule PhoenixKitAI.Web.Components.PlaygroundTabs do
  @moduledoc """
  The Playground's sub-tabs: the composer (`PhoenixKitAI.Web.Experiments`:
  any media, several models, the history) and the tools that are not one
  question and one answer (`PhoenixKitAI.Web.Playground`: images, speech to
  text, realtime voice).
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitAI.Gettext

  alias PhoenixKit.Utils.Routes

  @doc "The tab bar; `current` is `:compose`, `:images`, `:speech` or `:voice`."
  attr(:current, :atom, required: true)

  def playground_tabs(assigns) do
    assigns = assign(assigns, :tabs, tabs())

    ~H"""
    <div role="tablist" class="tabs tabs-box w-fit" id="ai-playground-tabs">
      <.link
        :for={{key, label, icon, path} <- @tabs}
        navigate={path}
        role="tab"
        class={["tab gap-1", key == @current && "tab-active"]}
        aria-selected={to_string(key == @current)}
      >
        <PhoenixKitWeb.Components.Core.Icon.icon name={icon} class="w-4 h-4" />
        {label}
      </.link>
    </div>
    """
  end

  defp tabs do
    [
      {:compose, gettext("Compose"), "hero-chat-bubble-left-right", path("")},
      {:images, gettext("Images"), "hero-photo", path("/images")},
      {:speech, gettext("Speech to text"), "hero-microphone", path("/speech")},
      {:voice, gettext("Realtime voice"), "hero-speaker-wave", path("/voice")}
    ]
  end

  defp path(rest), do: Routes.path("/admin/ai/playground" <> rest)
end
