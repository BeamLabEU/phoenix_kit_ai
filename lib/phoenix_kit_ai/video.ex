defmodule PhoenixKitAI.Video do
  @moduledoc """
  Frames and the soundtrack of a video, with `ffmpeg` (and `ffprobe`) from
  the host's PATH, for the vision and speech verbs: models that do not take
  video see N evenly spaced frames, and the sound goes to `transcribe/3`.

  This never runs on its own: a caller asks (the Automation node
  `ai.video_frames`, or a host's code). Nothing is stored; the frames come
  back as JPEG data URLs, the sound as an MP3 data URL.

      {:ok, %{frames: [data_url, ...], audio: data_url | nil, duration: seconds}} =
        PhoenixKitAI.Video.split(bytes, frames: 8, width: 640)

  Options: `frames:` (1..32, default 8), `width:` (frame width in pixels,
  default 640, height kept in proportion), `audio:` (default `true`; a video
  without sound gives `nil`; sound that could not be taken is
  `{:error, {:audio_failed, reason}}`), `total_timeout:` (ms the frames may
  take together, default 270 000), `audio_timeout:` (default 120 000).

  Only real containers are opened (MP4/MOV, Matroska/WebM, AVI, MPEG-TS,
  FLV, Ogg and a few audio ones): a playlist is refused, and ffmpeg reads
  local files only (`-protocol_whitelist file`), so the bytes cannot make
  it fetch anything.
  """

  alias PhoenixKitAI.Json

  @doc "Whether ffmpeg and ffprobe are on the PATH."
  def available?, do: ffmpeg() != nil and ffprobe() != nil

  # Containers ffmpeg may open. Anything else (an HLS, DASH or concat
  # playlist above all, which would make ffmpeg fetch the addresses inside
  # it) is refused before any frame is taken.
  @containers ~w(mov mp4 m4a 3gp 3g2 mj2 matroska webm avi mpegts flv ogg wav mp3 aac flac
                 gif image2 mpeg)

  @doc "Splits a video (its bytes) into frames and its soundtrack."
  @spec split(binary(), keyword()) :: {:ok, map()} | {:error, term()}
  def split(bytes, opts \\ []) when is_binary(bytes) do
    if available?() do
      sweep_stale()

      # A random suffix, not a node-local counter: two nodes on one host (or
      # one node restarted inside the sweep window) would otherwise pick the
      # same name — and the removal below would then delete the other call's
      # live file.
      path = Path.join(System.tmp_dir!(), "pk_ai_video_#{random_suffix()}")

      with :ok <- write_private(path, bytes) do
        try do
          with {:ok, info} <- probe(path, opts),
               {:ok, frames} <- frames(path, info.duration, opts),
               {:ok, audio} <- maybe_audio(path, info, opts) do
            {:ok, %{frames: frames, audio: audio, duration: info.duration}}
          end
        after
          # Only a file this call created is removed: when the open refused
          # (`:exclusive`), the path belongs to another call.
          File.rm(path)
        end
      end
    else
      {:error, :ffmpeg_missing}
    end
  end

  defp random_suffix, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  # Readable by this user only, created anew (never an existing file).
  defp write_private(path, bytes) do
    with {:ok, io} <- File.open(path, [:write, :exclusive, :binary]) do
      try do
        File.chmod(path, 0o600)
        IO.binwrite(io, bytes)
        :ok
      after
        File.close(io)
      end
    end
  end

  # A video a step left behind when it was killed: older than an hour.
  defp sweep_stale do
    dir = System.tmp_dir!()
    cutoff = System.os_time(:second) - 3_600

    dir
    |> File.ls!()
    |> Enum.filter(&String.starts_with?(&1, "pk_ai_video_"))
    |> Enum.each(fn name ->
      path = Path.join(dir, name)

      case File.stat(path, time: :posix) do
        {:ok, %{mtime: m}} when m < cutoff -> File.rm(path)
        _ -> :ok
      end
    end)
  rescue
    _ -> :ok
  end

  # The container, the length (the container's, else the video stream's)
  # and whether there is sound.
  defp probe(path, opts) do
    args =
      ~w(-v error -protocol_whitelist file -show_entries format=format_name,duration:stream=codec_type,duration -of json) ++
        [path]

    with {:ok, out} <- run(ffprobe(), args, opts),
         {:ok, %{"format" => format} = json} <- Json.decode(out),
         true <- allowed_container?(format["format_name"]) || {:error, :not_a_video} do
      streams = json["streams"] || []
      video = Enum.find(streams, &(&1["codec_type"] == "video"))

      # Frames are placed on the video track's own length when it has one:
      # a container can outlast its picture.
      duration =
        [video && video["duration"], format["duration"]]
        |> Enum.find_value(&seconds/1)

      if video && duration,
        do:
          {:ok, %{duration: duration, audio?: Enum.any?(streams, &(&1["codec_type"] == "audio"))}},
        else: {:error, :not_a_video}
    else
      {:error, :not_a_video} -> {:error, :not_a_video}
      {:error, :timeout} -> {:error, :timeout}
      _ -> {:error, :not_a_video}
    end
  end

  defp allowed_container?(names) when is_binary(names),
    do: names |> String.split(",") |> Enum.any?(&(&1 in @containers))

  defp allowed_container?(_), do: false

  defp seconds(v) when is_binary(v) do
    case Float.parse(v) do
      {d, _} when d > 0 -> d
      _ -> nil
    end
  end

  defp seconds(_), do: nil

  defp frames(path, duration, opts) do
    n = opts[:frames] |> int(8) |> clamp(1, 32)
    width = opts[:width] |> int(640) |> clamp(64, 2048)
    opts = Keyword.put_new(opts, :timeout, div(opts[:total_timeout] || 270_000, n + 2))

    0..(n - 1)
    |> Enum.reduce_while([], fn i, acc ->
      at = duration * (i + 0.5) / n

      args =
        [
          "-v",
          "error",
          "-protocol_whitelist",
          "file",
          "-ss",
          :erlang.float_to_binary(at, decimals: 3)
        ] ++
          ["-i", path, "-frames:v", "1", "-vf", "scale=#{width}:-2", "-f", "image2"] ++
          ["-c:v", "mjpeg", "-q:v", "4", "pipe:1"]

      case run(ffmpeg(), args, opts) do
        {:ok, jpeg} when byte_size(jpeg) > 0 ->
          {:cont, ["data:image/jpeg;base64," <> Base.encode64(jpeg) | acc]}

        {:error, :timeout} ->
          {:halt, {:error, :timeout}}

        # A frame past the picture's end (a seek that lands on nothing) is
        # left out rather than failing the video.
        _ ->
          {:cont, acc}
      end
    end)
    |> case do
      {:error, _} = error -> error
      [] -> {:error, {:frame_failed, 0}}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp maybe_audio(path, %{audio?: true}, opts) do
    if Keyword.get(opts, :audio, true), do: audio(path, opts), else: {:ok, nil}
  end

  defp maybe_audio(_path, _info, _opts), do: {:ok, nil}

  # The video has sound: a failure to take it is an error, not "no sound".
  defp audio(path, opts) do
    args =
      ~w(-v error -protocol_whitelist file -i) ++
        [path] ++ ~w(-vn -ac 1 -ar 16000 -b:a 48k -f mp3 pipe:1)

    case run(ffmpeg(), args, Keyword.put(opts, :timeout, opts[:audio_timeout] || 120_000)) do
      {:ok, mp3} when byte_size(mp3) > 0 -> {:ok, "data:audio/mpeg;base64," <> Base.encode64(mp3)}
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, {:audio_failed, reason}}
    end
  end

  defp run(exe, args, opts) do
    timeout = opts[:timeout] || 60_000
    task = Task.async(fn -> System.cmd(exe, args, stderr_to_stdout: false) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {_out, code}} -> {:error, {:exit, code}}
      nil -> {:error, :timeout}
    end
  end

  defp int(n, _default) when is_integer(n), do: n

  defp int(s, default) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> trunc(f)
      _ -> default
    end
  end

  defp int(_, default), do: default

  defp clamp(n, lo, hi), do: n |> max(lo) |> min(hi)

  defp ffmpeg, do: System.find_executable("ffmpeg")
  defp ffprobe, do: System.find_executable("ffprobe")
end
