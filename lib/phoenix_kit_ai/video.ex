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

  Options: `frames:` (1..32, default 8), `width:` (the widest a frame may
  be, in pixels, default 640: a narrower video keeps its own width, never
  upscaled; height kept in proportion), `audio:` (default `true`; a video
  without sound gives `nil`; sound that could not be taken is
  `{:error, {:audio_failed, reason}}`), `audio_bitrate:` (the MP3's
  bitrate, `"32k"`, `"48k"` or `"64k"`, default `"48k"`; speech is mono at
  16 kHz either way), `total_timeout:` (ms the frames may take together,
  default 270 000), `audio_timeout:` (default 120 000).

  Only real containers are opened (MP4/MOV, Matroska/WebM, AVI, MPEG-TS,
  FLV, Ogg and a few audio ones): a playlist is refused, and ffmpeg reads
  local files only (`-protocol_whitelist file`), so the bytes cannot make
  it fetch anything.
  """

  alias PhoenixKitAI.Json
  alias PhoenixKitAI.TempFile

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
      path = TempFile.path("pk_ai_video_")

      # A write that failed (a full disk) answers `{:storage_write, reason}`,
      # which the step retries: probing the cut file would call a good video
      # `:not_a_video`, for good.
      with :ok <- TempFile.write(path, bytes) do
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
      {:error, :ffmpeg_missing} -> {:error, :ffmpeg_missing}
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
    # One deadline for all of them, not an equal share each: the first frame
    # to run out of time ends the video anyway, and a share of 32 is too short
    # for one slow seek in a large one.
    deadline = now_ms() + (opts[:total_timeout] || 270_000)

    0..(n - 1)
    |> Enum.reduce_while([], fn i, acc ->
      at = duration * (i + 0.5) / n

      left = max(deadline - now_ms(), 0)
      opts = Keyword.put(opts, :timeout, min(opts[:timeout] || left, left))

      case run(ffmpeg(), frame_args(path, at, width), opts) do
        {:ok, jpeg} when byte_size(jpeg) > 0 ->
          {:cont, ["data:image/jpeg;base64," <> Base.encode64(jpeg) | acc]}

        {:error, reason} when reason in [:timeout, :ffmpeg_missing] ->
          {:halt, {:error, reason}}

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

  @doc false
  # One frame at `at` seconds, at most `width` wide: the scale is
  # `min(width, iw)`, so a video narrower than that keeps its own width
  # (upscaling adds pixels a model pays for and sees nothing more in).
  # The quotes keep the comma from splitting the filter graph; no shell is
  # involved.
  @spec frame_args(String.t(), float(), pos_integer()) :: [String.t()]
  def frame_args(path, at, width) do
    [
      "-v",
      "error",
      "-protocol_whitelist",
      "file",
      "-ss",
      :erlang.float_to_binary(at / 1, decimals: 3)
    ] ++
      ["-i", path, "-frames:v", "1", "-vf", "scale='min(#{width},iw)':-2", "-f", "image2"] ++
      ["-c:v", "mjpeg", "-q:v", "4", "pipe:1"]
  end

  @bitrates ~w(32k 48k 64k)

  @doc false
  # The soundtrack as mono 16 kHz MP3 at `bitrate` (one of 32k, 48k, 64k;
  # anything else is the default 48k).
  @spec audio_args(String.t(), term()) :: [String.t()]
  def audio_args(path, bitrate) do
    bitrate = if bitrate in @bitrates, do: bitrate, else: "48k"

    ~w(-v error -protocol_whitelist file -i) ++
      [path] ++ ~w(-vn -ac 1 -ar 16000 -b:a #{bitrate} -f mp3 pipe:1)
  end

  defp maybe_audio(path, %{audio?: true}, opts) do
    if Keyword.get(opts, :audio, true), do: audio(path, opts), else: {:ok, nil}
  end

  defp maybe_audio(_path, _info, _opts), do: {:ok, nil}

  # The video has sound: a failure to take it is an error, not "no sound".
  defp audio(path, opts) do
    args = audio_args(path, opts[:audio_bitrate])

    case run(ffmpeg(), args, Keyword.put(opts, :timeout, opts[:audio_timeout] || 120_000)) do
      {:ok, mp3} when byte_size(mp3) > 0 -> {:ok, "data:audio/mpeg;base64," <> Base.encode64(mp3)}
      {:ok, _} -> {:ok, nil}
      {:error, :ffmpeg_missing} -> {:error, :ffmpeg_missing}
      {:error, reason} -> {:error, {:audio_failed, reason}}
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp run(exe, args, opts) do
    timeout = opts[:timeout] || 60_000
    # A tool that cannot be started (gone or not executable since
    # `available?/0`) raises in the linked task, which took the step down
    # with it: it is `:ffmpeg_missing` instead.
    task =
      Task.async(fn ->
        try do
          System.cmd(exe, args, stderr_to_stdout: false)
        rescue
          _ -> :not_started
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {_out, code}} -> {:error, {:exit, code}}
      {:ok, :not_started} -> {:error, :ffmpeg_missing}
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
