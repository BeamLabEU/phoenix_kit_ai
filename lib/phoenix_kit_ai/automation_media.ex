defmodule PhoenixKitAI.AutomationMedia do
  @moduledoc """
  Where the Automation nodes keep media they make (a video's frames and
  soundtrack, `ai.video_frames`): a hidden system library of core's Storage,
  "AI automation media" (slug `phoenix-kit-ai-automation`), so an item
  carries file uuids instead of the bytes. Every later step copies the
  item into its rows; a few uuids cost nothing there, inline frames cost
  megabytes per step.

  The library is hidden: its files are private and the nodes read them back
  by uuid (`Storage.retrieve_file/1`). Files are owned by the site's first
  Owner (by uuid, so the same one every time and identical bytes are stored
  once). Nothing deletes them on a schedule: identical bytes come back as the
  file stored the first time, however long ago, so an age says nothing about
  whether a run still needs it, and the run's records point at the uuids.
  Instead the library is listed in Media for an Owner or Admin
  (`media_listing: :admins`, not managed), who sees what it holds and deletes
  what is no longer wanted through Media, as with any file (a deleted file whose
  bytes are stored again comes back out of the trash). A library made
  before it was listed is listed the next time it is used.

  The app env `:automation_media` names another module with `store/3`
  (tests use a stand-in, where no bucket is configured).
  """

  require Logger

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKit.Users.Roles
  alias PhoenixKit.Utils.FileHash
  alias PhoenixKitAI.TempFile

  @slug "phoenix-kit-ai-automation"

  @doc "The library's slug."
  def library_slug, do: @slug

  @doc """
  Stores `bytes` as a file named `name` and answers `{:ok, file_uuid}`.
  Errors: `{:error, :no_uploader}` (the site has no Owner yet), or
  `{:error, {:storage_write, reason}}` (no bucket configured, a quota,
  storage down) — the step may succeed later.
  """
  @spec store(binary(), String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def store(bytes, name, content_type) when is_binary(bytes) do
    impl = Application.get_env(:phoenix_kit_ai, :automation_media, __MODULE__)

    if impl == __MODULE__,
      do: store_here(bytes, name, content_type),
      else: impl.store(bytes, name, content_type)
  end

  defp store_here(bytes, name, content_type) do
    with {:ok, uploader} <- uploader(),
         {:ok, library} <- library() do
      # A random name, created exclusively and readable by this user only:
      # two nodes on one host must not share (or delete) each other's file.
      # The video node's prefix, so its sweep removes a file left behind by
      # a step killed mid-upload.
      path = TempFile.path("pk_ai_video_media_")

      with :ok <- write_temp(path, bytes) do
        try do
          put_file(path, name, content_type, uploader, library)
        after
          File.rm(path)
        end
      end
    end
  rescue
    # The exception's module only: its message can carry row values or a path.
    e ->
      Logger.warning("[PhoenixKitAI] automation media not stored: #{inspect(e.__struct__)}")
      {:error, {:storage_write, e.__struct__}}
  end

  # A failed write does not raise, so `store_here/3`'s rescue never sees it:
  # it is logged here and answered in the documented shape.
  defp write_temp(path, bytes) do
    with {:error, {:storage_write, reason}} = error <- TempFile.write(path, bytes) do
      Logger.warning("[PhoenixKitAI] automation media not stored: #{inspect(reason)}")
      error
    end
  end

  defp put_file(path, name, content_type, uploader, library) do
    ext = name |> Path.extname() |> String.trim_leading(".")

    result =
      Storage.store_file_in_buckets(
        path,
        Storage.determine_file_type(content_type, name),
        uploader,
        FileHash.sha256!(path),
        if(ext == "", do: "bin", else: ext),
        name,
        library_uuid: library.uuid,
        mime_type: content_type
      )

    case result do
      {:ok, file} -> {:ok, file.uuid}
      # Bytes stored before come back as the same row, also when someone
      # deleted it in Media: out of the trash, or its purge would take the
      # file from under the item that now carries its uuid.
      {:ok, file, _how} -> {:ok, Storage.revive_duplicate(file).uuid}
      {:error, reason} -> {:error, {:storage_write, error_tag(reason)}}
    end
  end

  # A tag, never a changeset or a message (they can carry values).
  defp error_tag(reason) when is_atom(reason), do: reason
  defp error_tag(%{__struct__: module}), do: module
  defp error_tag({tag, _}) when is_atom(tag), do: tag
  defp error_tag(_reason), do: :failed

  @doc "The library, created the first time it is needed, listed in Media for Owner/Admin."
  def library do
    case Libraries.get_hidden_library_by_slug(@slug) do
      nil ->
        case Libraries.create_system_library(
               %{"name" => "AI automation media", "slug" => @slug},
               hidden: true,
               media_listing: :admins
             ) do
          {:ok, library} -> {:ok, library}
          # Created by a concurrent step meanwhile.
          {:error, _} -> lookup_again()
        end

      library ->
        {:ok, listed(library)}
    end
  end

  # A library made before it was listed in Media gets the listing once; a
  # choice already made (any `media_listing` setting) is left alone.
  defp listed(%{settings: settings} = library) do
    if Map.has_key?(settings, "media_listing") do
      library
    else
      case Libraries.update_system_library_listing(library, media_listing: :admins) do
        {:ok, updated} -> updated
        _ -> library
      end
    end
  end

  defp lookup_again do
    case Libraries.get_hidden_library_by_slug(@slug) do
      nil -> {:error, {:storage_write, :library_unavailable}}
      library -> {:ok, library}
    end
  end

  # The same Owner every time (the smallest uuid), so identical bytes are
  # one file: Storage keeps one row per uploader and library.
  defp uploader do
    case Roles.users_with_role("Owner") do
      [_ | _] = owners -> {:ok, owners |> Enum.map(& &1.uuid) |> Enum.min()}
      _ -> {:error, :no_uploader}
    end
  end
end
