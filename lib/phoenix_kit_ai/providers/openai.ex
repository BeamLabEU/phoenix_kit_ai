defmodule PhoenixKitAI.Providers.OpenAI do
  @moduledoc """
  `PhoenixKitAI.Provider` adapter for OpenAI's own Images API.

    * Editing: `POST <base_url>/images/edits` as multipart form data —
      the GPT Image models take the sources as `image[]` files, never as
      URLs, so data URLs are decoded to bytes and http(s) references are
      downloaded first. A `:mask` option (PNG whose transparent pixels may
      be repainted) is sent as the `mask` file.
    * Generation: `POST <base_url>/images/generations` (JSON).

  OpenAI sizes images with `size` (`1024x1024`, `1536x1024`, `1024x1536`,
  `auto`); a canonical `aspect_ratio` is mapped onto it when no `size`
  was given. `background: "transparent"` and `output_format` are
  supported on the GPT Image models.
  """

  @behaviour PhoenixKitAI.Provider

  alias PhoenixKitAI.Completion
  alias PhoenixKitAI.Providers.{HTTP, OpenAICompatible}

  @edit_options ~w(n size quality background output_format output_compression)a
  @generation_options ~w(n response_format size quality style background output_format)a

  @sizes %{"1:1" => "1024x1024", "3:2" => "1536x1024", "2:3" => "1024x1536", "auto" => "auto"}

  @impl true
  def image_edit(endpoint, prompt, refs, options) do
    options = put_size(options)

    with {:ok, files} <- files(refs),
         {:ok, mask} <- mask_file(options[:mask]) do
      form =
        ([{"model", OpenAICompatible.model(endpoint, options)}, {"prompt", prompt}] ++
           Enum.map(files, fn {bytes, type} ->
             {"image[]", {bytes, filename: "image.#{extension(type)}", content_type: type}}
           end) ++
           mask_field(mask) ++
           option_fields(options, @edit_options))
        |> with_provider_options(options)

      url = Completion.url(endpoint, "/images/edits")
      started = System.monotonic_time(:millisecond)

      case HTTP.post_multipart(url, OpenAICompatible.headers(endpoint), form) do
        {:ok, %{status: 200, body: response}} ->
          OpenAICompatible.decode_data_images(
            response,
            started,
            OpenAICompatible.model(endpoint, options)
          )

        {:ok, %{status: status, body: response}} ->
          HTTP.error(status, response, Completion.call_label(endpoint, "images"))

        {:error, _} = error ->
          error
      end
    end
  end

  @impl true
  def image_generate(endpoint, prompt, options) do
    options = put_size(options)

    body =
      %{"model" => OpenAICompatible.model(endpoint, options), "prompt" => prompt}
      |> OpenAICompatible.put_options(options, @generation_options)
      |> OpenAICompatible.merge_provider_options(options)

    OpenAICompatible.post_images(endpoint, "/images/generations", body, options)
  end

  @impl true
  def image_models(_endpoint), do: {:error, :not_supported}

  @impl true
  def image_options(_endpoint), do: [:aspect_ratio, :mask | @edit_options]

  # The edits endpoint takes an optional PNG mask whose transparent
  # pixels mark where the model may paint (inpainting).
  defp mask_file(nil), do: {:ok, nil}
  defp mask_file(ref) when is_binary(ref), do: file(ref)

  defp mask_field(nil), do: []

  defp mask_field({bytes, type}),
    do: [{"mask", {bytes, filename: "mask.png", content_type: type}}]

  defp put_size(%{size: size} = options) when is_binary(size) and size != "", do: options

  defp put_size(%{aspect_ratio: ratio} = options) when is_binary(ratio) do
    case Map.fetch(@sizes, ratio) do
      {:ok, size} -> Map.put(options, :size, size)
      :error -> options
    end
  end

  defp put_size(options), do: options

  # `provider_options` (`input_fidelity`, `moderation` …), as generation
  # merges them: a scalar one replaces a field of the same name. The model,
  # prompt and images are the call's own: the guard approved that model, so
  # an option never swaps it. A value with no text form (a tuple) is left out.
  @structural_fields ~w(model prompt image[] mask)

  defp with_provider_options(form, %{provider_options: extra}) when is_map(extra) do
    fields =
      for {k, v} <- extra,
          name = to_string(k),
          name not in @structural_fields,
          v not in [nil, ""],
          is_binary(v) or is_number(v) or is_boolean(v) or is_atom(v),
          do: {name, to_string(v)}

    names = Enum.map(fields, &elem(&1, 0))
    Enum.reject(form, fn {name, _} -> name in names end) ++ fields
  end

  defp with_provider_options(form, _options), do: form

  defp option_fields(options, keys) do
    for key <- keys,
        value = options[key],
        value not in [nil, ""],
        do: {Atom.to_string(key), to_string(value)}
  end

  # Multipart wants bytes: inline data URLs decode locally, http(s)
  # references go through the shared bounded, host-checked fetcher.
  defp files(refs) do
    refs
    |> Enum.reduce_while({:ok, []}, fn ref, {:ok, acc} ->
      case file(ref) do
        {:ok, file} -> {:cont, {:ok, [file | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, files} -> {:ok, Enum.reverse(files)}
      error -> error
    end
  end

  defp file("data:" <> _ = url) do
    case Completion.decode_image_url(url) do
      %{data: bytes, content_type: type} when is_binary(bytes) ->
        {:ok, {bytes, type || OpenAICompatible.sniff(bytes) || "image/png"}}

      _ ->
        {:error, :invalid_image_input}
    end
  end

  defp file(url) when is_binary(url) do
    case HTTP.fetch_image(url) do
      {:ok, bytes, type} -> {:ok, {bytes, type || "image/png"}}
      {:error, _} = error -> error
    end
  end

  defp extension("image/jpeg"), do: "jpg"
  defp extension("image/webp"), do: "webp"
  defp extension("image/gif"), do: "gif"
  defp extension(_type), do: "png"
end
