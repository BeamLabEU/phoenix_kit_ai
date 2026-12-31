defmodule PhoenixKitAI.Completion do
  @moduledoc """
  OpenRouter completion client for making AI API calls.

  This module handles the actual HTTP requests to OpenRouter's chat completions
  and other endpoints. It's used internally by `PhoenixKitAI` public functions.

  ## Supported Endpoints

  - `/chat/completions` - Text and vision completions
  - `/embeddings` - Text embeddings
  - `/audio/speech` / xAI's `/tts` - Text-to-speech synthesis
  - `/audio/transcriptions` - Speech to text
  - `/images/generations` - Image generation

  ## Logging conventions

  - `Logger.warning` — expected/recoverable external failures (non-2xx HTTP
    responses, transport errors, rate limits). Callers see a user-facing error.
  - `Logger.error` — unexpected internal failures (unknown error shapes,
    parse failures).
  """

  require Logger

  alias PhoenixKitAI.Json

  alias PhoenixKitAI.{
    Capabilities,
    Endpoint,
    Images,
    Limiter,
    OpenRouterClient,
    Provider,
    ProviderError
  }

  alias PhoenixKitAI.Providers.{BedrockConverse, ElevenLabs, HTTP}

  @timeout 120_000
  # 529: Anthropic's "overloaded"; 520-524: Cloudflare's origin errors in
  # front of a provider.
  @retry_statuses [408, 429, 500, 502, 503, 504, 520, 521, 522, 523, 524, 529]
  @retry_defaults [max_attempts: 3, base_delay: 1_000, max_delay: 30_000, retry_timeouts: false]

  @doc """
  Makes a chat completion request to OpenRouter.

  ## Parameters

  - `endpoint` - The AI endpoint struct with API key and model
  - `messages` - List of message maps with `:role` and `:content`
  - `opts` - Additional options (temperature, max_tokens, etc.)

  ## Options

  - `:temperature` - Sampling temperature (0-2)
  - `:max_tokens` - Maximum tokens in response
  - `:top_p` - Nucleus sampling parameter
  - `:top_k` - Top-k sampling parameter
  - `:frequency_penalty` - Frequency penalty (-2 to 2)
  - `:presence_penalty` - Presence penalty (-2 to 2)
  - `:repetition_penalty` - Repetition penalty (0 to 2)
  - `:stop` - Stop sequences (list of strings)
  - `:seed` - Random seed for reproducibility
  - `:stream` - Enable streaming (default: false)
  - `:tools` - OpenAI function-tools (a list of `%{"type" => "function",
    "function" => %{"name" => …, "parameters" => …}}`); sent only when given
  - `:tool_choice` - `"auto"`, `"none"`, `"required"` or a function selector;
    sent only when given
  - `:parallel_tool_calls` - boolean (`false` is sent); sent only when given

  ## Tool calling

  Messages keep the tool fields the provider needs for the next round:
  `tool_calls` on `assistant` messages (whose `content` may be `nil`),
  `tool_call_id` and `name` on `tool` messages. Read the model's calls from
  the response with `extract_tool_calls/1`.

  ## Amazon Bedrock

  An endpoint on the `amazon_bedrock` integration whose model is not an
  `openai.*` one (Claude, by its `eu.*` / `global.*` inference profile, say)
  is sent to Bedrock's Converse API instead, and its answer comes back in
  the shape below — see `PhoenixKitAI.Providers.BedrockConverse` for what
  is translated and what Converse does not take.

  ## Returns

  - `{:ok, response}` - Successful response with completion
  - `{:error, reason}` - Error atom or tagged tuple. See
    `PhoenixKitAI.Errors` for the full reason vocabulary and translation.

  ## Response Structure

  ```elixir
  %{
    "id" => "gen-...",
    "model" => "anthropic/claude-3-haiku",
    "choices" => [
      %{
        "message" => %{
          "role" => "assistant",
          "content" => "Hello! How can I help you today?"
        },
        "finish_reason" => "stop"
      }
    ],
    "usage" => %{
      "prompt_tokens" => 10,
      "completion_tokens" => 15,
      "total_tokens" => 25
    }
  }
  ```
  """
  def chat_completion(endpoint, messages, opts \\ []) do
    # A per-call `model:` stands in for the endpoint's everywhere the body
    # depends on the model (the Anthropic sampling and thinking rules too).
    model = Keyword.get(opts, :model) || endpoint.model

    if BedrockConverse.converse?(endpoint, model),
      do: converse(endpoint, model, messages, opts),
      else: openai_chat_completion(endpoint, model, messages, opts)
  end

  defp openai_chat_completion(endpoint, model, messages, opts) do
    url = build_url(endpoint, "/chat/completions")
    headers = OpenRouterClient.build_headers_from_endpoint(endpoint)

    body =
      %{endpoint | model: model}
      |> build_chat_body(messages, opts)
      |> maybe_add_fallback_models(endpoint, model, Keyword.get(opts, :models))
      |> maybe_include_usage(endpoint)

    start_time = System.monotonic_time(:millisecond)
    label = call_label(endpoint, "completion")

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, body, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        response_body
        |> parse_success_response(start_time, opts, label)
        |> with_sent_params(body)

      {:ok, %{status_code: status, body: response_body}} ->
        status |> error_status(response_body, opts, label) |> with_sent_params(body)

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("#{label} transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  @doc false
  # What a failed call's log line starts with: the kind of call and, where
  # known, the endpoint's provider ("AI completion (anthropic) failed: 400").
  @spec call_label(map() | nil, String.t()) :: String.t()
  def call_label(%{provider: provider}, what) when is_binary(provider),
    do: "AI #{what} (#{Endpoint.base_provider(provider)})"

  def call_label(_endpoint, what), do: "AI #{what}"

  # Amazon Bedrock's Converse API (`PhoenixKitAI.Providers.BedrockConverse`):
  # the same limiter, retries and error vocabulary, the request and the
  # answer translated from and into the chat-completions shape.
  defp converse(endpoint, model, messages, opts) do
    with {:ok, body} <- BedrockConverse.request(model, messages, opts),
         do: post_converse(endpoint, model, body, opts)
  end

  defp post_converse(endpoint, model, body, opts) do
    url = BedrockConverse.url(endpoint, model)
    headers = BedrockConverse.headers(endpoint)
    start_time = System.monotonic_time(:millisecond)

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, body, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        parse_converse_response(response_body, model, start_time)

      {:ok, %{status_code: status, body: response_body}} ->
        converse_error(status, response_body, opts, call_label(endpoint, "completion"))

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning(
          "#{call_label(endpoint, "completion")} transport error: #{inspect(reason)}"
        )

        {:error, {:connection_error, reason}}
    end
  end

  defp parse_converse_response(response_body, model, start_time) do
    latency_ms = System.monotonic_time(:millisecond) - start_time

    case Json.decode(response_body) do
      {:ok, %{"output" => %{}} = answer} ->
        {:ok, answer |> BedrockConverse.response(model) |> Map.put("latency_ms", latency_ms)}

      {:ok, _other} ->
        {:error, :invalid_response_format}

      {:error, _} ->
        {:error, :invalid_json_response}
    end
  end

  # Bedrock's own status stays on the row and in the log; only the reason
  # is read from its words where the status alone misleads (a 403 about
  # the key, a 400 or 404 about the model id). The log line has the shape
  # of every other call's (`log_classified/4`).
  defp converse_error(status, response_body, opts, label) do
    case BedrockConverse.error(status, response_body) do
      {error_body, nil} ->
        error_status(status, error_body, opts, label)

      {error_body, reason} ->
        error = ProviderError.parse(error_body)
        result = {:error, reason}
        log_classified(result, status, error, label)
        :ok = ProviderError.note(status, error, result)
        result
    end
  end

  # Vision calls ask for safety refusals to be told apart (`safety_errors:
  # true`, set by the vision adapter): a 400/403/422 whose message reads as
  # one is `{:content_policy, message}`, as the image adapters report it,
  # so a caller can move to another model. Plain chat keeps the generic
  # mapping its callers (and their retry rules) rely on.
  defp error_status(status, response_body, opts, label) do
    if Keyword.get(opts, :safety_errors) == true,
      do: HTTP.error(status, response_body, label),
      else: handle_error_status(status, response_body, label)
  end

  defp parse_success_response(response_body, start_time, opts, label) do
    latency_ms = System.monotonic_time(:millisecond) - start_time

    case Json.decode(response_body) do
      # A provider error delivered with a 200 (OpenRouter does this for an
      # upstream timeout: `{"error": {"code": 504, ...}}`) is an error, not an
      # answer. Classified like the status it names, so it is logged as a
      # failed request and never stored by the request cache, where a retry
      # would replay it.
      #
      # An `error` with no answer beside it is an error whatever its shape
      # (no code, a string code, a bare message): stored as a success, the
      # request cache would replay it for its whole lifetime.
      #
      # So is one beside an empty answer (`"choices": []` or `"data": []`).
      {:ok, %{"error" => error} = response} when not is_nil(error) ->
        if no_answer?(response),
          do: error_in_body(error_code(error), response_body, opts, label),
          else: {:ok, Map.put(response, "latency_ms", latency_ms)}

      # The upstream failed partway (OpenRouter's `finish_reason: "error"`,
      # its error on the choice): what came is not the answer.
      {:ok, %{"choices" => [%{"finish_reason" => "error"} = choice | _]}} ->
        error_in_body(error_code(choice["error"]), response_body, opts, label)

      {:ok, response} when is_map(response) ->
        {:ok, Map.put(response, "latency_ms", latency_ms)}

      # JSON, but not an object (`[]`, `42`): no answer to read.
      {:ok, _other} ->
        {:error, :invalid_response_format}

      {:error, _} ->
        {:error, :invalid_json_response}
    end
  end

  # Only an integer that is an HTTP status counts as one: a provider's own
  # number (Z.ai's 1113) or an overlong one is a code, left to
  # `ProviderError`, and the answer reads as a bad gateway.
  defp no_answer?(response),
    do: Map.get(response, "choices") in [nil, []] and Map.get(response, "data") in [nil, []]

  defp error_code(%{"code" => code}) when is_integer(code) and code in 100..599, do: code
  defp error_code(_error), do: nil

  # A code the body names is classified like that status; an error without
  # one like a bad gateway (the provider passing on an upstream failure), so
  # the provider's words reach the row (`PhoenixKitAI.ProviderError`).
  defp error_in_body(code, body, opts, label) when is_integer(code),
    do: error_status(code, body, opts, label)

  defp error_in_body(nil, body, opts, label), do: error_status(502, body, opts, label)

  @doc """
  Whether a chat-shaped answer stopped at the output limit: the first
  choice's `finish_reason` is `"length"` (OpenAI's, OpenRouter's and most
  compatible providers' word for it) or `"max_tokens"` (Anthropic's).
  """
  @spec truncated?(map()) :: boolean()
  # Compared case-insensitively: Gemini's OpenAI-compatible surface
  # reports "MAX_TOKENS".
  def truncated?(%{"choices" => [%{"finish_reason" => reason} | _]}) when is_binary(reason),
    do: String.downcase(reason) in ["length", "max_tokens"]

  def truncated?(_response), do: false

  @doc """
  Whether a provider's filter stopped a chat-shaped answer: the first choice's
  `finish_reason` is `"content_filter"`, OpenAI's and OpenRouter's word for it.
  It comes with a 200, and with no text or with text cut short.
  """
  @spec filtered?(map()) :: boolean()
  def filtered?(%{"choices" => [%{"finish_reason" => reason} | _]}) when is_binary(reason),
    do: String.downcase(reason) == "content_filter"

  def filtered?(_response), do: false

  @doc false
  # Public for testability. Maps an HTTP status + response body to a
  # `{:error, reason}` tuple where `reason` is an atom or tagged tuple.
  # The body decides where the providers document that the status alone
  # misleads — money sent as a 429, say (`ProviderError`) — and what it
  # said is noted for the request row.
  # `label` names the call in the log line ("AI completion (openai) failed:
  # 503"; `call_label/2`).
  def handle_error_status(status, response_body, label \\ "AI call") do
    error = ProviderError.parse(response_body)

    result =
      case ProviderError.class(status, error) do
        nil -> status_error(status, error, label)
        class -> {:error, class}
      end

    log_classified(result, status, error, label)
    :ok = ProviderError.note(status, error, result)
    result
  end

  # One line for a refusal read as one of the module's classes (money, a
  # rate limit, a bad key, an unknown model), which `generic_error_status/3`
  # does not log: the status, the provider's code and the class, never its
  # words.
  defp log_classified({:error, {:missing_permission, _name}}, status, error, label),
    do: log_classified({:error, :missing_permission}, status, error, label)

  defp log_classified({:error, reason}, status, error, label) when is_atom(reason) do
    case ProviderError.code(status, error) do
      nil -> Logger.warning("#{label} failed: #{status}, read as #{reason}")
      code -> Logger.warning("#{label} failed: #{status} (#{code}), read as #{reason}")
    end
  end

  defp log_classified(_result, _status, _error, _label), do: :ok

  # The body's parsed error is threaded through, so a refusal decodes it
  # once, not once per mapping step.
  defp status_error(401, _error, _label), do: {:error, :invalid_api_key}
  defp status_error(402, _error, _label), do: {:error, :insufficient_credits}
  defp status_error(429, _error, _label), do: {:error, :rate_limited}

  # OpenRouter's answer to `provider.require_parameters` when no upstream
  # provider of the model takes every parameter sent. The model itself is
  # fine; the set of parameters is not. `chat_completion/3` fills in which
  # parameters were sent.
  defp status_error(404, error, label) do
    message = if is_binary(error && error["message"]), do: error["message"], else: ""

    if message =~ ~r/requested parameters/i do
      Logger.warning("#{label} failed: 404 - no provider for the requested parameters")

      {:error, {:no_provider_for_params, []}}
    else
      generic_error_status(404, error, label)
    end
  end

  defp status_error(status, error, label),
    do: generic_error_status(status, error, label)

  defp generic_error_status(status, error, label) do
    # The status and the provider's code (its error `type` where it names no
    # other), never its words: they can echo the request or a key. The
    # request row keeps them, trimmed and masked, behind the content gate
    # (`ProviderError`). The code is a short token checked for key shapes.
    if is_binary(error && error["message"]) do
      case ProviderError.code(status, error) do
        nil -> Logger.warning("#{label} failed: #{status}")
        code -> Logger.warning("#{label} failed: #{status} (#{code})")
      end
    else
      Logger.warning("#{label} failed: #{status} (no parsable error body)")
    end

    {:error, {:api_error, status}}
  end

  # The parameters a refused request carried, by name — what the error
  # reports, never their values. Only the ones an endpoint's settings put
  # there: the call's own tools and answer format, and what this module adds
  # itself (`usage`, `models`), are not something to remove from the endpoint.
  defp with_sent_params({:error, {:no_provider_for_params, _}}, body) do
    params =
      body
      |> Map.drop(
        ~w(model messages provider stream tools tool_choice parallel_tool_calls response_format
           usage models)
      )
      |> Map.keys()
      |> Enum.sort()

    {:error, {:no_provider_for_params, params}}
  end

  defp with_sent_params(result, _body), do: result

  @doc false
  # Whether chat goes to Anthropic (its OpenAI-compatible layer), which
  # takes parameters by its own rules — see `build_chat_body/3`.
  @spec anthropic?(Endpoint.t() | map()) :: boolean()
  def anthropic?(%{provider: provider} = endpoint) do
    Capabilities.catalogue_kind(base_provider(provider), Capabilities.resolved_base_url(endpoint)) ==
      :anthropic
  end

  defp base_provider(provider) when is_binary(provider), do: Endpoint.base_provider(provider)
  defp base_provider(provider), do: provider

  @doc """
  Makes an embeddings request to OpenRouter.

  ## Parameters

  - `endpoint` - The AI endpoint struct with API key and model
  - `input` - Text or list of texts to embed
  - `opts` - Additional options

  ## Options

  - `:dimensions` - Output dimensions (model-specific)
  - `:input_type` - Sent as `input_type` when a string (Gemini, Cohere,
    Voyage and Nvidia read it; see `PhoenixKitAI.EmbeddingConventions`)
  - `:encoding_format` - Sent as `encoding_format` when a string. With
    `"base64"` the vectors travel as base64 float32 and are decoded back to
    lists of floats here, so the caller sees the same shape either way
  - `:user` - Sent as `user` (the provider's end-user id) when a string
  - `:provider` - OpenRouter provider preferences (see
    `provider_preferences/2`); ignored on other providers

  ## Returns

  - `{:ok, response}` - Response with embeddings
  - `{:error, reason}` - Error atom or tagged tuple. See
    `PhoenixKitAI.Errors` for the full reason vocabulary and translation.
  """
  def embeddings(endpoint, input, opts \\ []) do
    url = build_url(endpoint, "/embeddings")
    headers = OpenRouterClient.build_headers_from_endpoint(endpoint)

    body =
      %{
        "model" => Keyword.get(opts, :model) || endpoint.model,
        "input" => input
      }
      |> maybe_add("dimensions", Keyword.get(opts, :dimensions))
      |> maybe_add("input_type", string_opt(opts, :input_type))
      |> maybe_add("encoding_format", string_opt(opts, :encoding_format))
      |> maybe_add("user", string_opt(opts, :user))
      |> put_provider_preferences(endpoint, opts)

    start_time = System.monotonic_time(:millisecond)
    label = call_label(endpoint, "embeddings")

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, body, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        response_body
        |> parse_success_response(start_time, [], label)
        |> decode_base64_embeddings()

      {:ok, %{status_code: status, body: response_body}} ->
        handle_error_status(status, response_body, label)

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("#{label} transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  @doc """
  Synthesizes speech from text via the provider's `/audio/speech` endpoint
  (OpenAI-compatible providers), xAI's own `POST /v1/tts` (a completely
  different request/response shape — see `xai_text_to_speech/3`), or
  ElevenLabs' `POST /v1/text-to-speech/{voice_id}`.

  xAI's is its **batch** REST endpoint — a single request, a complete
  audio file back in the response, no persistent connection. Suited to
  "generate once, cache, serve from your own storage" use cases (e.g. a
  language-learning app pre-rendering vocabulary audio). For live,
  low-latency streaming playback, use `Xai.Realtime` directly (what the
  Playground's "Streaming Voice (xAI)" panel does) — that path returns no
  cacheable file, just a stream of chunks meant for one immediate playback.

  ## Parameters

  - `endpoint` - The AI endpoint struct with API key and model
  - `text` - The text to synthesize
  - `opts` - Additional options

  ## Options

  - `:response_format` - Audio container/codec (default `"mp3"`)
  - `:voice` - Preset voice identifier (OpenRouter / OSS vLLM shape)
  - `:voice_id` - Saved/cloned voice id (Mistral hosted shape; also xAI's
    voice field — see `fetch_xai_voices/2` in `OpenRouterClient` for the
    list, e.g. `"eve"`). ElevenLabs requires a voice and takes either
    option: with none the answer is `{:error, :voice_required}` and nothing
    is sent
  - `:instructions` - Steering text for models that support it (e.g.
    `gpt-4o-mini-tts`'s accent/tone/pacing/language control). Only sent
    to models known to support it (the `gpt-4o*-tts` family); silently
    dropped otherwise. This is a real gate, not just documentation —
    some providers (Mistral's `voxtral-*-tts`) hard-fail the whole
    request with HTTP 422 on an unrecognized `instructions` field
    rather than ignoring it, so the module must not send it blindly.
  - `:language` - **xAI and ElevenLabs**, ignored by other providers. BCP-47
    code (`"en"`, `"pt-BR"`, ...) or `"auto"` for automatic detection.
    Defaults to `"auto"`. ElevenLabs is sent the language alone (`"pt"`),
    and nothing for its multilingual v2 models, which do not take one.
  - `:speed` - **xAI and ElevenLabs** (there `voice_settings.speed`,
    0.7 to 1.2).
  - `:sample_rate`, `:bit_rate` - **xAI only**, passed through to its
    `output_format` when present.
  - `:voice_settings` - **ElevenLabs only**: a map of `stability`,
    `similarity_boost`, `style`, `speed`, `use_speaker_boost`.
  - `:provider` - **OpenRouter only**: provider preferences of this call
    over the endpoint's (see `provider_preferences/2`).
  - `:seed` - **ElevenLabs only**: the same seed asks for the same reading.
  - `:with_timestamps` - **xAI and ElevenLabs**, ignored by other providers
    (neither Mistral's Voxtral TTS nor OpenAI's `/audio/speech` offer
    anything equivalent). When `true`, character-level timing data comes
    alongside the audio (see `Returns` below), at no extra cost.

  Only the voice option that is present is sent; the module stays
  provider-neutral and does not assume a field name.

  ## Returns

  - `{:ok, %{audio: binary(), format: String.t(), latency_ms: integer(),
    timestamps: [%{char:, start:, end:}] | nil}}` - `timestamps` is `nil`
    unless `:with_timestamps` was passed to an xAI or ElevenLabs endpoint and
    the response actually included them; `char` is a single input character,
    `start`/`end` its position in seconds as floats. Word boundaries
    aren't provided directly — derive them by splitting on whitespace.
  - `{:error, reason}` - Error atom or tagged tuple. See
    `PhoenixKitAI.Errors` for the full reason vocabulary and translation.
  """
  def text_to_speech(endpoint, text, opts \\ []) do
    cond do
      xai_provider?(endpoint.provider) -> xai_text_to_speech(endpoint, text, opts)
      openrouter_provider?(endpoint.provider) -> openrouter_text_to_speech(endpoint, text, opts)
      ElevenLabs.provider?(endpoint.provider) -> elevenlabs_text_to_speech(endpoint, text, opts)
      true -> generic_text_to_speech(endpoint, text, opts)
    end
  end

  defp openrouter_provider?(provider) when is_binary(provider),
    do: Endpoint.base_provider(provider) == "openrouter"

  defp openrouter_provider?(_provider), do: false

  # OpenRouter has no /audio/speech: its speaking models (openai/gpt-audio,
  # gpt-audio-mini) answer through chat with `modalities: ["text", "audio"]`,
  # and only streamed. The stream's audio pieces are 24 kHz mono 16-bit PCM,
  # wrapped here in a WAV header so a browser plays them; the model is told
  # to read the text, not answer it. The stream's `usage.cost` is the call's
  # cost (`:cost`), and what it said is `:transcript`.
  @openrouter_voice "alloy"
  @pcm_rate 24_000

  defp openrouter_text_to_speech(endpoint, text, opts) do
    url = build_url(endpoint, "/chat/completions")
    headers = OpenRouterClient.build_headers_from_endpoint(endpoint)
    voice = Keyword.get(opts, :voice) || Keyword.get(opts, :voice_id) || @openrouter_voice

    body =
      %{
        "model" => endpoint.model,
        "stream" => true,
        "modalities" => ["text", "audio"],
        "audio" => %{"voice" => voice, "format" => "pcm16"},
        "usage" => %{"include" => true},
        "messages" => speech_messages(text, opts)
      }
      |> put_provider_preferences(endpoint, opts)

    start_time = System.monotonic_time(:millisecond)
    label = call_label(endpoint, "speech")

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, body, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        stream_audio(response_body, start_time, label)

      {:ok, %{status_code: status, body: response_body}} ->
        handle_error_status(status, response_body, label)

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("TTS transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  # `answer: true`: the model answers the text in speech (the Lab's spoken
  # answers), the instructions as its system prompt; otherwise it reads the
  # text aloud as written.
  defp speech_messages(text, opts) do
    instructions = Keyword.get(opts, :instructions)

    system =
      if Keyword.get(opts, :answer) == true,
        do: if(is_binary(instructions) and String.trim(instructions) != "", do: instructions),
        else: read_aloud(instructions)

    if system,
      do: [%{"role" => "system", "content" => system}, %{"role" => "user", "content" => text}],
      else: [%{"role" => "user", "content" => text}]
  end

  defp read_aloud(instructions) do
    base =
      "Read the user's text aloud exactly as written, in its own language. " <>
        "Do not answer it, comment on it, or add or leave out anything."

    if is_binary(instructions) and String.trim(instructions) != "",
      do: base <> "\n\nHow to speak: " <> instructions,
      else: base
  end

  @doc false
  # The events of a streamed chat answer with audio: the PCM pieces, what was
  # said, the cost, or the error the stream carried.
  def stream_audio(body, start_time, label) when is_binary(body) do
    case Json.decode(body) do
      # An error answered whole, not streamed (no credits, a bad model), whatever
      # shape its value has (`error_code/1` classifies a non-map as a 502).
      {:ok, %{"error" => error}} ->
        error_in_body(error_code(error), body, [], label)

      _ ->
        stream_events(body, start_time, label)
    end
  end

  defp stream_events(body, start_time, label) do
    events =
      for line <- String.split(body, "\n"),
          "data: " <> json <- [String.trim_trailing(line)],
          json != "[DONE]",
          {:ok, %{} = event} <- [Json.decode(json)],
          do: event

    pieces =
      for %{"choices" => [%{"delta" => %{"audio" => %{} = audio}} | _]} <- events,
          do: audio

    # A piece that is not base64 (or not a string) spoils the clip: dropped,
    # the rest would play with a hole in it.
    decoded = Enum.map(pieces, &decode_piece(&1["data"]))
    pcm = if :error in decoded, do: "", else: IO.iodata_to_binary(decoded)

    error = Enum.find_value(events, & &1["error"])

    cond do
      # Also after some of the audio: a clip that stops halfway is no answer.
      # Any error event ends the stream, whatever shape its value has.
      not is_nil(error) ->
        error_in_body(error_code(error), JSON.encode!(%{"error" => error}), [], label)

      pcm != "" ->
        usage = extract_usage(%{"usage" => Enum.find_value(events, & &1["usage"]) || %{}})

        {:ok,
         %{
           audio: wav(pcm),
           format: "wav",
           latency_ms: System.monotonic_time(:millisecond) - start_time,
           timestamps: nil,
           transcript: Enum.map_join(pieces, &(&1["transcript"] || "")),
           cost: usage.cost,
           input_tokens: usage.prompt_tokens,
           output_tokens: usage.completion_tokens
         }}

      true ->
        {:error, :invalid_audio_response}
    end
  end

  defp decode_piece(nil), do: ""

  defp decode_piece(data) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> bytes
      :error -> :error
    end
  end

  defp decode_piece(_data), do: :error

  # A WAV header for 24 kHz mono 16-bit PCM.
  defp wav(pcm) do
    size = byte_size(pcm)

    <<"RIFF", size + 36::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      @pcm_rate::little-32, @pcm_rate * 2::little-32, 2::little-16, 16::little-16, "data",
      size::little-32, pcm::binary>>
  end

  defp xai_provider?(provider) when is_binary(provider) do
    Endpoint.base_provider(provider) == "xai"
  end

  defp xai_provider?(_provider), do: false

  defp generic_text_to_speech(endpoint, text, opts) do
    url = build_url(endpoint, "/audio/speech")
    headers = OpenRouterClient.build_headers_from_endpoint(endpoint)
    format = Keyword.get(opts, :response_format, "mp3")

    body =
      %{"model" => endpoint.model, "input" => text, "response_format" => format}
      |> maybe_add("voice", Keyword.get(opts, :voice))
      |> maybe_add("voice_id", Keyword.get(opts, :voice_id))
      |> maybe_add(
        "instructions",
        instructions_for(endpoint.model, Keyword.get(opts, :instructions))
      )

    start_time = System.monotonic_time(:millisecond)
    label = call_label(endpoint, "speech")

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, body, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        decode_audio(response_body, format, start_time, label)

      {:ok, %{status_code: status, body: response_body}} ->
        handle_error_status(status, response_body, label)

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("TTS transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  # Synthesizes speech via xAI's synchronous POST /v1/tts — a single
  # request, a complete audio file back, no WebSocket. Not the same
  # endpoint Xai.Realtime.connect_tts/1 streams from, and not a variant
  # of generic_text_to_speech/2 — text/voice_id/language fields
  # (language required by xAI, defaulted to "auto" here) and a nested
  # output_format request body, matching neither the OpenAI-compatible
  # request shape. The response, despite xAI's own docs describing a
  # `{"audio": <base64>, "content_type", "duration"}` envelope, comes
  # back on the live API as the raw audio bytes directly (confirmed
  # against a real endpoint) — see `decode_xai_audio/3`.
  defp xai_text_to_speech(endpoint, text, opts) do
    base = endpoint.base_url || Endpoint.default_base_url("xai")
    url = "#{String.trim_trailing(base, "/")}/tts"
    headers = OpenRouterClient.build_headers_from_endpoint(endpoint)
    format = Keyword.get(opts, :response_format, "mp3")

    body =
      %{"text" => text, "language" => Keyword.get(opts, :language, "auto")}
      |> maybe_add("voice_id", Keyword.get(opts, :voice_id) || Keyword.get(opts, :voice))
      |> maybe_add("output_format", xai_output_format(format, opts))
      |> maybe_add("speed", Keyword.get(opts, :speed))
      |> maybe_add("with_timestamps", Keyword.get(opts, :with_timestamps))

    start_time = System.monotonic_time(:millisecond)

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, body, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        decode_xai_audio(response_body, format, start_time)

      {:ok, %{status_code: status, body: response_body}} ->
        handle_error_status(status, response_body, call_label(endpoint, "speech"))

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("xAI TTS transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  # ElevenLabs: the voice in the path, the key in `xi-api-key`, the audio back
  # as raw bytes — or, with timestamps, base64 in JSON from an endpoint of its
  # own. What is sent and how it is read: `Providers.ElevenLabs`.
  defp elevenlabs_text_to_speech(endpoint, text, opts) do
    with {:ok, request} <- ElevenLabs.speech_request(endpoint, text, opts),
         do: post_elevenlabs_speech(endpoint, request, opts)
  end

  defp post_elevenlabs_speech(endpoint, request, opts) do
    url = build_url(endpoint, request.path)
    headers = endpoint |> OpenRouterClient.resolve_api_key() |> ElevenLabs.headers()
    start_time = System.monotonic_time(:millisecond)

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, request.body, opts) end) do
      {:ok, %{status_code: 200, body: body} = response} ->
        elevenlabs_result(body, response[:headers], request.format, opts, start_time)

      {:ok, %{status_code: status, body: body}} ->
        handle_error_status(status, body, call_label(endpoint, "speech"))

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("ElevenLabs TTS transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  defp elevenlabs_result(body, headers, format, opts, start_time) do
    with {:ok, audio, timestamps} <-
           ElevenLabs.decode_speech(body, ElevenLabs.timestamps?(opts)) do
      {:ok,
       %{
         audio: audio,
         format: format,
         latency_ms: System.monotonic_time(:millisecond) - start_time,
         timestamps: timestamps,
         credits: ElevenLabs.credits(headers)
       }}
    end
  end

  defp xai_output_format(codec, opts) do
    %{}
    |> maybe_add("codec", codec)
    |> maybe_add("sample_rate", Keyword.get(opts, :sample_rate))
    |> maybe_add("bit_rate", Keyword.get(opts, :bit_rate))
  end

  # xAI's docs describe `{"audio": <base64>, "content_type", "duration"}`,
  # but the live API returns the raw audio bytes directly (verified against
  # a real endpoint: status 200, body starting with an MP3 frame-sync byte,
  # not JSON) — *unless* `with_timestamps: true` was requested, in which case
  # it genuinely does return that JSON envelope (now also carrying
  # "audio_timestamps"), since there'd be nowhere else to put the timing data.
  # Fall back to raw-binary only when the body fails to parse as JSON at all —
  # unlike `decode_audio/3`'s broader "any non-matching JSON shape" fallback,
  # this stays narrow on purpose: a body that *is* valid JSON but missing/null
  # `"audio"` is a real error response, not an audio file, and must still
  # surface as `:invalid_audio_response` rather than being handed back as
  # bogus "audio" bytes (the JSON text itself).
  defp decode_xai_audio(response_body, format, start_time) do
    latency_ms = System.monotonic_time(:millisecond) - start_time

    {audio, timestamps} =
      case Json.decode(response_body) do
        {:ok, %{"audio" => b64} = json} when is_binary(b64) ->
          bytes =
            case Base.decode64(b64) do
              {:ok, bytes} -> bytes
              :error -> nil
            end

          {bytes, parse_xai_timestamps(json["audio_timestamps"])}

        {:ok, _other_json} ->
          {nil, nil}

        {:error, _} ->
          # Not JSON at all → assume raw binary audio body (never has
          # timestamps — that shape only exists when with_timestamps forced
          # the JSON envelope in the first place).
          {response_body, nil}
      end

    case audio do
      bytes when is_binary(bytes) and byte_size(bytes) > 0 ->
        {:ok, %{audio: bytes, format: format, latency_ms: latency_ms, timestamps: timestamps}}

      _ ->
        {:error, :invalid_audio_response}
    end
  end

  # "graph_chars"/"graph_times" are parallel arrays (every input character, in
  # order, paired with a [start, end] in seconds) — zipped once here into a flat
  # list of maps so every caller doesn't have to redo it. `nil` when
  # with_timestamps wasn't requested (no "audio_timestamps" key at all) or the
  # response doesn't match the documented shape.
  defp parse_xai_timestamps(%{"graph_chars" => chars, "graph_times" => times})
       when is_list(chars) and is_list(times) and length(chars) == length(times) do
    Enum.zip(chars, times)
    |> Enum.map(fn
      {char, [start_t, end_t]} -> %{char: char, start: start_t, end: end_t}
      {char, _other} -> %{char: char, start: nil, end: nil}
    end)
  end

  defp parse_xai_timestamps(_), do: nil

  # Gate `instructions` on the model, not the provider: OpenAI's own
  # `tts-1` / `tts-1-hd` predate steering and don't accept the field
  # either, so a provider-level allowlist would still send it to those.
  # Default to "unsupported" for anything else — sending the field to a
  # model that rejects it is a hard 422 (Mistral's `voxtral-*-tts`),
  # while dropping it for a model that would have accepted it just loses
  # a pronunciation/tone hint. The safer failure mode wins.
  defp instructions_for(model, instructions)
       when is_binary(instructions) and instructions != "" do
    if supports_instructions?(model) do
      instructions
    else
      Logger.debug(
        "TTS instructions dropped: model #{inspect(model)} is not known to support steering"
      )

      nil
    end
  end

  defp instructions_for(_model, _instructions), do: nil

  # OpenAI publishes dated snapshots of this family too (e.g.
  # `gpt-4o-mini-tts-2025-12-15`) — the trailing `-YYYY-MM-DD` is optional so a
  # pinned snapshot still matches, not just the bare model name.
  defp supports_instructions?(model) when is_binary(model) do
    model
    |> String.split("/")
    |> List.last()
    |> then(&Regex.match?(~r/^gpt-4o.*-tts(-\d{4}-\d{2}-\d{2})?$/, &1))
  end

  defp supports_instructions?(_model), do: false

  # The provider may return either base64 JSON (`{"audio_data": "..."}`,
  # Mistral hosted) or a raw binary audio body (OpenRouter / OSS vLLM).
  # `http_post/3` re-encodes a decoded JSON map back to a string and
  # passes a binary body through `to_string/1` unchanged, so try the
  # JSON-with-base64 shape first and fall back to raw bytes.
  defp decode_audio(response_body, format, start_time, label) do
    case Json.decode(response_body) do
      # A provider error delivered with a 200, as on chat: it is not audio.
      {:ok, %{"error" => error} = body}
      when not is_nil(error) and not is_map_key(body, "audio_data") ->
        error_in_body(error_code(error), response_body, [], label)

      decoded ->
        audio_answer(decoded, response_body, format, start_time)
    end
  end

  defp audio_answer(decoded, response_body, format, start_time) do
    latency_ms = System.monotonic_time(:millisecond) - start_time

    audio =
      case decoded do
        {:ok, %{"audio_data" => b64}} when is_binary(b64) ->
          case Base.decode64(b64) do
            {:ok, bytes} -> bytes
            :error -> nil
          end

        # A JSON object with no audio in it (`{"detail": "model
        # overloaded"}`) is no clip: returned as one, its text would be
        # played, logged as a success and cached.
        {:ok, %{}} ->
          nil

        _ ->
          # Not JSON → raw binary audio body.
          response_body
      end

    case audio do
      bytes when is_binary(bytes) and byte_size(bytes) > 0 ->
        # Neither Mistral's nor OpenAI's /audio/speech has any equivalent to xAI's
        # with_timestamps — always nil here, never omitted, so a caller can safely
        # read result.timestamps regardless of which provider answered.
        {:ok, %{audio: bytes, format: format, latency_ms: latency_ms, timestamps: nil}}

      _ ->
        {:error, :invalid_audio_response}
    end
  end

  @doc """
  Speech to text through `<base_url>/audio/transcriptions`, OpenAI's shape
  (also Groq's, Mistral's and other OpenAI-compatible APIs'): a multipart
  form with the audio as `file`, the `model`, and `prompt`, `language` and
  `temperature` when given. Mistral is never sent `prompt` (it refuses
  fields it does not know). An OpenRouter endpoint's provider preferences go
  along as the `provider` field (`provider_preferences/3`). Same timeout,
  retries and concurrency slot as chat.

  `audio` is a `PhoenixKitAI.Transcription.audio()`. Returns `{:ok, %{text,
  language, duration, usage, latency_ms, model}}`; `usage` has
  `prompt_tokens` / `completion_tokens` / `total_tokens` where the provider
  counts tokens (`gpt-4o-transcribe`, Mistral) and `seconds` where it
  counts time (`whisper-1`).
  """
  @spec transcription(Endpoint.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def transcription(endpoint, audio, opts \\ []) do
    url = build_url(endpoint, "/audio/transcriptions")
    model = Keyword.get(opts, :model) || endpoint.model

    # Req sets the multipart content type; the JSON one would win over it.
    headers =
      endpoint
      |> OpenRouterClient.build_headers_from_endpoint()
      |> Enum.reject(fn {name, _} -> String.downcase(name) == "content-type" end)

    prompt =
      if Endpoint.base_provider(endpoint.provider || "") == "mistral",
        do: nil,
        else: opts[:prompt]

    form =
      [
        {"model", model},
        {"file",
         {audio.data, filename: "audio." <> audio.format, content_type: audio.content_type}}
      ]
      |> add_field("prompt", prompt)
      |> add_field("language", opts[:language])
      |> add_field("temperature", opts[:temperature])
      |> add_field("provider", provider_field(endpoint, opts))

    start_time = System.monotonic_time(:millisecond)

    case Limiter.run(endpoint, opts, fn -> http_post(url, headers, {:multipart, form}, opts) end) do
      {:ok, %{status_code: 200, body: response_body}} ->
        parse_transcription(response_body, start_time, model)

      {:ok, %{status_code: status, body: response_body}} ->
        handle_error_status(status, response_body, call_label(endpoint, "transcription"))

      {:error, reason} when reason in [:concurrency_limit_timeout, :concurrency_queue_full] ->
        {:error, reason}

      {:error, :timeout} ->
        {:error, :request_timeout}

      {:error, reason} ->
        Logger.warning("Transcription transport error: #{inspect(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  # In a multipart form OpenRouter takes the `provider` object as JSON text.
  defp provider_field(endpoint, opts) do
    case provider_preferences(endpoint, opts, :transcriptions) do
      prefs when map_size(prefs) == 0 -> nil
      prefs -> JSON.encode!(prefs)
    end
  end

  defp add_field(form, _name, nil), do: form
  defp add_field(form, _name, ""), do: form
  defp add_field(form, name, value), do: form ++ [{name, to_string(value)}]

  defp parse_transcription(response_body, start_time, model) do
    latency_ms = System.monotonic_time(:millisecond) - start_time

    case Json.decode(response_body) do
      {:ok, %{"text" => text} = json} when is_binary(text) ->
        {:ok,
         %{
           text: text,
           language: json["language"],
           duration: if(is_number(json["duration"]), do: json["duration"] * 1.0),
           usage: transcription_usage(json["usage"]),
           latency_ms: latency_ms,
           model: json["model"] || model
         }}

      {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
        {:error, :invalid_response_format}

      # A plain-text body (`response_format: "text"` from a host's provider
      # default) is the words themselves, also when they read as JSON ("42");
      # an empty one is no speech.
      _ when is_binary(response_body) ->
        {:ok,
         %{
           text: response_body,
           language: nil,
           duration: nil,
           usage: %{},
           latency_ms: latency_ms,
           model: model
         }}

      _ ->
        {:error, :invalid_response_format}
    end
  end

  # OpenAI: `{"type": "tokens", "input_tokens", "output_tokens",
  # "total_tokens"}` or `{"type": "duration", "seconds"}`; Mistral:
  # `prompt_tokens` / `completion_tokens` / `total_tokens` /
  # `prompt_audio_seconds`.
  defp transcription_usage(usage) when is_map(usage) do
    input = usage["input_tokens"] || usage["prompt_tokens"]
    output = usage["output_tokens"] || usage["completion_tokens"]

    %{}
    |> maybe_add(:prompt_tokens, integer(input))
    |> maybe_add(:completion_tokens, integer(output))
    |> maybe_add(
      :total_tokens,
      integer(usage["total_tokens"]) || sum(integer(input), integer(output))
    )
    |> maybe_add(:seconds, seconds(usage["seconds"] || usage["prompt_audio_seconds"]))
    |> maybe_add(:cost, reported_cost(usage))
  end

  defp transcription_usage(_usage), do: %{}

  defp seconds(value) when is_number(value), do: value * 1.0
  defp seconds(_value), do: nil

  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: nil

  defp sum(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp sum(_a, _b), do: nil

  @doc """
  Generates image(s) from a text prompt through the endpoint's adapter
  (`PhoenixKitAI.Provider.for_endpoint/1`): OpenRouter's `POST /images`
  (its chat path with `transport: :chat`), everyone else's
  `POST /images/generations`. A URL answer is fetched into `:data` unless
  `fetch_outputs: false`.

  ## Options

  - `:n` - Number of images to generate (default 1; provider-limited —
    e.g. DALL-E 3 only supports 1)
  - `:response_format` - `"url"` or `"b64_json"` (DALL-E 2/3 only — GPT
    image models always return `b64_json` regardless; xAI honors it)
  - `:size` - Pixel dimensions, e.g. `"1024x1024"` (OpenAI / DALL-E / GPT
    image models)
  - `:quality` - `"standard"`/`"hd"` (DALL-E 3) or `"low"`/`"medium"`/`"high"`
    (GPT image models)
  - `:style` - `"vivid"`/`"natural"` (DALL-E 3 only)
  - `:background`, `:output_format` - GPT image models only
  - `:aspect_ratio` - e.g. `"16:9"` (**xAI only**)
  - `:resolution` - `"1k"` or `"2k"` (**xAI only**)

  Only options the caller passes are sent — the module stays
  provider-neutral and does not assume which fields a given model
  supports.

  ## Returns

  - `{:ok, %{images: [%{url: String.t() | nil, data: binary() | nil}], latency_ms: integer()}}` —
    `data` is the decoded bytes when the provider returned `b64_json`;
    `url` is the provider's URL when it returned one instead (DALL-E's
    default, valid ~60 minutes). Never both nil for a successfully
    decoded entry.
  - `{:error, reason}` - Error atom or tagged tuple. See
    `PhoenixKitAI.Errors` for the full reason vocabulary and translation.
  """
  @spec generate_image(Endpoint.t(), String.t(), keyword()) ::
          {:ok, Provider.image_result()} | {:error, term()}
  def generate_image(endpoint, prompt, opts \\ []) do
    adapter = Provider.for_endpoint(endpoint)
    options = Images.options(endpoint, opts)

    with {:ok, result} <- adapter.image_generate(endpoint, prompt, options),
         {:ok, result} <- Images.fetch_outputs(result, opts) do
      {:ok, Map.put_new(result, :model, options[:model] || endpoint.model)}
    end
  end

  @doc """
  Edits or restyles one or more input images according to `prompt`,
  through the endpoint's `PhoenixKitAI.Provider` adapter:

    * OpenRouter — `POST /images` with `input_references` (the unified
      Images API; `transport: :chat` keeps the chat-completions path)
    * xAI — `POST /images/edits` as JSON
    * OpenAI — `POST /images/edits` as multipart
    * anything else — `POST /chat/completions` with `image_url` parts

  `images` is a non-empty list of raw bytes, `%{data:, content_type:}`
  maps, `%{url:}` maps or bare `data:` / `http(s):` strings
  (`PhoenixKitAI.Images.normalize_inputs/1`). Bytes are inlined; never
  hand a provider a permanent URL it could cache. The image to change
  goes first, references after it.

  `opts` are the canonical options of `PhoenixKitAI.Images` —
  `:aspect_ratio`, `:resolution`, `:size`, `:quality`, `:background`,
  `:output_format`, `:output_compression`, `:n`, `:seed` — plus `:model`,
  `:transport`, `:provider_options`, and the legacy `:image_config`
  passthrough for the chat path. They are sent as given; use
  `PhoenixKitAI.Images.process/4` to have them fitted to the model.

  Returns `{:ok, %{images: [%{data, url, content_type}], text, usage,
  latency_ms, model}}`; a prose-only answer is
  `{:error, {:no_image_in_response, text}}`.
  """
  @spec edit_image(Endpoint.t(), String.t(), [PhoenixKitAI.Images.input()], keyword()) ::
          {:ok, Provider.image_result()} | {:error, term()}
  def edit_image(endpoint, prompt, images, opts \\ [])

  def edit_image(_endpoint, _prompt, [], _opts), do: {:error, :empty_input}

  def edit_image(endpoint, prompt, images, opts) when is_binary(prompt) and is_list(images) do
    adapter = Provider.for_endpoint(endpoint)
    options = Images.options(endpoint, opts)

    with {:ok, refs} <- Images.normalize_inputs(images, opts),
         {:ok, options} <- Images.normalize_mask(options, opts[:mask], opts),
         {:ok, result} <- adapter.image_edit(endpoint, prompt, refs, options),
         {:ok, result} <- Images.fetch_outputs(result, opts) do
      {:ok, Map.put_new(result, :model, options[:model] || endpoint.model)}
    end
  end

  @doc false
  # Public for tests. Splits a data URL into bytes + MIME type; passes an
  # http(s) URL through with no bytes.
  def decode_image_url("data:" <> rest) do
    with [meta, payload] <- String.split(rest, ",", parts: 2),
         {:ok, bytes} <- decode_data_payload(meta, payload) do
      content_type = meta |> String.split(";") |> List.first()
      %{data: bytes, url: nil, content_type: if(content_type == "", do: nil, else: content_type)}
    else
      _ -> %{data: nil, url: nil, content_type: nil}
    end
  end

  def decode_image_url(url) when is_binary(url), do: %{data: nil, url: url, content_type: nil}

  defp decode_data_payload(meta, payload) do
    if String.contains?(meta, ";base64"),
      do: Base.decode64(payload, ignore: :whitespace),
      else: {:ok, URI.decode(payload)}
  end

  @doc """
  Extracts the text content from a chat completion response.

  A `content` sent as a list of parts (Mistral's Magistral models answer
  `[%{"type" => "thinking", ...}, %{"type" => "text", "text" => "Paris"}]`)
  comes back as the text of its text parts, joined; the thinking parts are
  left out, as `extract_reasoning/1` reads them.
  """
  def extract_content(response) do
    case response do
      %{"choices" => [%{"message" => %{"content" => content}} | _]} when is_list(content) ->
        {:ok, content_text(content)}

      %{"choices" => [%{"message" => %{"content" => content}} | _]} ->
        {:ok, content}

      # Some providers leave `content` out of a tool-calling answer.
      %{"choices" => [%{"message" => %{"tool_calls" => [_ | _]}} | _]} ->
        {:ok, nil}

      %{"choices" => []} ->
        {:error, :no_choices_in_response}

      _ ->
        {:error, :invalid_response_format}
    end
  end

  @doc false
  # The text of a list of content parts: the `"text"` of each text part
  # (`"text"` / `"output_text"`), in order. A list with no text part is nil,
  # as a missing `content` is.
  @spec content_text(list()) :: String.t() | nil
  def content_text(parts) when is_list(parts) do
    case for(
           %{"type" => type, "text" => text} <- parts,
           type in ["text", "output_text"] and is_binary(text),
           do: text
         ) do
      [] -> nil
      texts -> Enum.join(texts)
    end
  end

  @doc """
  Extracts the tool calls the model asked for from a chat completion response
  (`choices[0].message.tool_calls`), as the provider sent them:

      [%{"id" => "call_1", "type" => "function",
         "function" => %{"name" => "get_order", "arguments" => "{\\"number\\":\\"A-1\\"}"}}]

  `arguments` stays the JSON string the model wrote; decoding it is the
  caller's job. Returns `[]` when the model called nothing or the response
  has no such shape.
  """
  @spec extract_tool_calls(term()) :: [map()]
  def extract_tool_calls(%{
        "choices" => [%{"message" => %{"tool_calls" => [_ | _] = calls}} | _]
      }),
      do: calls

  def extract_tool_calls(_response), do: []

  @doc """
  Extracts the reasoning / chain-of-thought from a chat completion response,
  for reasoning models (DeepSeek-R1, Mistral Magistral, OpenAI o-series, etc.).

  Different providers put the chain-of-thought in different fields:
  - OpenRouter (and most providers it proxies): `message.reasoning`
  - DeepSeek native API: `message.reasoning_content`
  - Some providers may use `message.thinking`

  Returns the first non-empty string found, or `nil` if no reasoning is
  present (i.e. for non-reasoning models or when the operator opted out
  of returning reasoning via `reasoning_exclude: true`).

  ## `reasoning_exclude: true` and buggy providers

  The endpoint's `reasoning_exclude` flag controls the REQUEST payload —
  it tells the provider not to send reasoning back. A correctly-behaving
  provider then returns a response without any of the three reasoning
  fields and `extract_reasoning/1` returns `nil`.

  A buggy provider (or one that doesn't honour the flag) might still
  include reasoning. We deliberately extract it anyway rather than
  gating the response-side capture on `reasoning_exclude` — the
  reasoning in `metadata.response_reasoning` then doubles as a
  breadcrumb that lets operators correlate "request asked for no
  reasoning but provider sent it anyway" against a specific provider
  + model + request id (PR #6 review finding #9). PII / data-retention
  concerns are covered by the `capture_request_content?/0`
  application-config gate — when content capture is off, the
  `response_reasoning` metadata is dropped too.

  If you specifically want "discard reasoning when `reasoning_exclude:
  true` regardless of what the provider sent", that's a separate
  faithfulness-mode opt the caller would have to set on top of this
  helper. The helper itself stays transparent.
  """
  @spec extract_reasoning(map()) :: String.t() | nil
  def extract_reasoning(response) do
    case response do
      %{"choices" => [%{"message" => message} | _]} when is_map(message) ->
        first_present_string(message, ["reasoning", "reasoning_content", "thinking"]) ||
          thinking_parts(message["content"])

      _ ->
        nil
    end
  end

  # Magistral's `thinking` content parts: `"thinking"` is a string or a list
  # of text parts.
  defp thinking_parts(parts) when is_list(parts) do
    texts =
      for %{"type" => "thinking", "thinking" => thinking} <- parts,
          text <- List.wrap(thinking),
          text = if(is_map(text), do: text["text"], else: text),
          is_binary(text) and text != "",
          do: text

    if texts == [], do: nil, else: Enum.join(texts, "\n")
  end

  defp thinking_parts(_content), do: nil

  defp first_present_string(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(map, key) do
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end
    end)
  end

  @doc """
  Extracts usage information from a response.

  Returns a map with token counts and cost (if available from OpenRouter).
  `cost` is what the provider reported, in US dollars, as a `Decimal` — a
  JSON float read through its shortest decimal form, so `3.0e-5` is exactly
  `0.00003` and a short embedding at $0.00000004 keeps its cost. Not rounded
  here: `PhoenixKitAI.CallCost` rounds a call's cost once.
  """
  def extract_usage(%{"usage" => usage}) when is_map(usage) do
    %{
      # `input_tokens` / `output_tokens`: OpenAI's image API names them so.
      prompt_tokens: usage["prompt_tokens"] || usage["input_tokens"] || 0,
      completion_tokens: usage["completion_tokens"] || usage["output_tokens"] || 0,
      total_tokens: usage["total_tokens"] || 0,
      cost: reported_cost(usage)
    }
    |> maybe_add(:byok, byok(usage))
  end

  def extract_usage(_response) do
    %{prompt_tokens: 0, completion_tokens: 0, total_tokens: 0, cost: nil}
  end

  @doc """
  The reasoning tokens an answer reports
  (`usage.completion_tokens_details.reasoning_tokens`, OpenAI and OpenRouter);
  0 when the provider does not say.
  """
  @spec extract_reasoning_tokens(map()) :: non_neg_integer()
  def extract_reasoning_tokens(%{
        "usage" => %{"completion_tokens_details" => %{"reasoning_tokens" => n}}
      })
      when is_integer(n) and n > 0,
      do: n

  def extract_reasoning_tokens(_response), do: 0

  @doc """
  Whether a chat answer has nothing in it: no text (or only whitespace) and
  no tool calls. Some upstream providers answer 200 with an empty message
  when they fail; `PhoenixKitAI.complete/3`'s `retry_on: [:empty]` and
  `require_content: true` use this.
  """
  @spec empty_answer?(map()) :: boolean()
  def empty_answer?(response) when is_map(response) do
    text =
      case extract_content(response) do
        {:ok, text} when is_binary(text) -> String.trim(text)
        _ -> ""
      end

    text == "" and extract_tool_calls(response) == []
  end

  def empty_answer?(_response), do: true

  @doc "The upstream provider OpenRouter routed the call to (`response[\"provider\"]`), or nil."
  @spec answered_provider(map()) :: String.t() | nil
  def answered_provider(%{"provider" => provider}) when is_binary(provider) and provider != "",
    do: provider

  def answered_provider(_response), do: nil

  # What the call cost the site. On an OpenRouter BYOK call (the site's own
  # provider key, `is_byok: true`) `cost` is only OpenRouter's fee, "the
  # total amount charged to your account", and the provider bills the key
  # for the inference itself: `cost_details.upstream_inference_cost`, "the
  # actual cost charged by the upstream AI provider"
  # (https://openrouter.ai/docs/use-cases/usage-accounting). Both are spent,
  # so both are counted. Without `is_byok` the upstream figure is already in
  # `cost` (OpenRouter's own example shows them equal) and is not added.
  defp reported_cost(%{"is_byok" => true, "cost_details" => %{} = details} = usage) do
    fee = parse_cost(usage["cost"] || usage["total_cost"])

    case parse_cost(details["upstream_inference_cost"]) do
      nil -> fee
      upstream -> Decimal.add(fee || Decimal.new(0), upstream)
    end
  end

  defp reported_cost(usage), do: parse_cost(usage["cost"] || usage["total_cost"])

  # A BYOK call's two parts, for the row (`byok` in its metadata): OpenRouter's
  # fee and the provider's charge. `upstream` nil when OpenRouter did not
  # report it: the row's cost is then the fee alone, and says so.
  defp byok(%{"is_byok" => true} = usage) do
    upstream =
      case usage["cost_details"] do
        %{} = details -> parse_cost(details["upstream_inference_cost"])
        _ -> nil
      end

    %{
      fee: money_text(parse_cost(usage["cost"] || usage["total_cost"])),
      upstream: money_text(upstream)
    }
  end

  defp byok(_usage), do: nil

  defp money_text(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp money_text(nil), do: nil

  # A cost the provider sent: a number (or a decimal string), never negative.
  defp parse_cost(cost) when is_number(cost) or is_binary(cost) do
    case PhoenixKitAI.Money.to_decimal(cost) do
      {:ok, decimal} -> if Decimal.negative?(decimal), do: nil, else: decimal
      :error -> nil
    end
  end

  defp parse_cost(_), do: nil

  @doc false
  # A message as it goes over the wire and into the usage log, string keys
  # either way. `role` and `content` always; the tool fields only where the
  # protocol has them and only when present, so a message without them
  # encodes exactly as it always did: `tool_calls` on `assistant`,
  # `tool_call_id` and `name` on `tool`. `content` may be nil (an assistant
  # message that only calls tools).
  def normalize_message(msg) do
    role = to_string(msg[:role] || msg["role"])

    %{"role" => role, "content" => msg[:content] || msg["content"]}
    |> put_tool_fields(role, msg)
  end

  defp put_tool_fields(message, "assistant", msg),
    do: maybe_add(message, "tool_calls", msg[:tool_calls] || msg["tool_calls"])

  defp put_tool_fields(message, "tool", msg) do
    message
    |> maybe_add("tool_call_id", msg[:tool_call_id] || msg["tool_call_id"])
    |> maybe_add("name", msg[:name] || msg["name"])
  end

  defp put_tool_fields(message, _role, _msg), do: message

  # Private functions

  defp build_chat_body(endpoint, messages, opts) do
    normalized_messages = Enum.map(messages, &normalize_message/1)

    %{
      "model" => endpoint.model,
      "messages" => normalized_messages
    }
    |> maybe_add("temperature", Keyword.get(opts, :temperature))
    |> maybe_add("max_tokens", Keyword.get(opts, :max_tokens))
    |> maybe_add("top_p", Keyword.get(opts, :top_p))
    |> maybe_add("top_k", Keyword.get(opts, :top_k))
    |> maybe_add("frequency_penalty", Keyword.get(opts, :frequency_penalty))
    |> maybe_add("presence_penalty", Keyword.get(opts, :presence_penalty))
    |> maybe_add("repetition_penalty", Keyword.get(opts, :repetition_penalty))
    |> maybe_add("stop", Keyword.get(opts, :stop))
    |> maybe_add("seed", Keyword.get(opts, :seed))
    |> maybe_add("stream", Keyword.get(opts, :stream))
    |> maybe_add("response_format", Keyword.get(opts, :response_format))
    |> maybe_add("tools", Keyword.get(opts, :tools))
    |> maybe_add("tool_choice", Keyword.get(opts, :tool_choice))
    |> maybe_add("parallel_tool_calls", Keyword.get(opts, :parallel_tool_calls))
    |> maybe_add_reasoning(opts)
    |> put_provider_preferences(endpoint, opts)
    |> provider_rules(endpoint)
  end

  @doc """
  The OpenRouter `provider` object a call sends, whatever it asks for (chat,
  embeddings, speech, transcription; pictures through
  `PhoenixKitAI.Providers.OpenRouter`, where the call's part is
  `provider_routing:`): the
  endpoint's `provider_settings["provider_preferences"]`, then the call's
  `provider:` over it (a map or keyword list, e.g. `%{order: ["deepinfra"],
  allow_fallbacks: false}`, `%{only: [...]}`, `%{sort: "price"}`,
  `%{quantizations: ["fp8"]}`, `%{ignore: [...]}`), both only on an
  OpenRouter endpoint; and `require_parameters: true` when the call-time
  guard set `:require_parameters`, which wins over either. Each of the
  call's keys replaces the endpoint's, except the endpoint's restrictions,
  which a call cannot lift: `ignore` is both lists together, `only` the
  providers both allow, and the endpoint's `zdr: true`, `tee: true`,
  `enforce_distillable_text: true`, `data_collection: "deny"`,
  `allow_fallbacks: false`, `require_parameters: true` and lower
  `max_price` prices hold.

  Chat, speech and pictures made over chat are chat requests, and like
  embeddings take the whole object. OpenRouter's images and transcriptions
  APIs list fewer keys and are sent only those (`provider_preferences/3`).

  Keys may be atoms or strings. A value that cannot be sent as JSON (a
  tuple, a pid) is left out with a warning, and anything that is not a map
  or keyword list is ignored with a warning — a preference never fails the
  call. Returns `%{}` when there is nothing to send.
  """
  @spec provider_preferences(map(), keyword()) :: map()
  def provider_preferences(endpoint, opts) do
    prefs =
      if Endpoint.openrouter?(endpoint) do
        endpoint
        |> endpoint_provider_preferences()
        |> Map.merge(
          json_preferences(Keyword.get(opts, :provider), "provider"),
          &merge_preference/3
        )
      else
        %{}
      end

    # Set by the call-time guard for a call with a hard requirement on
    # OpenRouter: route only to upstream providers that take every parameter.
    if Keyword.get(opts, :require_parameters) == true,
      do: Map.put(prefs, "require_parameters", true),
      else: prefs
  end

  # The keys OpenRouter's schema lists for the APIs that take fewer than chat.
  @api_preferences %{
    images: ~w(allow_fallbacks data_collection ignore only options order sort zdr),
    transcriptions: ~w(allow_fallbacks data_collection ignore only options order zdr)
  }

  @doc """
  `provider_preferences/2` for one of OpenRouter's APIs: `:chat` (embeddings
  too) takes every key, `:images` and `:transcriptions` only those its
  schema lists. `zdr`, `data_collection`, `ignore`, `only`, `order` and
  `allow_fallbacks` go to all of them; `max_price`, `quantizations`,
  `require_parameters`, `tee` and `enforce_distillable_text` do not go to
  these two (nor `sort` to `:transcriptions`), so they do not hold there.
  """
  @spec provider_preferences(map(), keyword(), :chat | :images | :transcriptions) :: map()
  def provider_preferences(endpoint, opts, :chat), do: provider_preferences(endpoint, opts)

  def provider_preferences(endpoint, opts, api),
    do: endpoint |> provider_preferences(opts) |> Map.take(Map.fetch!(@api_preferences, api))

  # A call's preference replaces the endpoint's, except where the
  # endpoint's is a restriction a call must not lift: the providers it
  # never routes to (`ignore`, joined: a `retry_on:` retry adds the one
  # that failed), the only ones it routes to (`only`, the providers both
  # allow; the endpoint's when they share none), `data_collection: "deny"`,
  # `allow_fallbacks: false`, `require_parameters: true`, `zdr: true`, `tee: true`,
  # `enforce_distillable_text: true` and `max_price` (the lower of each price).
  # A call's nil (or an endpoint's empty `only`) says nothing: the other side holds.
  defp merge_preference(_key, endpoint_value, nil), do: endpoint_value
  defp merge_preference("only", [], call_value), do: call_value

  defp merge_preference("ignore", endpoint_list, call_list),
    do: Enum.uniq(List.wrap(endpoint_list) ++ List.wrap(call_list))

  defp merge_preference("only", endpoint_list, call_list)
       when is_list(endpoint_list) and is_list(call_list) do
    case Enum.filter(call_list, &(&1 in endpoint_list)) do
      [] -> endpoint_list
      both -> both
    end
  end

  defp merge_preference("data_collection", "deny", _call_value), do: "deny"
  defp merge_preference("allow_fallbacks", false, _call_value), do: false
  defp merge_preference("require_parameters", true, _call_value), do: true
  defp merge_preference("zdr", true, _call_value), do: true
  defp merge_preference("tee", true, _call_value), do: true
  defp merge_preference("enforce_distillable_text", true, _call_value), do: true

  defp merge_preference("max_price", %{} = endpoint_max, %{} = call_max) do
    Map.merge(endpoint_max, call_max, fn _key, a, b ->
      if is_number(a) and is_number(b), do: min(a, b), else: a
    end)
  end

  defp merge_preference(_key, _endpoint_value, call_value), do: call_value

  defp put_provider_preferences(body, endpoint, opts) do
    case provider_preferences(endpoint, opts) do
      prefs when map_size(prefs) == 0 -> body
      prefs -> Map.put(body, "provider", prefs)
    end
  end

  defp endpoint_provider_preferences(endpoint) do
    case Map.get(endpoint, :provider_settings) do
      %{"provider_preferences" => prefs} ->
        json_preferences(prefs, ~s(provider_settings["provider_preferences"]))

      _ ->
        %{}
    end
  end

  defp json_preferences(nil, _where), do: %{}

  # A struct is a map to the guard, but not every struct is enumerable (a
  # `Date`), and an enumerable one does not yield pairs (a `Range`): neither
  # is a preference.
  defp json_preferences(prefs, where)
       when (is_map(prefs) and not is_struct(prefs)) or is_list(prefs) do
    if is_list(prefs) and not Keyword.keyword?(prefs) do
      Logger.warning("[PhoenixKitAI] #{where} must be a map or keyword list; ignored")
      %{}
    else
      Enum.reduce(prefs, %{}, &put_json_preference(&1, &2, where))
    end
  end

  defp json_preferences(_prefs, where) do
    Logger.warning("[PhoenixKitAI] #{where} must be a map or keyword list; ignored")
    %{}
  end

  defp put_json_preference({key, value}, acc, where) do
    case {json_key(key), json_value(value)} do
      {{:ok, key}, {:ok, value}} ->
        Map.put(acc, key, value)

      {{:ok, key}, :error} ->
        Logger.warning("[PhoenixKitAI] #{where} key #{key} is not JSON; left out")
        acc

      _ ->
        Logger.warning("[PhoenixKitAI] #{where} has a key that is not a string; left out")
        acc
    end
  end

  defp json_key(key) when is_binary(key), do: {:ok, key}
  defp json_key(key) when is_atom(key) and not is_nil(key), do: {:ok, Atom.to_string(key)}
  defp json_key(_key), do: :error

  defp json_value(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: {:ok, value}

  defp json_value(nil), do: {:ok, nil}
  defp json_value(value) when is_atom(value), do: {:ok, Atom.to_string(value)}

  defp json_value(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case json_value(item) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp json_value(map) when is_map(map) and not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with {:ok, key} <- json_key(key), {:ok, value} <- json_value(value) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp json_value(_value), do: :error

  defp string_opt(opts, key) do
    case Keyword.get(opts, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  # `encoding_format: "base64"` answers each vector as base64 float32
  # (little-endian); decoded here so every caller reads lists of floats.
  # A vector that does not decode whole — not base64, a size that is not a
  # multiple of 4, or a NaN or infinity (the BEAM has no such float, and a
  # binary generator skips what does not match, so the vector would come
  # back silently shorter) — makes the answer `:invalid_response_format`:
  # a string or a short vector in place of a list of floats would be stored
  # as if it were one.
  defp decode_base64_embeddings({:ok, %{"data" => data} = response}) when is_list(data) do
    data
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case decode_base64_item(item) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        :error -> {:halt, {:error, :invalid_response_format}}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, %{response | "data" => Enum.reverse(items)}}
      error -> error
    end
  end

  defp decode_base64_embeddings(result), do: result

  # An entry whose `index` is not a position (`-1` would pair the vector with
  # the last input) is no answer either.
  defp decode_base64_item(%{"index" => index}) when not (is_integer(index) and index >= 0),
    do: :error

  defp decode_base64_item(%{"embedding" => encoded} = item) when is_binary(encoded) do
    with {:ok, bytes} <- Base.decode64(encoded),
         0 <- rem(byte_size(bytes), 4),
         floats = for(<<x::float-32-little <- bytes>>, do: x),
         true <- length(floats) * 4 == byte_size(bytes) do
      {:ok, %{item | "embedding" => floats}}
    else
      _ -> :error
    end
  end

  defp decode_base64_item(%{"embedding" => vector} = item) when is_list(vector), do: {:ok, item}

  # `null`, a bare number, an entry without a vector: the batch merge would
  # raise on it, or pair the wrong vector with a text.
  defp decode_base64_item(_item), do: :error

  # Anthropic's OpenAI-compatible layer: never `temperature` and `top_p`
  # together (a 400 on its own; `temperature` is kept), and none of
  # `temperature`, `top_p`, `top_k` to a model from Claude Opus 4.7 on,
  # which refuses each even when the caller set it (`anthropic_sampling?/1`); no penalties and no `seed`
  # (ignored there); the OpenRouter-shaped `reasoning` object, which that
  # layer silently ignores, becomes its `thinking` field.
  defp provider_rules(body, endpoint) do
    if anthropic?(endpoint) do
      body
      |> Map.drop(["frequency_penalty", "presence_penalty", "repetition_penalty", "seed"])
      |> anthropic_sampling(endpoint.model)
      |> anthropic_thinking(endpoint)
    else
      thinking_off(body, endpoint)
    end
  end

  # DeepSeek's own API and Z.ai think unless told `thinking: {"type":
  # "disabled"}`, and know no `reasoning` object
  # (https://api-docs.deepseek.com/guides/thinking_mode,
  # https://docs.z.ai/guides/capabilities/thinking-mode). Only "off" is
  # translated. OpenAI, Mistral and xAI take a `reasoning_effort: "none"` on
  # some models and answer 400 on others, by lists of their own: not guessed.
  defp thinking_off(%{"reasoning" => %{"enabled" => false}} = body, endpoint) do
    if thinking_switch?(endpoint) do
      body = Map.delete(body, "reasoning")

      if thinking_optional?(base_provider(endpoint.provider), body["model"]),
        do: Map.put(body, "thinking", %{"type" => "disabled"}),
        else: body
    else
      body
    end
  end

  defp thinking_off(body, _endpoint), do: body

  @doc false
  # Whether the provider switches thinking off by `thinking: {"type": "disabled"}`.
  @spec thinking_switch?(Endpoint.t() | map()) :: boolean()
  def thinking_switch?(%{provider: provider}), do: base_provider(provider) in ["deepseek", "zai"]

  # Z.ai: GLM-4.6 to GLM-5.2 can be told not to think; older models do not
  # know the field and GLM-5.3 and 5.4 always think. An id not known here
  # keeps the model's default.
  defp thinking_optional?("zai", model),
    do: is_binary(model) and Regex.match?(~r/^glm-(4\.[67]|5|5\.[12])(-|$)/i, model)

  defp thinking_optional?(_provider, _model), do: true

  defp anthropic_sampling(body, model) do
    cond do
      not anthropic_sampling?(model) -> Map.drop(body, ["temperature", "top_p", "top_k"])
      Map.has_key?(body, "temperature") -> Map.delete(body, "top_p")
      true -> body
    end
  end

  # The first Claude that refuses `temperature`, `top_p` and `top_k` (a 400, "… is
  # deprecated for this model"); checked against live models in
  # BeamLabEU/phoenix_kit_ai#42.
  @anthropic_no_sampling_since {4, 7}

  @doc false
  # Whether an Anthropic model takes sampling (`temperature` / `top_p`, one
  # of them, and `top_k`):
  # a model older than Claude Opus 4.7. Its catalogue entry does not say, so
  # the model id decides; an id this cannot read is taken for a newer model.
  @spec anthropic_sampling?(String.t() | nil) :: boolean()
  def anthropic_sampling?(model_id) do
    case anthropic_version(model_id) do
      nil -> false
      version -> version < @anthropic_no_sampling_since
    end
  end

  # `claude-opus-4-5-20251101`, `claude-opus-5`, `claude-fable-5-1`, and the
  # older `claude-3-5-sonnet-20241022` naming.
  defp anthropic_version(id) when is_binary(id) do
    id = id |> String.split("/") |> List.last()

    case Regex.run(~r/^claude-[a-z]+-(\d+)(?:-(\d{1,2}))?(?:-(?:\d{8}|latest))?$/, id) ||
           Regex.run(~r/^claude-(\d+)(?:-(\d{1,2}))?-[a-z]+/, id) do
      [_, major] -> {String.to_integer(major), 0}
      [_, major, minor] -> {String.to_integer(major), String.to_integer(minor)}
      nil -> nil
    end
  end

  defp anthropic_version(_id), do: nil

  # Each `thinking` form is sent only to a model whose catalogue entry says
  # it accepts it — a form it does not take is a 400. Otherwise no `thinking`
  # field is sent at all, which leaves the model's default: Claude 5 models
  # think, earlier ones do not.
  #
  #   * `enabled: false` → `{"type": "disabled"}` (`thinking_disabled: :yes`),
  #     else `{"type": "between_tools"}` (`thinking_between_tools: :yes`, the
  #     way Claude Sonnet 5.5 is told not to think); a model that takes
  #     neither (Claude Opus 5.5 and 5.6, Sonnet 5.6, every Fable and
  #     Mythos) keeps thinking;
  #   * a token budget → `{"type": "enabled", "budget_tokens": n}`
  #     (`thinking_enabled: :yes`).
  #
  # Adaptive thinking and its effort are not sent: the compatibility layer
  # answers `{"type": "adaptive"}` with a 400 ("not available via the
  # OpenAI compatibility endpoint") and ignores `reasoning_effort` and
  # `output_config`. `enabled: true` or an effort alone is the model's
  # default. (Ported from BeamLabEU/phoenix_kit_ai#47, 8e8c65e.)
  defp anthropic_thinking(%{"reasoning" => reasoning} = body, endpoint) do
    caps = Capabilities.for_endpoint(endpoint)

    thinking =
      if reasoning["enabled"] != false and
           budget_not_below_max?(reasoning["max_tokens"], body["max_tokens"], caps),
         do: nil,
         else: thinking_form(reasoning, caps)

    body
    |> Map.delete("reasoning")
    |> maybe_add("thinking", thinking)
  end

  defp anthropic_thinking(body, _endpoint), do: body

  @doc false
  # Whether a call's thinking budget would go out as `budget_tokens` while
  # not below its `max_tokens` — a 400 on a budget-only model, so no
  # `thinking` is sent. The verbs note it on the usage row.
  @spec thinking_budget_skipped?(Endpoint.t(), keyword()) :: boolean()
  def thinking_budget_skipped?(endpoint, opts) do
    opts[:reasoning_enabled] != false and anthropic?(endpoint) and
      budget_not_below_max?(
        opts[:reasoning_max_tokens],
        opts[:max_tokens],
        Capabilities.for_endpoint(endpoint)
      )
  end

  defp budget_not_below_max?(budget, max_tokens, caps) do
    is_integer(budget) and is_integer(max_tokens) and budget >= max_tokens and
      thinking_flag(caps, :thinking_enabled) == :yes
  end

  defp thinking_form(%{"enabled" => false}, caps) do
    cond do
      thinking_flag(caps, :thinking_disabled) == :yes -> %{"type" => "disabled"}
      thinking_flag(caps, :thinking_between_tools) == :yes -> %{"type" => "between_tools"}
      true -> nil
    end
  end

  defp thinking_form(%{"max_tokens" => budget}, caps) when is_integer(budget) do
    if thinking_flag(caps, :thinking_enabled) == :yes,
      do: %{"type" => "enabled", "budget_tokens" => budget}
  end

  defp thinking_form(_reasoning, _caps), do: nil

  defp thinking_flag(%Capabilities{} = caps, flag), do: Map.fetch!(caps, flag)
  defp thinking_flag(_caps, _flag), do: :unknown

  # Build reasoning object for OpenRouter API
  # See: https://openrouter.ai/docs/guides/best-practices/reasoning-tokens
  defp maybe_add_reasoning(body, opts) do
    reasoning_enabled = Keyword.get(opts, :reasoning_enabled)
    reasoning_effort = Keyword.get(opts, :reasoning_effort)
    reasoning_max_tokens = Keyword.get(opts, :reasoning_max_tokens)
    reasoning_exclude = Keyword.get(opts, :reasoning_exclude)

    # Build reasoning object only if any reasoning option is set
    reasoning =
      %{}
      |> maybe_add("enabled", reasoning_enabled)
      |> maybe_add("effort", reasoning_effort)
      |> maybe_add("max_tokens", reasoning_max_tokens)
      |> maybe_add("exclude", reasoning_exclude)

    if map_size(reasoning) > 0 do
      Map.put(body, "reasoning", reasoning)
    else
      body
    end
  end

  # OpenRouter model routing: `models: [...]` lets OpenRouter fall back to the next
  # model when one is down, rate-limited or refuses (https://openrouter.ai/docs —
  # "Model routing"). The call's model stays first. Other providers have no such
  # parameter, so `models:` is not sent to them.
  defp maybe_add_fallback_models(body, endpoint, model, [_ | _] = models) do
    if Endpoint.openrouter?(endpoint),
      do: Map.put(body, "models", Enum.uniq([model | models])),
      else: body
  end

  defp maybe_add_fallback_models(body, _endpoint, _model, _), do: body

  # OpenRouter reports the call's cost in `usage.cost` when asked
  # (`usage: {include: true}`) — without it chat rows were logged with no cost.
  defp maybe_include_usage(body, endpoint) do
    if Endpoint.openrouter?(endpoint),
      do: Map.put(body, "usage", %{"include" => true}),
      else: body
  end

  defp maybe_add(map, _key, nil), do: map
  defp maybe_add(map, _key, []), do: map
  defp maybe_add(map, key, value), do: Map.put(map, key, value)

  # One provider POST, plus retries when the call (or the app env `:retry`) asks for
  # them. `opts`: `timeout:` (ms, default the app env `:timeout` or 120 s) and
  # `retry:` — `true` for the defaults, a keyword list to tune them, `false` / unset
  # for none (the default, so a caller with its own retry logic is unaffected):
  #
  #   * `max_attempts` (3, the first try included), `base_delay` (1000 ms, doubled
  #     each attempt, ±20 % jitter), `max_delay` (30 s);
  #   * retried: HTTP 408, 429, 500, 502, 503, 504 and transport errors other than a
  #     timeout — never a 429 that is about money (`ProviderError`);
  #     `retry_timeouts: true` retries a timeout too (the provider may have
  #     done — and billed — the work a timed-out call never saw);
  #   * a `Retry-After` header (seconds) is honoured up to `max_delay`.
  #
  # Each retry emits `[:phoenix_kit_ai, :request, :retry]` and an info log line with
  # the status and attempt only — never the URL's query, a header or the body.
  defp http_post(url, headers, body, opts) do
    post_with_retry(url, Map.new(headers), body, opts, retry_policy(opts), 1)
  end

  # A `retry: nil` in the options is no answer: a caller that forwards its own
  # option passes one, and the configured policy still applies. `false` is an answer.
  defp retry_policy(opts) do
    retry =
      case Keyword.get(opts, :retry) do
        nil -> Application.get_env(:phoenix_kit_ai, :retry, false)
        given -> given
      end

    case retry do
      true -> @retry_defaults
      policy when is_list(policy) -> valid_policy(policy)
      _ -> nil
    end
  end

  # Each setting a positive integer (`retry_timeouts` a boolean), else its
  # default: `max_attempts: nil` retried for ever, `max_delay: nil` slept
  # for whatever a Retry-After said, `base_delay: nil` raised mid-call.
  defp valid_policy(policy) do
    Enum.reduce(@retry_defaults, [], fn {key, default}, acc ->
      Keyword.put(acc, key, valid_setting(key, Keyword.get(policy, key, default), default))
    end)
  end

  defp valid_setting(:retry_timeouts, value, _default) when is_boolean(value), do: value
  defp valid_setting(:max_attempts, n, _default) when is_integer(n) and n > 0, do: n

  defp valid_setting(key, ms, _default)
       when key in [:base_delay, :max_delay] and is_integer(ms) and ms >= 0,
       do: ms

  defp valid_setting(key, value, default) do
    Logger.warning(
      "[PhoenixKitAI] retry option #{key}: #{inspect(value)} is not valid; using #{inspect(default)}"
    )

    default
  end

  defp post_with_retry(url, headers, body, opts, policy, attempt) do
    result = post_once(url, headers, body, opts)
    if result == {:error, :timeout}, do: note_timeout()

    if policy && attempt < policy[:max_attempts] && retryable?(result, policy) do
      delay = retry_delay(policy, attempt, retry_after(result))

      :telemetry.execute(
        [:phoenix_kit_ai, :request, :retry],
        %{attempt: attempt, delay_ms: delay},
        %{
          status: retry_status(result)
        }
      )

      Logger.info(
        "[PhoenixKitAI] retrying a provider call after #{retry_status(result)} " <>
          "(attempt #{attempt + 1} of #{policy[:max_attempts]}) in #{delay} ms"
      )

      Process.sleep(delay)
      post_with_retry(url, headers, body, opts, policy, attempt + 1)
    else
      strip_retry_after(result)
    end
  end

  # Money sent as a 429 (`ProviderError.class/2`: an exhausted quota or
  # balance) is never worth a retry: the answer would not change. A rate limit
  # is, whatever status it came with (OpenRouter's in-flight budget is a 402).
  defp retryable?({:ok, %{status_code: status, body: body}}, _policy) do
    class = ProviderError.class(status, ProviderError.parse(body))

    class == :rate_limited or (status in @retry_statuses and class != :insufficient_credits)
  end

  defp retryable?({:error, :timeout}, policy), do: policy[:retry_timeouts] == true
  # A request the client could not make (an invalid header) fails again.
  defp retryable?({:error, {:http_error, _module}}, _policy), do: false
  defp retryable?({:error, {:http_error, _module, _tag}}, _policy), do: false
  defp retryable?({:error, _transport}, _policy), do: true

  defp retry_status({:ok, %{status_code: status}}), do: "HTTP #{status}"
  defp retry_status({:error, :timeout}), do: "a timeout"
  defp retry_status({:error, _}), do: "a connection error"

  defp retry_after({:ok, %{retry_after: seconds}}) when is_integer(seconds), do: seconds
  defp retry_after(_), do: nil

  defp strip_retry_after({:ok, response}), do: {:ok, Map.delete(response, :retry_after)}
  defp strip_retry_after(other), do: other

  @timeouts_key {__MODULE__, :timed_out_attempts}

  # A timed-out attempt writes no row of its own (one asked again under
  # `retry_timeouts: true`), or only an error row at no cost (the last), yet
  # the provider may have done, and billed, the work. How many attempts timed
  # out goes on the call's row (`take_timeouts/0`), so the journal says the
  # call may have cost more than its row; what they cost is not known.
  defp note_timeout, do: Process.put(@timeouts_key, Process.get(@timeouts_key, 0) + 1)

  @doc false
  # The timed-out attempts since the last take (see `note_timeout/0`).
  @spec take_timeouts() :: non_neg_integer()
  def take_timeouts, do: Process.delete(@timeouts_key) || 0

  @doc false
  # Public for testing: the pause before retry number `attempt` (1-based).
  def retry_delay(policy, attempt, retry_after_s) do
    exp = policy[:base_delay] * Integer.pow(2, attempt - 1)
    jittered = round(exp * (0.8 + :rand.uniform() * 0.4))
    wait = if retry_after_s, do: max(jittered, retry_after_s * 1000), else: jittered
    min(wait, policy[:max_delay])
  end

  defp post_once(url, headers_map, body, opts) do
    timeout =
      Keyword.get(opts, :timeout) || Application.get_env(:phoenix_kit_ai, :timeout, @timeout)

    # Redirects are not followed: the endpoint's base URL passed the SSRF
    # guard when it was saved, and a 30x would let that public host send
    # the request to an internal one. No supported provider answers its
    # API with a redirect.
    #
    # The body is not decoded here (`decode_body: false`): every caller
    # decodes it itself, and a body Req failed to decode came back as an
    # error carrying the whole answer.
    base_opts =
      body_option(body) ++
        [
          headers: headers_map,
          redirect: false,
          decode_body: false,
          receive_timeout: timeout,
          connect_options: [timeout: timeout]
        ]

    # `:req_options` is empty in production. Tests opt in via
    # `Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, Stub})`.
    req_opts = base_opts ++ Application.get_env(:phoenix_kit_ai, :req_options, [])

    :ok = ProviderError.clear()

    case Req.post(url, req_opts) do
      {:ok, %Req.Response{status: status, body: response_body} = response} ->
        if status not in 200..299, do: ProviderError.put_response(response)

        # Raw bytes (`decode_body: false`); a test plug may still hand back a
        # decoded term.
        body_string =
          if is_map(response_body) or is_list(response_body) do
            JSON.encode!(response_body)
          else
            to_string(response_body)
          end

        {:ok,
         %{
           status_code: status,
           body: body_string,
           headers: response.headers,
           retry_after: retry_after_s(response)
         }}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout}

      {:error, %Req.TransportError{reason: reason}} ->
        Logger.warning("HTTP POST transport error: #{inspect(reason)}")
        {:error, reason}

      # Any other error (`Req.HTTPError`, a Mint error, a step's exception)
      # can carry the request's headers or the answer: an invalid header
      # value holds the bearer token. Only its kind leaves this function.
      {:error, reason} ->
        tag = HTTP.error_tag(reason)
        Logger.error("HTTP POST failed with unexpected error: #{inspect(tag)}")
        {:error, tag}
    end
  end

  # A `{:multipart, form}` body is sent as multipart form data (speech to
  # text); anything else as JSON.
  defp body_option({:multipart, form}), do: [form_multipart: form]
  defp body_option(body), do: [json: body]

  # `Retry-After` in whole seconds, rounded up (`Req.Response.get_retry_after/1`
  # reads both the seconds and the HTTP-date form), or nil — also for a value
  # it cannot read, which it raises on.
  defp retry_after_s(%Req.Response{} = response) do
    case Req.Response.get_retry_after(response) do
      ms when is_integer(ms) and ms >= 0 -> div(ms + 999, 1000)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc false
  # Public for testability. Parses an OpenRouter error body and returns
  # the human-readable message, or nil if the shape is unrecognised.
  def extract_error_message(body) do
    case Json.decode(body) do
      {:ok, %{"error" => %{"message" => message}}} when is_binary(message) -> message
      {:ok, %{"error" => error}} when is_binary(error) -> error
      _ -> nil
    end
  end

  @doc false
  # The endpoint's base URL plus `path`; adapters build every request
  # with it. Raises when neither the row nor its provider has a base URL.
  def url(endpoint, path), do: build_url(endpoint, path)

  defp build_url(endpoint, path) do
    # Falls back to the provider's canonical default base url when the
    # endpoint row has none — covers legacy rows persisted before the
    # changeset gained `maybe_set_default_base_url`. Hardcoding
    # OpenRouter's URL here would silently misroute Mistral / DeepSeek
    # traffic.
    base =
      cond do
        is_binary(endpoint.base_url) and endpoint.base_url != "" -> endpoint.base_url
        is_binary(endpoint.provider) -> Endpoint.default_base_url(endpoint.provider)
        true -> nil
      end

    case base do
      nil ->
        raise ArgumentError,
              "endpoint #{inspect(endpoint.uuid)} has no base_url and " <>
                "provider #{inspect(endpoint.provider)} has no default — " <>
                "edit the endpoint to set a base_url"

      base ->
        "#{String.trim_trailing(base, "/")}#{path}"
    end
  end
end
