defmodule PhoenixKitAI.TempFile do
  @moduledoc false
  # A temporary file for bytes that a tool or the storage layer reads from a
  # path (ffmpeg, an upload into the media library).
  #
  # The name is random, not a node-local counter: two nodes on one host (or
  # one node restarted) would otherwise pick the same name, and the removal
  # each caller does afterwards would delete the other call's live file. The
  # file is created anew (`:exclusive`, never an existing one) and readable
  # by this user only.

  @doc "A path in the system's temporary directory: `prefix`, a random part, `suffix`."
  @spec path(String.t(), String.t()) :: String.t()
  def path(prefix, suffix \\ "") do
    random = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    Path.join(System.tmp_dir!(), prefix <> random <> suffix)
  end

  @doc """
  Writes `bytes` to a new file at `path`.

  `{:error, {:storage_write, reason}}` when the file cannot be created (it
  exists: the path is another call's) or the write fails (a full disk).
  The write is `:file.write/2`, which answers `{:error, reason}` on every
  Elixir version (`IO.binwrite/2` raises on a failed write in current
  Elixir and returned the error in older ones); a file the failed write
  left behind is removed.
  """
  @spec write(String.t(), iodata()) :: :ok | {:error, {:storage_write, term()}}
  def write(path, bytes) do
    case File.open(path, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        result =
          try do
            _ = File.chmod(path, 0o600)
            :file.write(io, bytes)
          after
            File.close(io)
          end

        case result do
          :ok ->
            :ok

          {:error, reason} ->
            _ = File.rm(path)
            {:error, {:storage_write, reason}}
        end

      {:error, reason} ->
        {:error, {:storage_write, reason}}
    end
  end
end
