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
