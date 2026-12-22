defmodule PhoenixKitAI.Parts do
  @moduledoc """
  Chat content parts built from media, in the OpenAI / OpenRouter shape
  `complete/3` sends: text, images, audio, video and documents mixed in one
  message.

      [Parts.text("Rate this"), Parts.media(jpeg, "image/jpeg"), Parts.media(mp3, "audio/mpeg")]

  The guard reads each part's need (`:vision`, `:audio_input`,
  `:video_input`, `:file_input`); usage rows keep only a placeholder with
  the size of each payload (`PhoenixKitAI.MessageParts`).
  """

  @type kind :: :image | :audio | :video | :file

  @doc "A text part."
  def text(text), do: %{"type" => "text", "text" => to_string(text)}

  @doc """
  A media part for `bytes` of `content_type`, or for `{:url, url}` (images
  and video only; a provider fetches it). `name` names a document. Bytes are
  bytes, except an http(s) URL given for an image or video.
  """
  def media(bytes_or_url, content_type, name \\ nil)

  def media({:url, "http" <> _ = url}, content_type, _name) do
    case kind(content_type) do
      :video -> %{"type" => "video_url", "video_url" => %{"url" => url}}
      _ -> %{"type" => "image_url", "image_url" => %{"url" => url}}
    end
  end

  # An image or video given as an http(s) URL is still sent as a URL (bytes of
  # a real image or video never start with "http"); every other kind is bytes.
  def media("http" <> _ = url, content_type, name) do
    if kind(content_type) in [:image, :video] and not String.contains?(url, ["\n", " "]),
      do: media({:url, url}, content_type, name),
      else: bytes_part(url, content_type, name)
  end

  def media(bytes, content_type, name) when is_binary(bytes),
    do: bytes_part(bytes, content_type, name)

  defp bytes_part(bytes, content_type, name) do
    case kind(content_type) do
      :image ->
        %{"type" => "image_url", "image_url" => %{"url" => data_url(bytes, content_type)}}

      :video ->
        %{"type" => "video_url", "video_url" => %{"url" => data_url(bytes, content_type)}}

      :audio ->
        %{
          "type" => "input_audio",
          "input_audio" => %{
            "data" => Base.encode64(bytes),
            "format" => audio_format(content_type)
          }
        }

      :file ->
        %{
          "type" => "file",
          "file" => %{
            "filename" => name || "document",
            "file_data" => data_url(bytes, content_type || "application/octet-stream")
          }
        }
    end
  end

  @doc "What a content type is to a model."
  @spec kind(String.t() | nil) :: kind()
  def kind("image/" <> _), do: :image
  def kind("audio/" <> _), do: :audio
  def kind("video/" <> _), do: :video
  def kind(_), do: :file

  @doc "The capability a kind needs."
  def need(:image), do: :vision
  def need(:audio), do: :audio_input
  def need(:video), do: :video_input
  def need(:file), do: :file_input

  @doc "A short word for a kind, for messages (\"doesn't take audio\")."
  def kind_label(:image), do: "images"
  def kind_label(:audio), do: "audio"
  def kind_label(:video), do: "video"
  def kind_label(:file), do: "documents"

  defp data_url(bytes, content_type), do: "data:#{content_type};base64," <> Base.encode64(bytes)

  # The `format` OpenAI's input_audio takes: wav or mp3; OpenRouter also
  # passes the others through to models that read them.
  @audio_formats %{
    "audio/mpeg" => "mp3",
    "audio/mp3" => "mp3",
    "audio/wav" => "wav",
    "audio/x-wav" => "wav",
    "audio/wave" => "wav",
    "audio/ogg" => "ogg",
    "audio/webm" => "webm",
    "audio/mp4" => "m4a",
    "audio/x-m4a" => "m4a",
    "audio/flac" => "flac",
    "audio/aac" => "aac"
  }

  defp audio_format(content_type) do
    base = content_type |> String.split(";") |> hd() |> String.trim()
    Map.get_lazy(@audio_formats, base, fn -> base |> String.split("/") |> List.last() end)
  end
end
