defmodule PhoenixKitAI.AutomationMediaLibraryTest do
  @moduledoc """
  The video node's frames go into a hidden library that nothing deletes on a
  schedule, so an Owner or Admin must be able to see and delete them: the
  library is listed in Media for them (`media_listing: :admins`), not managed.
  """
  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKit.Users.Roles
  alias PhoenixKitAI.AutomationMedia

  test "the library is created listed in Media for Owner/Admin, and not managed" do
    assert {:ok, library} = AutomationMedia.library()
    assert Libraries.hidden?(library)
    assert Libraries.media_listing(library) == :admins
    refute Libraries.managed?(library)
  end

  test "a library made before the listing gets it the next time it is used" do
    {:ok, old} =
      Libraries.create_system_library(
        %{"name" => "AI automation media", "slug" => AutomationMedia.library_slug()},
        hidden: true
      )

    assert Libraries.media_listing(old) == :none

    assert {:ok, library} = AutomationMedia.library()
    assert library.uuid == old.uuid
    assert Libraries.media_listing(Libraries.get_library(old.uuid)) == :admins
  end

  test "a listing chosen otherwise is left alone" do
    {:ok, old} =
      Libraries.create_system_library(
        %{"name" => "AI automation media", "slug" => AutomationMedia.library_slug()},
        hidden: true,
        media_listing: :none
      )

    assert {:ok, _} = AutomationMedia.library()
    assert Libraries.media_listing(Libraries.get_library(old.uuid)) == :none
  end

  describe "store/3" do
    test "with no Owner to file it under, nothing is stored" do
      assert Roles.users_with_role("Owner") == []
      assert {:error, :no_uploader} = AutomationMedia.store(<<1, 2>>, "a.jpg", "image/jpeg")
    end
  end
end
