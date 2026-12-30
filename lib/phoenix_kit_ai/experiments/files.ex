defmodule PhoenixKitAI.Experiments.Files do
  @moduledoc """
  Where the Lab's media lives: the "AI Lab" storage library, so a run can
  be repeated next week with the very bytes it used. (It was named "AI
  Playground" before the Lab; `library/0` renames it once, keeping its slug.)

  An upload is stored there; a file picked from another library is copied in
  (`Storage.link_copy/3`, else a full copy), so editing or deleting the
  original does not change the experiment. An attachment is the map
  `%{"file_uuid", "name", "content_type", "kind", "bytes"}`.
  """

  require Logger

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.FileHash
  alias PhoenixKitAI.Parts

  @slug "ai-playground"
  @name "AI Lab"
  @old_name "AI Playground"

  def library_slug, do: @slug

  @doc """
  The library, created the first time it is needed. One made before the
  Lab, still named "AI Playground", is renamed "AI Lab" (the slug stays);
  if that name is taken, it keeps the old one.
  """
  def library do
    case Libraries.get_system_library_by_slug(@slug) do
      nil ->
        case Libraries.create_system_library(%{"name" => @name, "slug" => @slug}) do
          {:ok, lib} -> {:ok, lib}
          error -> lookup_again(error)
        end

      %{name: @old_name} = lib ->
        {:ok, rename(lib)}

      lib ->
        {:ok, lib}
    end
  rescue
    # The exception's module only — its message can carry row values.
    e -> {:error, {:storage, e.__struct__}}
  end

  @doc """
  Moves a file of this library to the trash in Storage (restorable there):
  `:ok`, or `{:error, reason}`. A file of another library is never touched
  (`{:error, :other_library}`).
  """
  def trash(file_uuid) when is_binary(file_uuid) do
    with {:ok, lib} <- library(),
         %Storage.File{} = file <- Storage.get_file(file_uuid) || {:error, :not_found},
         true <- file.library_uuid == lib.uuid || {:error, :other_library},
         {:ok, _} <- Storage.trash_file(file) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, {:storage, e.__struct__}}
  end

  def trash(_file_uuid), do: {:error, :not_found}

  @doc """
  Takes attachments about to be used out of the trash. A composer still
  holds the files of an item just deleted with them; sent again, they would
  go with the trash's purge. Files of other libraries are left alone.
  """
  def revive(attachments) when is_list(attachments) do
    uuids =
      for %{"file_uuid" => uuid} <- attachments, {:ok, uuid} <- [cast_uuid(uuid)], do: uuid

    with [_ | _] = trashed <-
           uuids |> Storage.get_files() |> Enum.filter(&(&1.status == "trashed")),
         %{uuid: lib} <- Libraries.get_system_library_by_slug(@slug) do
      for %{library_uuid: ^lib} = file <- trashed, do: Storage.revive_duplicate(file)
    end

    :ok
  rescue
    e ->
      Logger.warning("[PhoenixKitAI.Experiments.Files] reviving failed: #{inspect(e.__struct__)}")
      :ok
  end

  def revive(_attachments), do: :ok

  defp rename(lib) do
    case Libraries.rename_library(lib, @name) do
      {:ok, renamed} -> renamed
      _error -> lib
    end
  end

  defp lookup_again(error) do
    case Libraries.get_system_library_by_slug(@slug) do
      nil -> error
      lib -> {:ok, lib}
    end
  end

  @doc "Stores an uploaded file (a path on disk) in the library."
  def store_upload(path, name, content_type, user_uuid) do
    with {:ok, lib} <- library() do
      ext = name |> Path.extname() |> String.trim_leading(".")
      ext = if ext == "", do: nil, else: ext

      result =
        Storage.store_file_in_buckets(
          path,
          Storage.determine_file_type(content_type, name),
          user_uuid,
          FileHash.sha256!(path),
          ext || "bin",
          name,
          library_uuid: lib.uuid,
          mime_type: content_type
        )

      case result do
        {:ok, file} -> {:ok, attachment(file)}
        # A duplicate someone deleted in Media comes out of the trash, or its
        # purge would take the file from under this experiment.
        {:ok, file, _how} -> {:ok, attachment(Storage.revive_duplicate(file))}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Stores bytes a model made (an image answer) in the library, so the
  experiment's answer stays viewable after the run.
  """
  def store_bytes(bytes, name, content_type, user_uuid) when is_binary(bytes) do
    path = PhoenixKitAI.TempFile.path("pk-ai-answer-")

    # Only a file this call created is removed: when the write refused, the
    # path is not ours.
    with :ok <- PhoenixKitAI.TempFile.write(path, bytes) do
      try do
        store_upload(path, name, content_type, user_uuid)
      after
        File.rm(path)
      end
    end
  end

  @doc """
  Copies a file of any library into the Lab's, for keeps, when
  `scope` may read it (`Libraries.can?/3`). A file already in the
  Lab's library is used as it is.
  """
  def copy_in(file_uuid, %Scope{} = scope) do
    user_uuid = Scope.user_uuid(scope)

    with {:ok, file_uuid} <- cast_uuid(file_uuid),
         {:ok, lib} <- library(),
         %Storage.File{} = file <- Storage.get_file(file_uuid) || {:error, :file_not_found},
         true <- Libraries.can?(scope, file, :read) || {:error, :forbidden} do
      if Map.get(file, :library_uuid) == lib.uuid,
        do: {:ok, attachment(file)},
        else: copy_file(file, user_uuid, lib)
    end
  end

  defp cast_uuid(v) when is_binary(v) do
    case Ecto.UUID.cast(v) do
      {:ok, u} -> {:ok, u}
      :error -> {:error, :file_not_found}
    end
  end

  defp cast_uuid(_), do: {:error, :file_not_found}

  defp copy_file(file, user_uuid, lib) do
    case safe_link_copy(file, user_uuid, lib.uuid) do
      {:ok, copy} -> {:ok, attachment(copy)}
      {:error, :storage_unavailable} = error -> error
      {:error, _} -> full_copy(file, user_uuid)
    end
  end

  defp safe_link_copy(file, user_uuid, library_uuid) do
    Storage.link_copy(file, user_uuid, library_uuid: library_uuid, managed: :owner)
  rescue
    e -> {:error, {:link_copy, Exception.message(e)}}
  end

  defp full_copy(file, user_uuid) do
    with {:ok, path, file} <- Storage.retrieve_file(file.uuid) do
      try do
        store_upload(path, file.original_file_name || "file", file.mime_type, user_uuid)
      after
        File.rm(path)
      end
    end
  end

  @doc "The bytes of an attachment: `{:ok, bytes, content_type}`."
  def read(%{"file_uuid" => uuid} = attachment) do
    case Storage.retrieve_file(uuid) do
      {:ok, path, file} ->
        try do
          {:ok, File.read!(path), attachment["content_type"] || file.mime_type}
        after
          File.rm(path)
        end

      {:error, reason} ->
        {:error, {:file_unavailable, attachment["name"], reason}}
    end
  end

  @doc "An attachment map for a stored file."
  def attachment(file) do
    content_type = file.mime_type || "application/octet-stream"

    %{
      "file_uuid" => file.uuid,
      "name" => file.original_file_name,
      "content_type" => content_type,
      "kind" => Atom.to_string(Parts.kind(content_type)),
      "bytes" => file.size
    }
  end
end
