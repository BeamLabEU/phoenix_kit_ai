defmodule PhoenixKitAI.Providers.OpenRouter do
  @moduledoc """
  `PhoenixKitAI.Provider` adapter for OpenRouter's unified Images API.

  `POST <base_url>/images` serves both generation and editing: the prompt
  plus typed options (`aspect_ratio`, `resolution`, `size`, `quality`,
  `background`, `output_format`, `output_compression`, `n`, `seed`) and,
  for edits, the inputs as `input_references`. Every image model on the
  gateway — Gemini's, OpenAI's, Seedream, FLUX, Grok Imagine, Qwen and
  the rest — sits behind the same request, and `GET /images/models` says
  per model which options it accepts (see `PhoenixKitAI.Images.ImageModel`).

  `transport: :chat` keeps the older chat-completions path (image parts,
  `modalities: ["image","text"]`) for models that only answer there.

  Speech to text is always `:chat` (`transcription_transport/2`): OpenRouter
  serves audio only as an `input_audio` part of a chat request.

  `provider_options` becomes OpenRouter's `provider.options` object (over
  chat it goes to the top of the body instead, except a `provider` in it,
  which is merged like `provider_routing`);
  `provider_routing` (`order`, `only`, `ignore`, `sort`,
  `allow_fallbacks`) is merged into the same `provider` object, over the
  endpoint's own provider preferences and by the rule of
  `PhoenixKitAI.Completion.provider_preferences/2`: a call cannot lift the
  endpoint's restrictions (`zdr`, `data_collection: "deny"`, `ignore`, …).
  """

  @behaviour PhoenixKitAI.Provider

  alias PhoenixKitAI.{Completion, Endpoint}
  alias PhoenixKitAI.Images.ImageModel
  alias PhoenixKitAI.Providers.{HTTP, OpenAICompatible}

  @typed_options ~w(n aspect_ratio resolution size quality background output_format output_compression seed)a
  @chat_extras %{"modalities" => ["image", "text"], "usage" => %{"include" => true}}

  @impl true
  def image_edit(endpoint, prompt, refs, %{transport: :chat} = options),
    do: chat(endpoint, prompt, refs, options)

  def image_edit(endpoint, prompt, refs, options) do
    references = Enum.map(refs, &%{"type" => "image_url", "image_url" => %{"url" => &1}})

    endpoint
    |> body(prompt, options)
    |> Map.put("input_references", references)
    |> then(&OpenAICompatible.post_images(endpoint, "/images", &1, options))
  end

  @impl true
  # `transport: :chat`: the chat path, where a model can write about the
  # picture it makes (the images API sends pictures alone).
  def image_generate(endpoint, prompt, %{transport: :chat} = options),
    do: chat(endpoint, prompt, [], options)

  def image_generate(endpoint, prompt, options),
    do:
      OpenAICompatible.post_images(endpoint, "/images", body(endpoint, prompt, options), options)

  @impl true
  def image_models(endpoint) do
    url = Completion.url(endpoint, "/images/models")

    with {:ok, %{status: 200, body: response}} <-
           HTTP.get_json(url, OpenAICompatible.headers(endpoint), timeout: 15_000),
         {:ok, %{"data" => entries}} when is_list(entries) <- HTTP.body_map(response) do
      {:ok,
       entries
       |> Enum.filter(&is_map/1)
       |> Enum.map(&ImageModel.from_openrouter/1)
       |> Enum.reject(&is_nil/1)}
    else
      {:ok, %{status: status, body: response}} ->
        HTTP.error(status, response, Completion.call_label(endpoint, "image models"))

      {:ok, _other} ->
        {:error, :invalid_response_format}

      {:error, _} = error ->
        error
    end
  end

  @impl true
  def image_options(_endpoint), do: @typed_options

  @impl true
  def image_edit_options(endpoint, %{transport: :chat} = options),
    do: OpenAICompatible.image_edit_options(endpoint, options)

  def image_edit_options(_endpoint, _options), do: @typed_options

  @impl true
  def transcription_transport(_endpoint, _model), do: :chat

  # The chat path takes the routing too (`provider_options` stay where
  # `chat_edit/5` puts them, at the top of the body).
  defp chat(endpoint, prompt, refs, options) do
    options = provider_option_as_routing(endpoint, options)
    extras = put_provider(@chat_extras, endpoint, Map.delete(options, :provider_options), :chat)

    OpenAICompatible.chat_edit(endpoint, prompt, refs, options, extras)
  end

  # At the top of the body a `provider` among the `provider_options` would
  # replace the whole object, the endpoint's restrictions with it: it is the
  # call's routing, and merged as such.
  defp provider_option_as_routing(endpoint, %{provider_options: extra} = options)
       when is_map(extra) do
    extra = string_keys(extra)

    if Endpoint.openrouter?(endpoint) and is_map_key(extra, "provider") do
      {provider, extra} = Map.pop(extra, "provider")
      routing = Map.merge(string_keys(options[:provider_routing]), string_keys(provider))
      Map.merge(options, %{provider_options: extra, provider_routing: routing})
    else
      options
    end
  end

  defp provider_option_as_routing(_endpoint, options), do: options

  defp body(endpoint, prompt, options) do
    %{"model" => OpenAICompatible.model(endpoint, options), "prompt" => prompt}
    |> OpenAICompatible.put_options(options, @typed_options)
    |> put_provider(endpoint, options, :images)
  end

  # `provider_options` → provider.options; the endpoint's preferences and
  # the call's `provider_routing` → the rest of the provider object (order /
  # only / ignore / sort / allow_fallbacks / zdr / data_collection).
  defp put_provider(body, endpoint, options, api) do
    routing = routing(endpoint, options[:provider_routing], api)

    provider =
      case options[:provider_options] do
        map when is_map(map) and map_size(map) > 0 ->
          Map.put(routing, "options", string_keys(map))

        _ ->
          routing
      end

    if map_size(provider) == 0, do: body, else: Map.put(body, "provider", provider)
  end

  # A gateway a host pointed at this adapter (`:provider_adapters`) has no
  # OpenRouter preferences: only the call's own routing goes out.
  defp routing(endpoint, call_routing, api) do
    if Endpoint.openrouter?(endpoint),
      do: Completion.provider_preferences(endpoint, [provider: string_keys(call_routing)], api),
      else: string_keys(call_routing)
  end

  # A keyword list too, as `provider:` of the other verbs: read as nothing, a
  # call's `provider_routing: [zdr: true]` would go out unrestricted.
  defp string_keys(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp string_keys([_ | _] = list),
    do: if(Keyword.keyword?(list), do: list |> Map.new() |> string_keys(), else: %{})

  defp string_keys(_other), do: %{}
end
