defmodule PhoenixKitAI.AutomationMediaLibraryTest do
  @moduledoc """
  The video node's frames go into a hidden library that nothing deletes on a
  schedule, so an Owner or Admin must be able to see and delete them: the
  library is listed in Media for them (`media_listing: :admins`), not managed.
  """
  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKit.Test.Fixtures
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

    test "bytes whose file was deleted in Media come back out of the trash" do
      dir = Path.join(System.tmp_dir!(), "pk_ai_bucket_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      # Core seeds one bucket, at `priv/media`: moved to a temporary directory
      # (the sandbox undoes it), or the test would write into the repository.
      for bucket <- Storage.list_buckets(),
          do: {:ok, _} = Storage.update_bucket(bucket, %{endpoint: dir})

      # The first registered user is the site's Owner.
      user = Fixtures.user_fixture()
      assert Enum.map(Roles.users_with_role("Owner"), & &1.uuid) == [user.uuid]

      bytes = "frame #{System.unique_integer()}"
      assert {:ok, uuid} = AutomationMedia.store(bytes, "a.jpg", "image/jpeg")
      assert {:ok, %{status: "trashed"}} = Storage.trash_file(uuid)

      assert {:ok, ^uuid} = AutomationMedia.store(bytes, "a.jpg", "image/jpeg")
      assert %{status: "active", trashed_at: nil} = Storage.get_file(uuid)
    end
  end
end
