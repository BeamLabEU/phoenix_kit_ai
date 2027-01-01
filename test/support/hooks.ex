defmodule PhoenixKitAI.Test.Hooks do
  @moduledoc """
  `on_mount` hooks used by the LiveView test endpoint.

  Production runs LiveViews inside `live_session :phoenix_kit_admin`,
  which is configured by core `phoenix_kit` to populate
  `socket.assigns[:phoenix_kit_current_scope]` and
  `socket.assigns[:phoenix_kit_current_user]` from the host app's
  authentication. Our test endpoint doesn't load core's hooks, so this
  module resolves real fixture sessions through core's token loader.
  Display-only tests can supply a fake scope instead.

  Tests set scope via `LiveCase.put_test_scope/2` (which calls
  `Plug.Test.init_test_session/2`); real user scopes are represented by
  a session token so the cookie does not carry a complete user struct.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Phoenix.LiveView
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope

  @doc """
  `on_mount` callback. Resolves `"user_token"`, or reads a fake scope, and
  assigns `:phoenix_kit_current_scope` / `:phoenix_kit_current_user`
  onto the socket. No-op when session has no scope (LiveView mounts
  with the same nil-scope state production sees for logged-out users).
  """
  def on_mount(:assign_scope, params, session, socket) do
    put_locale(params)

    scope =
      case Map.get(session, "user_token") do
        token when is_binary(token) ->
          token
          |> Auth.get_user_by_session_token()
          |> Scope.for_user()

        _ ->
          Map.get(session, "phoenix_kit_test_scope")
      end

    socket = attach_page_heading_reset(socket)

    case scope do
      nil ->
        {:cont, socket}

      %{user: user} = scope ->
        socket =
          socket
          |> assign(:phoenix_kit_current_scope, scope)
          |> assign(:phoenix_kit_current_user, user)

        {:cont, socket}
    end
  end

  # Core sets the language of the address in the page's process, and only there
  # (`PhoenixKitWeb.Users.Auth.put_gettext_locale/2`): a nested view starts without it.
  defp put_locale(%{"locale" => locale}) do
    Gettext.put_locale(PhoenixKitWeb.Gettext, locale)
    Gettext.put_locale(locale)
  end

  defp put_locale(_params), do: :ok

  # Core's admin `on_mount` clears `page_heading` and `page_heading_path` on
  # every `handle_params` after the first, before the page's own runs, so a
  # heading set for one live action never sticks to another. Mirrored here,
  # as `Test.Layouts` mirrors core's header: a page that does not put its
  # heading back on a patch loses it in a test as it does in production.
  defp attach_page_heading_reset(socket) do
    socket
    |> LiveView.put_private(:page_heading_reset, :first)
    |> LiveView.attach_hook(:page_heading_reset, :handle_params, &reset_page_heading/3)
  end

  defp reset_page_heading(_params, _uri, socket) do
    case socket.private[:page_heading_reset] do
      :first -> {:cont, LiveView.put_private(socket, :page_heading_reset, :seen)}
      _seen -> {:cont, socket |> assign(:page_heading, nil) |> assign(:page_heading_path, nil)}
    end
  end
end
