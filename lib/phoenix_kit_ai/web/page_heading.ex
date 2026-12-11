defmodule PhoenixKitAI.Web.PageHeading do
  @moduledoc """
  The titles of an edit page: the browser tab reads "Edit <name>"
  (`page_title`), the admin header shows the name alone (`page_heading`).

  The same rules as core's `PhoenixKitWeb.PageHeading.assign_edit/3`, which is
  newer than this module's core floor: until the floor has it, the keys are
  assigned here. On a core that does not know `page_heading` the header shows
  `page_title`, "Edit <name>".

  Core's admin `on_mount` clears `page_heading` on every `handle_params/3`
  after the first, before the page's own runs, so a page calls `assign_edit/2`
  where the record is loaded and again on a patch that keeps the record.
  """

  use Gettext, backend: PhoenixKitAI.Gettext

  import Phoenix.Component, only: [assign: 2]

  @doc """
  Assigns `page_title` ("Edit <name>") and `page_heading` (the name).

  A blank or `nil` name becomes "Untitled" in both, so the tab never reads
  "Edit " with nothing after it.
  """
  @spec assign_edit(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def assign_edit(socket, name) do
    name = display_name(name)

    assign(socket, page_title: gettext("Edit %{name}", name: name), page_heading: name)
  end

  @doc """
  The name as shown: trimmed, and "Untitled" when nothing is left.
  """
  @spec display_name(String.t() | nil) :: String.t()
  def display_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> gettext("Untitled")
      trimmed -> trimmed
    end
  end

  def display_name(_name), do: gettext("Untitled")
end
