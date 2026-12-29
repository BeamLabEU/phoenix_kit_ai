defmodule PhoenixKitAI.Providers.ElevenLabs do
  @moduledoc false
  # ElevenLabs' speech API, which is not OpenAI-shaped: the voice is part of
  # the path, the key goes in an `xi-api-key` header, and there is no chat.
  # Everything vendor-specific is here: what a request looks like, how its
  # answer is read, the model and voice lists, and the published rates.
  # `PhoenixKitAI.Completion.text_to_speech/3` sends the request.
  #
  # What the live API does that its documentation does not say (2026-12-26):
  #
  #   * a wrong key is answered 400 (`invalid_api_key`), not 401;
  #   * a `language_code` the model does not know is a 400, not ignored, and
  #     so is a locale ("fr-FR");
  #   * `eleven_v4` also takes three-letter codes ("ace").

  alias PhoenixKitAI.{AIModel, Capabilities, Endpoint, Json, OpenRouterClient}

  @key "elevenlabs"
  # Also in core's Integrations registry; kept here for a core without it.
  @default_base_url "https://api.elevenlabs.io/v1"

  @voices_page_size 100
  # A bound on a listing that never says it is over: 2 000 voices.
  @max_voice_pages 20

  # `response_format` as the other providers name it → ElevenLabs' own name.
  # WAV and PCM at 24 kHz: 44.1 kHz needs a Pro plan.
  @formats %{
    "mp3" => "mp3_44100_128",
    "opus" => "opus_48000_128",
    "wav" => "wav_24000",
    "pcm" => "pcm_24000"
  }

  # Dollars per 1M characters, from https://elevenlabs.io/pricing/api
  # (2026-12-26: $0.08 and $0.04 per 1K, the same on every plan).
  @full_rate "80"
  @half_rate "40"
  @rates %{
    "eleven_v4" => @full_rate,
    "eleven_v3" => @full_rate,
    "eleven_multilingual_v2" => @full_rate,
    "eleven_v4_turbo" => @half_rate,
    "eleven_v3_conversational" => @half_rate,
    "eleven_flash_v2_5" => @half_rate,
    "eleven_flash_v2" => @half_rate,
    "eleven_turbo_v2_5" => @half_rate,
    "eleven_turbo_v2" => @half_rate
  }

  @doc "Whether a provider string (bare or `\"elevenlabs:name\"`) is ElevenLabs."
  @spec provider?(term()) :: boolean()
  def provider?(provider) when is_binary(provider), do: Endpoint.base_provider(provider) == @key
  def provider?(_provider), do: false

  @spec default_base_url() :: String.t()
  def default_base_url, do: @default_base_url

  @doc "Dollars per 1M characters for a model, or nil for one with no published rate."
  @spec rate_per_million_chars(String.t() | nil) :: String.t() | nil
  def rate_per_million_chars(model), do: Map.get(@rates, model)

  @doc "The request headers. A key pasted with a space or newline around it is trimmed."
  @spec headers(String.t() | nil) :: [{String.t(), String.t()}]
  def headers(api_key) when is_binary(api_key),
    do: [{"xi-api-key", String.trim(api_key)}, {"Content-Type", "application/json"}]

  def headers(_no_key), do: [{"Content-Type", "application/json"}]

  # ===========================================
  # SPEECH
  # ===========================================

  @doc """
  The request of one synthesis: its path under the base URL, its body and the
  format its audio is returned as, or an error found without calling the API.
  """
  @spec speech_request(map(), String.t(), keyword()) ::
          {:ok, %{path: String.t(), body: map(), format: String.t()}} | {:error, term()}
  def speech_request(endpoint, text, opts) do
    with {:ok, voice} <- required_voice(opts),
         {:ok, format, output_format} <- output_format(opts[:response_format]),
         {:ok, settings} <- voice_settings(opts) do
      # One path segment, whatever the caller passed.
      segment = URI.encode(voice, &URI.char_unreserved?/1)
      suffix = if timestamps?(opts), do: "/with-timestamps", else: ""

      body =
        %{"text" => text, "model_id" => endpoint.model}
        |> put_present("language_code", language_code(endpoint.model, opts[:language]))
        |> put_present("voice_settings", settings)
        |> put_present("seed", opts[:seed])

      {:ok,
       %{
         path: "/text-to-speech/#{segment}#{suffix}?output_format=#{output_format}",
         body: body,
         format: format
       }}
    end
  end

  @doc "The voice a call names: `:voice_id`, else `:voice`; blank ones do not count."
  @spec voice(keyword()) :: String.t() | nil
  def voice(opts), do: present(opts[:voice_id]) || present(opts[:voice])

  defp required_voice(opts) do
    case voice(opts) do
      nil -> {:error, :voice_required}
      voice -> {:ok, voice}
    end
  end

  # A name the other providers share, or one of ElevenLabs' own
  # ("mp3_44100_192"), whose first part is the format handed back.
  defp output_format(nil), do: output_format("mp3")

  defp output_format(given) do
    name = if is_atom(given), do: Atom.to_string(given), else: given

    cond do
      is_binary(name) and is_map_key(@formats, name) -> {:ok, name, @formats[name]}
      is_binary(name) and name =~ ~r/\A[a-z0-9]+(_[a-z0-9]+)+\z/ -> {:ok, codec(name), name}
      true -> {:error, {:unsupported_option, :response_format, given}}
    end
  end

  defp codec(name), do: name |> String.split("_") |> hd()

  # `:speed`, the option xAI has too, unless the settings name a speed.
  defp voice_settings(opts) do
    given = opts[:voice_settings] || %{}

    if is_map(given) or Keyword.keyword?(given) do
      settings =
        given
        |> Map.new(fn {key, value} -> {to_string(key), value} end)
        |> Map.reject(fn {_key, value} -> is_nil(value) end)
        |> then(&if(opts[:speed], do: Map.put_new(&1, "speed", opts[:speed]), else: &1))

      {:ok, if(settings != %{}, do: settings)}
    else
      {:error, {:unsupported_option, :voice_settings, given}}
    end
  end

  # The language alone: a locale ("fr-FR") is refused. The multilingual v2
  # models do not support the field, so they are not sent it.
  defp language_code(model, language) when is_binary(language) do
    code = language |> String.trim() |> String.split(["-", "_"]) |> hd() |> String.downcase()

    if code in ["", "auto"] or multilingual_v2?(model), do: nil, else: code
  end

  defp language_code(_model, _none), do: nil

  defp multilingual_v2?(model), do: String.contains?(model || "", "multilingual_v2")

  @doc "Whether the call asks for character timings."
  @spec timestamps?(keyword()) :: boolean()
  def timestamps?(opts), do: opts[:with_timestamps] == true

  @doc """
  The audio and character timings of a successful answer: raw bytes, or with
  timestamps a JSON envelope.
  """
  @spec decode_speech(binary(), boolean()) ::
          {:ok, binary(), [map()] | nil} | {:error, :invalid_audio_response}
  # A JSON error object sent with a 200 is not audio: kept as the clip, it
  # would be logged, cached and played as noise.
  def decode_speech("{" <> _ = body, false) do
    case Json.decode(body) do
      {:ok, %{} = answer} when is_map_key(answer, "detail") or is_map_key(answer, "error") ->
        {:error, :invalid_audio_response}

      _ ->
        {:ok, body, nil}
    end
  end

  def decode_speech(body, false) when byte_size(body) > 0, do: {:ok, body, nil}

  def decode_speech(body, true) do
    with {:ok, %{"audio_base64" => encoded} = answer} when is_binary(encoded) <- Json.decode(body),
         {:ok, audio} when audio != "" <- Base.decode64(encoded) do
      {:ok, audio, timings(answer["alignment"])}
    else
      _ -> {:error, :invalid_audio_response}
    end
  end

  def decode_speech(_empty, _timestamps?), do: {:error, :invalid_audio_response}

  # `alignment` is of the text as sent; `normalized_alignment` (numbers and
  # abbreviations written out) is left alone. Null when there is none.
  defp timings(%{
         "characters" => chars,
         "character_start_times_seconds" => starts,
         "character_end_times_seconds" => ends
       })
       when is_list(chars) and length(chars) == length(starts) and length(chars) == length(ends) do
    Enum.zip_with([chars, starts, ends], fn [char, from, to] ->
      %{char: char, start: from, end: to}
    end)
  end

  defp timings(_none), do: nil

  @doc """
  The credits a call was charged, from its `character-cost` header. Credits are
  not dollars (a plan sets what one is worth), so they are kept beside the
  cost, never as it.
  """
  @spec credits(map()) :: non_neg_integer() | nil
  def credits(%{"character-cost" => [value | _]}) do
    case Integer.parse(value) do
      {credits, ""} when credits >= 0 -> credits
      _ -> nil
    end
  end

  def credits(_headers), do: nil

  # ===========================================
  # MODELS AND VOICES
  # ===========================================

  @doc "The models that speak, as `PhoenixKitAI.AIModel`s in the API's order."
  @spec fetch_models(String.t(), String.t() | nil) :: {:ok, [AIModel.t()]} | {:error, term()}
  def fetch_models(api_key, base_url) do
    with {:ok, answer} <- get(api_key, "#{base(base_url)}/models") do
      if is_list(answer),
        do: {:ok, for(%{"can_do_text_to_speech" => true} = m <- answer, do: model(m))},
        else: {:error, :invalid_response_format}
    end
  end

  defp model(row) do
    %AIModel{
      id: row["model_id"],
      name: row["name"] || row["model_id"],
      description: row["description"],
      context_length: nil,
      max_completion_tokens: nil,
      supported_parameters: [],
      pricing: %{},
      # Not tokens, so not `context_length`: the form shows it in characters.
      architecture: %{
        "max_characters" => row["maximum_text_length_per_request"],
        "languages" => for(%{"language_id" => id} <- List.wrap(row["languages"]), do: id)
      },
      top_provider: %{},
      capabilities: %Capabilities{}
    }
  end

  @doc """
  The account's voices, every page of them.

  `language:` keeps those labelled with a language ("fr"). Each is
  `%{voice_id, name, category, labels, verified_languages, preview_url}`.
  """
  @spec fetch_voices(String.t(), String.t() | nil, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def fetch_voices(api_key, base_url, opts \\ []) do
    # v2, on the same host as the /v1 base.
    url = String.replace_suffix(base(base_url), "/v1", "") <> "/v2/voices"

    query =
      case present(opts[:language]) do
        nil -> [page_size: @voices_page_size]
        language -> [page_size: @voices_page_size, language: language]
      end

    voice_pages(api_key, url, query, nil, [], 1)
  end

  defp voice_pages(api_key, url, query, token, pages, number) do
    params = if token, do: query ++ [next_page_token: token], else: query

    case get(api_key, "#{url}?#{URI.encode_query(params)}") do
      {:ok, %{"voices" => voices} = answer} when is_list(voices) ->
        pages = [Enum.flat_map(voices, &voice_row/1) | pages]
        next = present(answer["next_page_token"])

        if answer["has_more"] == true and next != nil and next != token and
             number < @max_voice_pages,
           do: voice_pages(api_key, url, query, next, pages, number + 1),
           else: {:ok, pages |> Enum.reverse() |> Enum.concat()}

      {:ok, _other} ->
        {:error, :invalid_response_format}

      {:error, _reason} = error ->
        error
    end
  end

  defp voice_row(%{"voice_id" => id} = voice) when is_binary(id) do
    [
      %{
        voice_id: id,
        name: voice["name"] || id,
        category: voice["category"],
        labels: if(is_map(voice["labels"]), do: voice["labels"], else: %{}),
        verified_languages: Enum.filter(List.wrap(voice["verified_languages"]), &is_map/1),
        preview_url: https(voice["preview_url"])
      }
    ]
  end

  defp voice_row(_other), do: []

  # It becomes the `src` of an `<audio>`.
  defp https("https://" <> _ = url), do: url
  defp https(_other), do: nil

  defp get(api_key, url) do
    with {:ok, body} <- OpenRouterClient.get_raw(url, headers(api_key), "ElevenLabs list") do
      case Json.decode(body) do
        {:ok, answer} -> {:ok, answer}
        {:error, _} -> {:error, :invalid_json_response}
      end
    end
  end

  defp base(url), do: String.trim_trailing(present(url) || @default_base_url, "/")

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
