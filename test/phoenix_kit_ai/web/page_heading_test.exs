defmodule PhoenixKitAI.Web.PageHeadingTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAI.Web.PageHeading

  defp socket, do: %Phoenix.LiveView.Socket{}

  describe "assign_edit/2" do
    test "the tab reads \"Edit <name>\", the header the name" do
      socket = PageHeading.assign_edit(socket(), "Label reader")

      assert socket.assigns.page_title == "Edit Label reader"
      assert socket.assigns.page_heading == "Label reader"
    end

    test "a name is shown without the spaces around it" do
      socket = PageHeading.assign_edit(socket(), "  Label reader \n")

      assert socket.assigns.page_title == "Edit Label reader"
      assert socket.assigns.page_heading == "Label reader"
    end

    test "a blank or missing name is \"Untitled\" in both" do
      for name <- [nil, "", "   ", "\t\n"] do
        socket = PageHeading.assign_edit(socket(), name)

        assert socket.assigns.page_title == "Edit Untitled"
        assert socket.assigns.page_heading == "Untitled"
      end
    end

    test "both follow the page's language" do
      Gettext.put_locale(PhoenixKitAI.Gettext, "de")

      socket = PageHeading.assign_edit(socket(), nil)

      assert socket.assigns.page_title == "Ohne Titel bearbeiten"
      assert socket.assigns.page_heading == "Ohne Titel"
    after
      Gettext.put_locale(PhoenixKitAI.Gettext, "en")
    end
  end
end
