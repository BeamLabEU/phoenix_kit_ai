defmodule PhoenixKitAI.VideoTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAI.{AutomationNodes, Video}

  # A 2-second test pattern with a tone, made by ffmpeg itself.
  defp sample_video do
    path =
      Path.join(System.tmp_dir!(), "pk_ai_video_test_#{System.unique_integer([:positive])}.mp4")

    {_, 0} =
      System.cmd(
        "ffmpeg",
        ~w(-v error -f lavfi -i testsrc=duration=2:size=320x240:rate=10
        -f lavfi -i sine=frequency=440:duration=2 -shortest -c:v libx264 -pix_fmt yuv420p -c:a aac) ++
          [path]
      )

    bytes = File.read!(path)
    File.rm(path)
    bytes
  end

  @tag :ffmpeg
  test "frames and sound of a video" do
    if Video.available?() do
      {:ok, r} = Video.split(sample_video(), frames: 3, width: 160)
      assert length(r.frames) == 3
      assert Enum.all?(r.frames, &String.starts_with?(&1, "data:image/jpeg;base64,"))
      assert "data:audio/mpeg;base64," <> _ = r.audio
      assert_in_delta r.duration, 2.0, 0.3
    end
  end

  test "bytes that are no video are refused" do
    if Video.available?(), do: assert({:error, :not_a_video} = Video.split("not a video"))
  end

  test "a playlist is refused before ffmpeg reads the addresses in it" do
    if Video.available?() do
      playlist = """
      #EXTM3U
      #EXT-X-TARGETDURATION:10
      #EXTINF:9.0,
      http://127.0.0.1:9/never.mp4
      #EXT-X-ENDLIST
      """

      assert {:error, :not_a_video} = Video.split(playlist)
    end
  end

  @tag :ffmpeg
  test "frames past the picture's end are left out; frame counts given as text are read" do
    if Video.available?() do
      {:ok, r} = Video.split(sample_video(), frames: "4", width: "160", audio: false)
      assert length(r.frames) in 3..4
      assert r.audio == nil
    end
  end

  test "a frame is scaled to at most the width asked for, never up" do
    args = Video.frame_args("/tmp/v.mp4", 1.5, 768)
    assert ["-vf", "scale='min(768,iw)':-2" | _] = Enum.drop_while(args, &(&1 != "-vf"))
    assert "1.500" in args
  end

  test "the sound's bitrate is one of 32k, 48k and 64k, 48k by default" do
    bitrate = fn args -> args |> Enum.drop_while(&(&1 != "-b:a")) |> Enum.at(1) end

    assert bitrate.(Video.audio_args("/tmp/v.mp4", "32k")) == "32k"
    assert bitrate.(Video.audio_args("/tmp/v.mp4", "64k")) == "64k"
    assert bitrate.(Video.audio_args("/tmp/v.mp4", nil)) == "48k"
    assert bitrate.(Video.audio_args("/tmp/v.mp4", "320k")) == "48k"
  end

  test "the node offers Audio quality, 48k by default as before" do
    node = Enum.find(AutomationNodes.nodes(), &(&1.key == "ai.video_frames"))
    quality = Enum.find(node.settings, &(&1.key == "audio_quality"))

    assert %{type: :select, default: "48k", options: options} = quality
    assert Enum.map(options, &elem(&1, 1)) == ~w(32k 48k 64k)
    assert %{default: 640} = Enum.find(node.settings, &(&1.key == "width"))
  end

  # The width of a JPEG frame (a data URL), read by ffprobe.
  defp frame_width("data:image/jpeg;base64," <> b64) do
    path = Path.join(System.tmp_dir!(), "pk_ai_frame_#{System.unique_integer([:positive])}.jpg")
    File.write!(path, Base.decode64!(b64))

    {out, 0} =
      System.cmd("ffprobe", ~w(-v error -show_entries stream=width -of csv=p=0) ++ [path])

    File.rm(path)
    out |> String.trim() |> String.to_integer()
  end

  @tag :ffmpeg
  test "a video narrower than the width asked for keeps its own width" do
    if Video.available?() do
      video = sample_video()
      {:ok, wide} = Video.split(video, frames: 1, width: 768, audio: false)
      assert frame_width(hd(wide.frames)) == 320

      {:ok, narrow} = Video.split(video, frames: 1, width: 160, audio: false)
      assert frame_width(hd(narrow.frames)) == 160
    end
  end

  @tag :ffmpeg
  test "the node passes Audio quality on to the sound" do
    if Video.available?() do
      video = "data:video/mp4;base64," <> Base.encode64(sample_video())

      size = fn quality ->
        settings = %{
          "video" => video,
          "frames" => 1,
          "width" => 160,
          "keep" => "inline",
          "audio_quality" => quality
        }

        {:ok, %{"audio" => "data:audio/mpeg;base64," <> b64}} =
          AutomationNodes.run_video_frames(%{}, settings, %{node_id: "v"})

        byte_size(Base.decode64!(b64))
      end

      assert size.("32k") < size.("64k")
    end
  end

  test "sentences to embed: split, trimmed, short ones and repeats left out" do
    text =
      "A red coat in the rain on a dark street. Short one. A red coat in the rain on a dark street.\nThe light comes from a shop window across."

    assert AutomationNodes.embed_texts("sentences", %{"text" => text, "min_chars" => 25}) == [
             "A red coat in the rain on a dark street.",
             "The light comes from a shop window across."
           ]

    assert AutomationNodes.embed_texts("list", %{"text" => ["a", " ", "b"]}) == ["a", "b"]
  end
end
