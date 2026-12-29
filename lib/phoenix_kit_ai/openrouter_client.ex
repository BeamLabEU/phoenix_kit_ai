defmodule PhoenixKitAI.OpenRouterClient do
  import Ecto.Query, only: [from: 2]

  @moduledoc """
  OpenRouter API client for PhoenixKit AI system.

  Provides functions for interacting with the OpenRouter API, including:
  - API key validation
  - Model discovery (fetching available models)
  - Building request headers

  ## OpenRouter API Reference

  - Base URL: https://openrouter.ai/api/v1
  - Authentication: Bearer token in Authorization header
  - Optional headers: HTTP-Referer, X-Title (for rankings)

  ## Usage Examples

      # Validate an API key
      {:ok, %{valid: true}} = PhoenixKitAI.OpenRouterClient.validate_api_key("sk-or-v1-...")

      # Fetch available models
      {:ok, models} = PhoenixKitAI.OpenRouterClient.fetch_models("sk-or-v1-...")
  """

  alias PhoenixKit.Integrations.Providers
  alias PhoenixKit.Utils.Values
  alias PhoenixKitAI.AIModel
  alias PhoenixKitAI.Capabilities
  alias PhoenixKitAI.Completion
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.Json
  alias PhoenixKitAI.Web.MessageShape

  require Logger

  @base_url "https://openrouter.ai/api/v1"
  # 15s is generous for `/models` and `/auth/key` — both are
  # lightweight metadata endpoints that respond in <5s on a healthy
  # connection. The previous 30s left operators staring at a spinner
  # for a full half-minute when something was wedged. Chat completions
  # have their own 120s budget in `Completion.chat_completion/3`;
  # this constant only governs validate + model-list traffic.
  @timeout 15_000

  # OpenRouter's /models endpoint does not return embedding models; they are
  # listed by `GET /embeddings/models`, which `fetch_embedding_models/2`
  # reads (cached). This curated table is the fallback when that fetch
  # fails, and supplies the `dimensions` the live list does not carry. It is
  # manually maintained — bump the date when refreshing, and users can
  # append more via config:
  #
  #     config :phoenix_kit_ai, embedding_models: [
  #       %{"id" => "custom/model", "name" => "Custom", ...}
  #     ]
  @embedding_models_last_updated "2026-11-10"
  @embedding_models_ttl 3_600
  # After a failed fetch the fallback is kept this long, so a dead
  # listing is not asked again on every call.
  @embedding_models_retry 60

  @doc """
  Validates an OpenRouter API key by making a request to the /models endpoint.

  Returns `{:ok, %{valid: true}}` on success, `{:error, reason}` on failure.
  """
  def validate_api_key(api_key) when is_binary(api_key) do
    # Use /models endpoint for validation as it's more reliable
    url = "#{@base_url}/models"
    headers = build_headers(api_key)

    Logger.debug("Validating API key via #{url}")

    case http_get(url, headers) do
      {:ok, %{status_code: 200, body: body}} ->
        valid_key_answer(body)

      {:ok, %{status_code: 401}} ->
        Logger.warning("OpenRouter 401 response during API key validation")
        {:error, :invalid_api_key}

      {:ok, %{status_code: 403}} ->
        Logger.warning("OpenRouter 403 response during API key validation")
        {:error, :api_key_forbidden}

      {:ok, %{status_code: status}} ->
        Logger.warning("OpenRouter API key validation failed: #{status}")
        {:error, {:api_error, status}}

      {:error, reason} ->
        Logger.warning(
          "OpenRouter API key validation transport error: #{MessageShape.describe(reason)}"
        )

        {:error, {:connection_error, reason}}
    end
  end

  @doc """
  What an OpenRouter key may still spend, from two reads:

    * `GET /key` — this key's own allowance: `key_limit` (nil = no limit set
      on the key), `key_usage` and `key_limit_remaining` (nil when unlimited);
    * `GET /credits` — the account behind it: `account_credits`,
      `account_usage` and `account_remaining`. Some keys may not read the
      account; those fields are nil then, and `account_error` says why.

  `remaining` is the smaller of the two that are known (nil when neither
  is), the figure a run gate should compare. Neither read reserves
  anything: two callers can both see the same balance.
  """
  @spec credits(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def credits(api_key, opts \\ []) when is_binary(api_key) do
    base = Keyword.get(opts, :base_url, @base_url)
    headers = build_headers(api_key)

    with {:ok, key} <- get_data("#{base}/key", headers) do
      key_limit = number_or_nil(key["limit"])
      key_usage = number_or_nil(key["usage"])
      key_remaining = number_or_nil(key["limit_remaining"])

      account =
        case get_data("#{base}/credits", headers) do
          {:ok, data} ->
            credits = number_or_nil(data["total_credits"])
            usage = number_or_nil(data["total_usage"])

            %{
              account_credits: credits,
              account_usage: usage,
              account_remaining: credits && usage && credits - usage,
              account_error: nil
            }

          {:error, reason} ->
            %{
              account_credits: nil,
              account_usage: nil,
              account_remaining: nil,
              account_error: reason
            }
        end

      remaining =
        [key_remaining, account.account_remaining]
        |> Enum.reject(&is_nil/1)
        |> Enum.min(fn -> nil end)

      {:ok,
       Map.merge(account, %{
         key_limit: key_limit,
         key_usage: key_usage,
         key_limit_remaining: key_remaining,
         remaining: remaining
       })}
    end
  end

  defp get_data(url, headers) do
    case http_get(url, headers) do
      {:ok, %{status_code: 200, body: body}} ->
        case Json.decode(body) do
          {:ok, %{"data" => data}} when is_map(data) -> {:ok, data}
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %{status_code: 401}} ->
        {:error, :invalid_api_key}

      {:ok, %{status_code: 403}} ->
        {:error, :api_key_forbidden}

      {:ok, %{status_code: status}} ->
        {:error, {:api_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  defp number_or_nil(n) when is_number(n), do: n
  defp number_or_nil(_), do: nil

  @doc """
  Fetches available models from OpenRouter.

  Returns `{:ok, models}` where models is a list of model objects,
  or `{:error, reason}` on failure.

  ## Options
  - `:model_type` - Filter by model type: `:text`, `:vision`, `:image_gen`, `:all` (default: `:all`)
  - `:http_referer` - Site URL for rankings
  - `:x_title` - Site title for rankings

  ## Model Object Structure

  Each model has:
  - `id` - Model identifier (e.g., "anthropic/claude-3-opus")
  - `name` - Display name
  - `description` - Model description
  - `pricing` - Pricing information (prompt/completion costs)
  - `context_length` - Maximum context window
  - `architecture` - Model architecture details
  - `capabilities` - What the model can do (`PhoenixKitAI.Capabilities`)

  An Anthropic endpoint (provider `"anthropic"`, or a base URL on
  `api.anthropic.com`) is read from Anthropic's native `/v1/models`, every
  page and every lifecycle stage, since its rows carry the capabilities and
  the lifecycle the OpenAI-compatible shape has no room for.
  """
  def fetch_models(api_key, opts \\ []) do
    base_url = Keyword.get(opts, :base_url, @base_url)
    model_type = Keyword.get(opts, :model_type, :all)

    case Capabilities.catalogue_kind(Keyword.get(opts, :fallback_provider), base_url) do
      :anthropic -> fetch_anthropic_models(api_key, base_url, opts, model_type)
      kind -> fetch_openai_models(api_key, base_url, opts, model_type, kind)
    end
  end

  defp fetch_openai_models(api_key, base_url, opts, model_type, kind) do
    url = "#{base_url}/models"
    headers = build_headers(api_key, opts)

    case http_get(url, headers) do
      {:ok, %{status_code: 200, body: body}} ->
        case Json.decode(body) do
          {:ok, %{"data" => models}} when is_list(models) ->
            {:ok, normalize_models(models, model_type, kind)}

          {:ok, _} ->
            {:error, :invalid_response_format}

          {:error, _} ->
            {:error, :invalid_json_response}
        end

      {:ok, %{status_code: 401}} ->
        {:error, :invalid_api_key}

      {:ok, %{status_code: status}} ->
        Logger.warning("OpenRouter models fetch failed: #{status}")
        {:error, {:api_error, status}}

      {:error, reason} ->
        Logger.warning(
          "OpenRouter models fetch transport error: #{MessageShape.describe(reason)}"
        )

        {:error, {:connection_error, reason}}
    end
  end

  @doc """
  Fetches models and groups them by provider.

  ## Options
  - `:model_type` - Filter by model type: `:text`, `:vision`, `:image_gen`, `:tts`, `:all` (default: `:text`)

  Returns a map where keys are provider names and values are lists of models.
  """
  def fetch_models_grouped(api_key, opts \\ []) do
    # Default to :text for backward compatibility
    opts = Keyword.put_new(opts, :model_type, :text)
    fallback_provider = Keyword.get(opts, :fallback_provider)

    with {:ok, models} <- fetch_models(api_key, opts) do
      grouped =
        models
        |> Enum.group_by(&provider_from_model(&1, fallback_provider))
        |> Enum.sort_by(fn {provider, _} -> provider end)

      {:ok, grouped}
    end
  end

  @doc """
  Fetches models by type and groups them by provider.

  ## Model Types
  - `:text` - Text/chat completion models (text->text), excluding TTS
  - `:vision` - Vision/multimodal models (text+image->text)
  - `:image_gen` - Image generation models (text+image->text+image)
  - `:tts` - Text-to-speech models (matched by `tts` in the id/name)
  - `:all` - All models without filtering

  ## Examples

      {:ok, grouped} = fetch_models_by_type(api_key, :vision)
  """
  def fetch_models_by_type(api_key, model_type, opts \\ [])
      when model_type in [:text, :vision, :image_gen, :tts, :all] do
    opts = Keyword.put(opts, :model_type, model_type)
    fetch_models_grouped(api_key, opts)
  end

  @doc """
  Fetches available TTS voices from a Mistral-compatible `/audio/voices`
  endpoint.

  This is **Mistral-specific** — other providers (OpenRouter, DeepSeek)
  don't expose `/audio/voices` and will return a non-200, in which case
  the caller should fall back to a free-text voice field. Mistral returns
  the full catalogue (~30 presets) well within a single `limit=100` page,
  so no pagination loop is needed.

  Returns `{:ok, [%{slug, name, language, gender, tags}]}` (the `slug` is
  what `/audio/speech` accepts as its `voice`) or `{:error, reason}`.

  ## Options
  - `:base_url` - Provider base URL (defaults to OpenRouter's, which has
    no voices endpoint — pass the endpoint's Mistral base_url).
  """
  def fetch_voices(api_key, opts \\ []) do
    base = Keyword.get(opts, :base_url, @base_url)
    url = "#{String.trim_trailing(base, "/")}/audio/voices?limit=100&offset=0"
    headers = build_headers(api_key, opts)

    case http_get(url, headers) do
      {:ok, %{status_code: 200, body: body}} ->
        case Json.decode(body) do
          {:ok, %{"items" => items}} when is_list(items) ->
            {:ok, normalize_voices(items)}

          {:ok, _} ->
            {:error, :invalid_response_format}

          {:error, _} ->
            {:error, :invalid_json_response}
        end

      {:ok, %{status_code: 401}} ->
        {:error, :invalid_api_key}

      {:ok, %{status_code: status}} ->
        Logger.warning("Voices fetch failed: #{status}")
        {:error, {:api_error, status}}

      {:error, reason} ->
        Logger.warning("Voices fetch transport error: #{MessageShape.describe(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  defp normalize_voices(items) do
    items
    |> Enum.map(fn voice ->
      %{
        slug: voice["slug"],
        name: voice["name"] || voice["slug"],
        language: voice["languages"] |> List.wrap() |> List.first(),
        gender: voice["gender"],
        tags: voice["tags"] || []
      }
    end)
    |> Enum.filter(&is_binary(&1.slug))
  end

  @doc """
  Fetches available voices from xAI's `GET /v1/tts/voices` — used by the
  streaming voice session (`PhoenixKitAI.Realtime.Session`), not the
  request/response `/audio/speech` path `fetch_voices/2` serves.

  A different shape from `fetch_voices/2` entirely — a different path
  (`/tts/voices`, not `/audio/voices`), a `"voices"` envelope key (not
  `"items"`), and per-voice fields (`voice_id`/`name`/`language`) with no
  Mistral-style gender/tags/mood grouping — so it isn't a variant of that
  function, it's xAI's own endpoint with its own shape. Includes any
  custom/cloned voices on the account alongside the 5 built-ins
  (ara/eve/leo/rex/sal), which is exactly why this fetches live instead of
  hardcoding the built-in list.

  Returns `{:ok, [%{voice_id, name, language}]}` or `{:error, reason}`.

  ## Options
  - `:base_url` - Defaults to xAI's base_url (`https://api.x.ai/v1`).
  """
  def fetch_xai_voices(api_key, opts \\ []) do
    base = Keyword.get(opts, :base_url) || Endpoint.default_base_url("xai")
    url = "#{String.trim_trailing(base, "/")}/tts/voices"
    headers = build_headers(api_key, opts)

    case http_get(url, headers) do
      {:ok, %{status_code: 200, body: body}} ->
        case Json.decode(body) do
          {:ok, %{"voices" => voices}} when is_list(voices) ->
            {:ok, normalize_xai_voices(voices)}

          {:ok, _} ->
            {:error, :invalid_response_format}

          {:error, _} ->
            {:error, :invalid_json_response}
        end

      {:ok, %{status_code: 401}} ->
        {:error, :invalid_api_key}

      {:ok, %{status_code: status}} ->
        Logger.warning("xAI voices fetch failed: #{status}")
        {:error, {:api_error, status}}

      {:error, reason} ->
        Logger.warning("xAI voices fetch transport error: #{MessageShape.describe(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  defp normalize_xai_voices(voices) do
    voices
    |> Enum.map(fn voice ->
      %{
        voice_id: voice["voice_id"],
        name: voice["name"] || voice["voice_id"],
        language: voice["language"]
      }
    end)
    |> Enum.filter(&is_binary(&1.voice_id))
  end

  @doc """
  Fetches embedding models from OpenRouter.

  Reads OpenRouter's `GET /embeddings/models` (every embedding model with
  its `pricing` as OpenRouter writes it, `context_length` and
  `input_modalities`; `dimensions` filled from the curated table where it
  knows the model) and keeps the list for an hour
  (`config :phoenix_kit_ai, embedding_models_ttl:` seconds). When the fetch
  fails the last list fetched is used, else the curated list maintained in
  source (last refreshed `#{@embedding_models_last_updated}`), and the
  listing is not asked again for a minute. Entries from
  `config :phoenix_kit_ai, :embedding_models` are appended either way.

  `config :phoenix_kit_ai, embedding_models_live: false` (or the option
  `live: false`) skips the fetch and returns the curated list.

  ## Options

  - `:live` - `false` returns the curated list without a request
  - `:refresh` - `true` fetches even when a cached list is fresh
  - `:base_url` - another OpenRouter-compatible API root

  Returns `{:ok, models}` with a list of known embedding models; never an
  error.
  """
  def fetch_embedding_models(api_key, opts \\ []) do
    models =
      if live_embedding_models?(opts),
        do: live_embedding_models(api_key, opts),
        else: builtin_embedding_models()

    {:ok, models ++ user_embedding_models()}
  end

  @doc """
  Returns the date the built-in embedding model list was last refreshed.
  """
  def embedding_models_last_updated, do: @embedding_models_last_updated

  @doc false
  # Drops the cached live lists (tests, or after a known catalogue change).
  def clear_embedding_models_cache do
    for {{__MODULE__, :embedding_models, _base} = key, _value} <- :persistent_term.get() do
      :persistent_term.erase(key)
    end

    :ok
  end

  defp live_embedding_models?(opts) do
    case Keyword.get(opts, :live) do
      nil -> Application.get_env(:phoenix_kit_ai, :embedding_models_live, true) != false
      live -> live != false
    end
  end

  defp live_embedding_models(api_key, opts) do
    base = Keyword.get(opts, :base_url) || @base_url
    key = {__MODULE__, :embedding_models, base}
    now = System.monotonic_time(:second)
    cached = :persistent_term.get(key, nil)

    case cached do
      {expires, models} when expires > now ->
        if Keyword.get(opts, :refresh) == true,
          do: refresh_embedding_models(key, api_key, base, now, models),
          else: models

      {_expired, models} ->
        refresh_embedding_models(key, api_key, base, now, models)

      nil ->
        refresh_embedding_models(key, api_key, base, now, nil)
    end
  end

  defp refresh_embedding_models(key, api_key, base, now, stale) do
    case request_embedding_models(api_key, base) do
      {:ok, models} ->
        :persistent_term.put(key, {now + embedding_models_ttl(), models})
        models

      {:error, reason} ->
        embedding_models_fallback(key, now, stale, MessageShape.describe(reason))
    end
  rescue
    error -> embedding_models_fallback(key, now, stale, inspect(error.__struct__))
  catch
    :exit, reason ->
      embedding_models_fallback(key, now, stale, "exit: " <> MessageShape.describe_exit(reason))
  end

  # The last list fetched, else the curated one, kept for a minute so a dead
  # listing is not asked again on every call.
  defp embedding_models_fallback(key, now, stale, why) do
    Logger.warning(
      "[PhoenixKitAI] embedding model list not fetched (#{why}); " <>
        "using the #{if stale, do: "last fetched", else: "built-in"} list"
    )

    models = stale || builtin_embedding_models()
    :persistent_term.put(key, {now + @embedding_models_retry, models})
    models
  end

  defp embedding_models_ttl do
    case Application.get_env(:phoenix_kit_ai, :embedding_models_ttl, @embedding_models_ttl) do
      ttl when is_integer(ttl) and ttl > 0 -> ttl
      _ -> @embedding_models_ttl
    end
  end

  defp request_embedding_models(api_key, base) do
    headers =
      if is_binary(api_key) and api_key != "",
        do: build_headers(api_key),
        else: [{"Content-Type", "application/json"}]

    case http_get("#{String.trim_trailing(base, "/")}/embeddings/models", headers) do
      {:ok, %{status_code: 200, body: body}} -> parse_embedding_models(body)
      {:ok, %{status_code: status}} -> {:error, {:api_error, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_embedding_models(body) do
    with {:ok, %{"data" => [_ | _] = data}} <- Json.decode(body),
         [_ | _] = models <- data |> Enum.map(&live_embedding_model/1) |> Enum.reject(&is_nil/1) do
      {:ok, models}
    else
      {:error, _not_json} -> {:error, :invalid_json_response}
      _other -> {:error, :invalid_response_format}
    end
  end

  defp live_embedding_model(%{"id" => id} = model) when is_binary(id) and id != "" do
    known = Enum.find(builtin_embedding_models(), %{}, &(&1["id"] == id))

    # A field of an unexpected type is taken from the curated entry instead,
    # so every list has the curated list's shape.
    %{
      "id" => id,
      "name" => of_type(model["name"], &is_binary/1) || known["name"] || id,
      "description" => of_type(model["description"], &is_binary/1) || known["description"],
      "context_length" =>
        of_type(model["context_length"], &is_integer/1) || known["context_length"],
      "dimensions" => known["dimensions"],
      "input_modalities" => input_modalities(model, known),
      "pricing" => of_type(model["pricing"], &is_map/1) || known["pricing"]
    }
  end

  defp live_embedding_model(_model), do: nil

  defp of_type(value, type?), do: if(type?.(value), do: value)

  defp input_modalities(model, known) do
    case model["architecture"] do
      %{"input_modalities" => [_ | _] = list} ->
        if Enum.all?(list, &is_binary/1), do: list, else: known["input_modalities"] || ["text"]

      _ ->
        known["input_modalities"] || ["text"]
    end
  end

  defp user_embedding_models do
    case Application.get_env(:phoenix_kit_ai, :embedding_models, []) do
      list when is_list(list) ->
        {good, bad} = Enum.split_with(list, &match?(%{"id" => id} when is_binary(id), &1))

        if bad != [] do
          Logger.warning(
            "[PhoenixKitAI] :embedding_models entries without a string \"id\" are ignored " <>
              "(#{length(bad)} of #{length(list)})"
          )
        end

        good

      other ->
        Logger.warning(
          "[PhoenixKitAI] :embedding_models config must be a list, got #{inspect(other)} — ignoring"
        )

        []
    end
  end

  defp builtin_embedding_models do
    # OpenRouter embedding models (ids as `GET /embeddings/models` listed
    # them on #{@embedding_models_last_updated}); used via POST /embeddings.
    [
      %{
        "id" => "openai/text-embedding-3-large",
        "name" => "Text Embedding 3 Large",
        "description" => "OpenAI's most capable embedding model",
        "context_length" => 8191,
        "dimensions" => 3072,
        "pricing" => %{"prompt" => 0.00000013, "completion" => 0}
      },
      %{
        "id" => "openai/text-embedding-3-small",
        "name" => "Text Embedding 3 Small",
        "description" => "OpenAI's efficient embedding model",
        "context_length" => 8191,
        "dimensions" => 1536,
        "pricing" => %{"prompt" => 0.00000002, "completion" => 0}
      },
      %{
        "id" => "openai/text-embedding-ada-002",
        "name" => "Text Embedding Ada 002",
        "description" => "OpenAI's legacy embedding model",
        "context_length" => 8191,
        "dimensions" => 1536,
        "pricing" => %{"prompt" => 0.0000001, "completion" => 0}
      },
      %{
        "id" => "google/gemini-embedding-001",
        "name" => "Gemini Embedding 001",
        "description" => "Google's multilingual text embedding model",
        "context_length" => 20_000,
        "dimensions" => 3072,
        "pricing" => %{"prompt" => 0.00000015, "completion" => 0}
      },
      %{
        "id" => "cohere/embed-5-pro",
        "name" => "Embed 5 Pro",
        "description" => "Cohere's multilingual, multimodal embedding model",
        "context_length" => 128_000,
        "dimensions" => 2048,
        "input_modalities" => ["text", "image"],
        "pricing" => %{"prompt" => 0.00000012, "completion" => 0}
      },
      %{
        "id" => "cohere/embed-5-fast",
        "name" => "Embed 5 Fast",
        "description" => "Cohere's lower-latency Embed 5 tier (same space as Pro)",
        "context_length" => 128_000,
        "dimensions" => 2048,
        "input_modalities" => ["text", "image"],
        "pricing" => %{"prompt" => 0.00000008, "completion" => 0}
      },
      %{
        "id" => "mongodb/voyage-4",
        "name" => "Voyage 4",
        "description" => "Voyage AI's general-purpose embedding model",
        "context_length" => 32_000,
        "dimensions" => 1024,
        "pricing" => %{"prompt" => 0.00000006, "completion" => 0}
      },
      %{
        "id" => "mongodb/voyage-4-lite",
        "name" => "Voyage 4 Lite",
        "description" => "Voyage AI's lightweight embedding model",
        "context_length" => 32_000,
        "dimensions" => 1024,
        "pricing" => %{"prompt" => 0.00000002, "completion" => 0}
      },
      %{
        "id" => "mongodb/voyage-code-4",
        "name" => "Voyage Code 4",
        "description" => "Voyage AI's code-optimized embedding model",
        "context_length" => 32_000,
        "dimensions" => 1024,
        "pricing" => %{"prompt" => 0.00000012, "completion" => 0}
      },
      %{
        "id" => "qwen/qwen3-embedding-8b",
        "name" => "Qwen3 Embedding 8B",
        "description" => "Qwen's 8B parameter embedding model",
        "context_length" => 40_960,
        "dimensions" => 4096,
        "pricing" => %{"prompt" => 0.00000001, "completion" => 0}
      },
      %{
        "id" => "mistralai/mistral-embed-2312",
        "name" => "Mistral Embed",
        "description" => "Mistral's embedding model (no dimensions parameter)",
        "context_length" => 8192,
        "dimensions" => 1024,
        "pricing" => %{"prompt" => 0.0000001, "completion" => 0}
      },
      %{
        "id" => "baai/bge-m3",
        "name" => "BGE-M3",
        "description" => "BAAI's multilingual embedding model (dense vectors)",
        "context_length" => 8194,
        "dimensions" => 1024,
        "pricing" => %{"prompt" => 0.00000001, "completion" => 0}
      },
      # Multimodal: these also embed images (`PhoenixKitAI.embed/3` with
      # `{:image, input}`), into the same space as their text.
      %{
        "id" => "google/gemini-embedding-2",
        "name" => "Gemini Embedding 2",
        "description" => "Google's multimodal embedding model (text and images in one space)",
        "context_length" => 8192,
        "dimensions" => 3072,
        "input_modalities" => ["text", "image"],
        "pricing" => %{"prompt" => 0.0000002, "completion" => 0}
      },
      %{
        "id" => "mongodb/voyage-multimodal-3.5",
        "name" => "Voyage Multimodal 3.5",
        "description" => "Voyage AI's multimodal embedding model (text and images)",
        "context_length" => 32_000,
        "dimensions" => 1024,
        "input_modalities" => ["text", "image"],
        "pricing" => %{"prompt" => 0.00000012, "completion" => 0}
      },
      %{
        "id" => "nvidia/llama-nemotron-embed-vl-1b-v2:free",
        "name" => "Llama Nemotron Embed VL 1B v2 (free)",
        "description" =>
          "NVIDIA's free multimodal embedding model (text and images; free-tier rate limits)",
        "context_length" => 131_072,
        "dimensions" => 2048,
        "input_modalities" => ["text", "image"],
        "pricing" => %{"prompt" => 0, "completion" => 0}
      }
    ]
  end

  @doc """
  Fetches embedding models grouped by provider.
  """
  def fetch_embedding_models_grouped(api_key, opts \\ []) do
    {:ok, models} = fetch_embedding_models(api_key, opts)

    grouped =
      models
      |> Enum.group_by(fn
        %{"id" => id} when is_binary(id) ->
          case String.split(id, "/") do
            [provider | _] -> provider
            _ -> "other"
          end

        _ ->
          "other"
      end)
      |> Enum.sort_by(fn {provider, _} -> provider end)

    {:ok, grouped}
  end

  @doc """
  Builds HTTP headers for OpenRouter API requests.

  ## Options
  - `:http_referer` - Site URL for rankings
  - `:x_title` - Site title for rankings
  - `:include_usage` - Include detailed usage/cost info (default: true for completions)
  """
  def build_headers(api_key, opts \\ [])

  def build_headers(nil, _opts) do
    require Logger

    Logger.error(
      "[OpenRouterClient] build_headers called with nil API key — no integration configured?"
    )

    [{"Content-Type", "application/json"}]
  end

  def build_headers(api_key, opts) do
    # A key pasted with a trailing newline or space is not a header value
    # (the client refuses it); the key itself never has either.
    api_key = if is_binary(api_key), do: String.trim(api_key), else: api_key

    base_headers = [
      {"Authorization", "Bearer #{api_key}"},
      {"Content-Type", "application/json"}
    ]

    # Request extra data from OpenRouter including cost information
    # X-Include-Usage: true returns detailed usage including cost
    include_usage = Keyword.get(opts, :include_usage, true)

    optional_headers =
      []
      |> maybe_add_header("HTTP-Referer", Keyword.get(opts, :http_referer))
      |> maybe_add_header("X-Title", Keyword.get(opts, :x_title))
      |> maybe_add_header("X-Include-Usage", if(include_usage, do: "true", else: nil))

    base_headers ++ optional_headers
  end

  @doc """
  Builds headers from an Account struct's settings.
  """
  def build_headers_from_account(%{api_key: api_key, settings: settings}) do
    opts =
      []
      |> maybe_add_opt(:http_referer, settings["http_referer"])
      |> maybe_add_opt(:x_title, settings["x_title"])

    build_headers(api_key, opts)
  end

  @doc """
  Builds headers from an Endpoint struct's provider_settings.

  Resolves the API key by uuid lookup against `PhoenixKit.Integrations`,
  falling back to the legacy `endpoint.api_key` column when the
  integration row is missing or has no key.

  HTTP-Referer and X-Title fall back to PhoenixKit.Settings (`site_url`
  and `project_title`) when the endpoint's `provider_settings` don't
  carry a non-blank override — the endpoint form treats those settings
  as the source of defaults, and the per-endpoint fields as overrides.
  """
  def build_headers_from_endpoint(%{provider_settings: settings} = endpoint) do
    settings = settings || %{}

    api_key = resolve_api_key(endpoint)

    http_referer =
      Values.blank_to_nil(settings["http_referer"]) ||
        Values.blank_to_nil(PhoenixKit.Settings.get_setting_cached("site_url"))

    x_title =
      Values.blank_to_nil(settings["x_title"]) ||
        Values.blank_to_nil(PhoenixKit.Settings.get_setting_cached("project_title"))

    opts =
      []
      |> maybe_add_opt(:http_referer, http_referer)
      |> maybe_add_opt(:x_title, x_title)

    build_headers(api_key, opts)
  end

  @doc false
  # Public so non-REST callers (e.g. PhoenixKitAI.Realtime.Session, which
  # talks to xAI over WebSocket instead of through this module's REST
  # helpers) can resolve the same API key without duplicating the
  # integration_uuid / legacy-provider / endpoint.api_key fallback chain.
  def resolve_api_key(endpoint) do
    # Prefer the explicit `integration_uuid` reference. Fall back to the
    # legacy `provider` field (which carried a uuid before the dedicated
    # column existed) for any endpoint that wasn't reached by V107's
    # backfill. Final fallback is the deprecated `endpoint.api_key`
    # column with a per-endpoint warning log.
    case maybe_get_credentials(endpoint.integration_uuid) do
      {:ok, %{"api_key" => key}} when is_binary(key) and key != "" ->
        key

      _ ->
        resolve_via_legacy_provider(endpoint)
    end
  end

  defp resolve_via_legacy_provider(endpoint) do
    case maybe_get_credentials(endpoint.provider) do
      {:ok, %{"api_key" => key}} = result when is_binary(key) and key != "" ->
        # Legacy path resolved — promote the resolved uuid to
        # `endpoint.integration_uuid` so future requests take the
        # clean uuid path. Best-effort; failure here doesn't block
        # the request.
        maybe_promote_legacy_provider(endpoint, result)
        key

      _ ->
        warn_legacy_api_key(endpoint)
        endpoint.api_key
    end
  end

  defp maybe_get_credentials(nil), do: {:error, :not_configured}
  defp maybe_get_credentials(""), do: {:error, :not_configured}

  # Cached briefly (PhoenixKitAI.Cache): a call reads the credentials to validate
  # the endpoint and again to build its headers; a change on core's integrations
  # topic, or the TTL, drops the entry.
  defp maybe_get_credentials(key) when is_binary(key) do
    PhoenixKitAI.Cache.credentials(key, fn -> PhoenixKit.Integrations.get_credentials(key) end)
  end

  # Lazy on-read promotion: when integration_uuid is nil but the
  # legacy `provider` resolves to credentials, write the resolved
  # uuid back to the endpoint so the next call takes the direct path.
  # Safe to fail silently — the request that triggered this still
  # got its api_key from the legacy path.
  defp maybe_promote_legacy_provider(%{integration_uuid: nil} = endpoint, _resolved) do
    integration_uuid = lookup_uuid_for_provider(endpoint.provider)

    if is_binary(integration_uuid) do
      try do
        repo = PhoenixKit.RepoHelper.repo()

        {count, _} =
          from(e in PhoenixKitAI.Endpoint,
            where: e.uuid == ^endpoint.uuid and is_nil(e.integration_uuid)
          )
          |> repo.update_all(
            set: [
              integration_uuid: integration_uuid,
              updated_at: DateTime.utc_now()
            ]
          )

        if count > 0 do
          # a cached copy still says `integration_uuid: nil`
          PhoenixKitAI.Cache.invalidate_endpoint(endpoint.uuid)
          log_lazy_promotion(endpoint, integration_uuid)
        end
      rescue
        e ->
          # Lazy promotion is best-effort — the request that triggered
          # this already got its api_key from the legacy fallback path,
          # so we don't want a write failure here to cascade into a
          # request-path crash. Log with grep-able context (endpoint
          # uuid + exception type) so operators can correlate stuck
          # promotions with infra issues. Don't include
          # `Exception.message/1` raw — some exception structs embed
          # query bindings that could leak provider/api_key context.
          #
          # Rate-limited via `:persistent_term` so a stuck endpoint
          # (e.g. read-only replica routing failures) doesn't flood
          # the logs with one warning per chat completion. One warning
          # per endpoint per VM lifetime is enough to surface the
          # underlying infra issue.
          warn_promotion_failed_once(endpoint.uuid, e.__struct__)
          :ok
      catch
        :exit, reason ->
          # Sandbox-owner exit at test boundaries falls here. Same
          # justification as the rescue above — don't crash the
          # request, but leave a breadcrumb.
          Logger.debug(fn ->
            "[OpenRouterClient] lazy promotion exited: " <>
              "endpoint_uuid=#{endpoint.uuid}, reason=#{inspect(reason)}"
          end)

          :ok
      end
    end

    :ok
  end

  defp maybe_promote_legacy_provider(_endpoint, _resolved), do: :ok

  defp lookup_uuid_for_provider(provider) when is_binary(provider) do
    # Delegates to core's dual-input primitive. Previously this helper
    # carried its own regex + dispatch + provider:name split; the same
    # pair existed verbatim on `PhoenixKitAI.resolve_provider_to_uuid/1`.
    # Centralising into `Integrations.resolve_to_uuid/1` removes the
    # duplication and eliminates the "fourth provider tempts a third
    # copy-paste" risk.
    case PhoenixKit.Integrations.resolve_to_uuid(provider) do
      {:ok, uuid} -> uuid
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp lookup_uuid_for_provider(_), do: nil

  defp log_lazy_promotion(endpoint, integration_uuid) do
    PhoenixKit.Activity.log("ai", "integration.legacy_migrated",
      mode: "auto",
      resource_type: "endpoint",
      resource_uuid: endpoint.uuid,
      metadata: %{
        "migration_kind" => "reference_migrated",
        "source" => "lazy_on_read",
        "integration_uuid" => integration_uuid,
        "actor_role" => "system"
      }
    )

    :ok
  end

  # Warn at most once per endpoint per VM. The legacy fallback path runs
  # on every chat completion, and a per-request warning floods logs for
  # endpoints that haven't migrated to Integrations yet. `:persistent_term`
  # gives us O(1) check + write and survives across processes.
  @doc false
  def warn_legacy_api_key(%{uuid: uuid, name: name, api_key: key})
      when is_binary(key) and key != "" do
    key_term = {__MODULE__, :legacy_warned, uuid}

    case :persistent_term.get(key_term, :unwarned) do
      :warned ->
        :ok

      :unwarned ->
        :persistent_term.put(key_term, :warned)

        Logger.warning(
          "[PhoenixKitAI] endpoint #{inspect(name)} (#{uuid}) is using the " <>
            "deprecated endpoint.api_key field. Migrate it to a " <>
            "PhoenixKit.Integrations connection; the api_key column will be " <>
            "removed in a future major version."
        )
    end
  end

  def warn_legacy_api_key(_), do: :ok

  # One warning per endpoint per VM for lazy-promotion write failures.
  # Same mechanism as `warn_legacy_api_key/1` — `:persistent_term`
  # gives O(1) check + write, survives across processes. Operators
  # see one warning when promotion first fails for an endpoint and
  # can investigate; the request hot path stays quiet on subsequent
  # calls even if the underlying infra issue persists.
  defp warn_promotion_failed_once(uuid, exception_struct) do
    key_term = {__MODULE__, :promotion_failed, uuid}

    case :persistent_term.get(key_term, :unwarned) do
      :warned ->
        :ok

      :unwarned ->
        :persistent_term.put(key_term, :warned)

        Logger.warning(fn ->
          "[OpenRouterClient] lazy promotion of integration_uuid failed: " <>
            "endpoint_uuid=#{uuid}, " <>
            "exception=#{inspect(exception_struct)}"
        end)
    end
  end

  @doc """
  Returns the base URL for OpenRouter API.
  """
  def base_url, do: @base_url

  @doc """
  Formats a model for display in a select dropdown.

  Returns `{label, value}` tuple.
  """
  def model_option(%AIModel{} = model) do
    label =
      if model.name && model.name != "" do
        provider = extract_provider(model.id)
        "#{model.name} (#{provider})"
      else
        model.id || "Unknown"
      end

    {label, model.id || ""}
  end

  def model_option(model) when is_map(model) do
    label =
      case model do
        %{"name" => name, "id" => id} when name != "" ->
          provider = extract_provider(id)
          "#{name} (#{provider})"

        %{"id" => id} ->
          id

        _ ->
          "Unknown"
      end

    value = model["id"] || ""

    {label, value}
  end

  @doc """
  Extracts the provider name from a model ID.

  ## Examples

      iex> extract_provider("anthropic/claude-3-opus")
      "Anthropic"

      iex> extract_provider("openai/gpt-4")
      "OpenAI"
  """
  def extract_provider(model_id) when is_binary(model_id) do
    case String.split(model_id, "/") do
      [provider | _] -> humanize_provider(provider)
      _ -> "Unknown"
    end
  end

  def extract_provider(_), do: "Unknown"

  @doc """
  Extracts the model name without provider prefix.
  """
  def extract_model_name(model_id) when is_binary(model_id) do
    case String.split(model_id, "/") do
      [_provider, name | _] -> name
      [name] -> name
      _ -> model_id
    end
  end

  def extract_model_name(_), do: "Unknown"

  # Private functions

  @doc false
  # A provider's list read whole, for an adapter that parses it itself: the
  # body of a 200, or the refusal read as a call's would be
  # (`Completion.handle_error_status/3`), so a restricted key's missing
  # permission is named.
  @spec get_raw(String.t(), [{String.t(), String.t()}], String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def get_raw(url, headers, label) do
    case http_get(url, headers) do
      {:ok, %{status_code: 200, body: body}} ->
        {:ok, body}

      {:ok, %{status_code: status, body: body}} ->
        Completion.handle_error_status(status, body, label)

      {:error, reason} ->
        Logger.warning("#{label} transport error: #{MessageShape.describe(reason)}")
        {:error, {:connection_error, reason}}
    end
  end

  defp http_get(url, headers) do
    # Convert headers list to map format for Req
    headers_map = Map.new(headers)

    base_opts = [
      headers: headers_map,
      # Discovery shares the saved endpoint's host policy with completions.
      # A redirect must not turn an allowed URL into an internal request.
      redirect: false,
      # The body is read here as text: Req's own decoding turns an HTML 502
      # sent as JSON into a decode error carrying the whole body.
      decode_body: false,
      # Req would retry the GET by itself, three times and honouring any
      # Retry-After uncapped: the 15 s timeout above would become a minute
      # or more on a dead host, longer on a 429.
      retry: false,
      receive_timeout: @timeout,
      connect_options: [timeout: @timeout]
    ]

    # `:req_options` is empty in production. Tests opt in via
    # `Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, Stub})`
    # to route through `Req.Test` stubs without external HTTP traffic.
    opts = Keyword.merge(base_opts, Application.get_env(:phoenix_kit_ai, :req_options, []))

    case Req.get(url, opts) do
      {:ok, %Req.Response{status: status, body: body}} ->
        # Req automatically decodes JSON, so encode it back to string for consistency
        body_string =
          if is_map(body) or is_list(body) do
            JSON.encode!(body)
          else
            to_string(body)
          end

        {:ok, %{status_code: status, body: body_string}}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout}

      {:error, %Req.TransportError{reason: reason}} ->
        Logger.error("HTTP request failed: #{MessageShape.describe(reason)}")
        {:error, reason}

      {:error, reason} ->
        Logger.error("HTTP request failed: #{MessageShape.describe(reason)}")
        {:error, reason}
    end
  end

  defp valid_key_answer(body) do
    case Json.decode(body) do
      {:ok, %{"data" => data}} when is_list(data) ->
        Logger.debug("API key valid - found #{length(data)} models")
        {:ok, %{valid: true, models_count: length(data)}}

      # An error sent with a 200 (OpenRouter does) is no valid key.
      {:ok, %{"error" => %{"code" => 401}}} ->
        {:error, :invalid_api_key}

      {:ok, %{"error" => error} = map}
      when not is_nil(error) and not is_map_key(map, "data") ->
        {:error, {:api_error, error_status(error)}}

      {:ok, _data} ->
        {:ok, %{valid: true}}

      {:error, _} ->
        {:error, :invalid_json_response}
    end
  end

  defp error_status(%{"code" => code}) when is_integer(code) and code in 100..599, do: code
  defp error_status(_error), do: 502

  defp normalize_models(models, model_type, kind) do
    # A row that is not a model with an id (`null`, `{"name": …}`) would
    # crash the reads below: it is left out.
    models
    |> Enum.filter(&match?(%{"id" => id} when is_binary(id) and id != "", &1))
    |> Enum.map(&{&1, catalogue_capabilities(kind, &1)})
    |> Enum.filter(fn {model, caps} -> model_matches_type?(model, model_type, caps) end)
    |> Enum.map(fn {model, capabilities} ->
      top_provider = model["top_provider"] || %{}

      %AIModel{
        id: model["id"],
        name: model["name"] || extract_model_name(model["id"]),
        description: model["description"],
        context_length: model["context_length"] || capabilities.context_length,
        max_completion_tokens:
          top_provider["max_completion_tokens"] || model["max_output_tokens"],
        supported_parameters: model["supported_parameters"] || [],
        pricing: normalize_pricing(model),
        architecture: model["architecture"] || %{},
        top_provider: top_provider,
        capabilities: capabilities
      }
    end)
  end

  # OpenRouter's, DeepSeek's and Mistral's rows describe what a model can
  # do; any other OpenAI-compatible `/models` is read as saying nothing.
  defp catalogue_capabilities(:openrouter, model), do: Capabilities.from_openrouter(model)
  defp catalogue_capabilities(:deepseek, model), do: Capabilities.from_deepseek(model)
  defp catalogue_capabilities(:mistral, model), do: Capabilities.from_mistral(model)
  defp catalogue_capabilities(_kind, _model), do: %Capabilities{}

  # Anthropic's native `/v1/models`: Bearer works there as on the
  # compatibility layer, plus the headers the core registry declares for the
  # provider's key check (`validation.extra_headers`, ported from
  # BeamLabEU/phoenix_kit_ai#42) — with this module's `anthropic-version`
  # when the registry has none (a core that does not know Anthropic yet).
  # Pages of up to 1000 are
  # followed by `last_id` while `has_more`. Without a `lifecycle` filter the
  # list leaves retired models out, so all three stages are asked for, one
  # `lifecycle[]` each (the API refuses a bare `lifecycle` and a joined list
  # with a 400); a server that refuses the filter is asked again without it.
  @anthropic_version "2023-06-01"
  @anthropic_lifecycles Enum.map(~w(active deprecated retired), &{"lifecycle[]", &1})
  @anthropic_page_size 1000
  @anthropic_max_pages 20

  defp fetch_anthropic_models(api_key, base_url, opts, model_type) do
    headers =
      build_headers(api_key, Keyword.put(opts, :include_usage, false)) ++
        anthropic_headers()

    url = "#{String.trim_trailing(base_url, "/")}/models"

    result =
      case anthropic_pages(url, headers, @anthropic_lifecycles, nil, [], 1) do
        {:error, {:api_error, 400}} -> anthropic_pages(url, headers, [], nil, [], 1)
        other -> other
      end

    with {:ok, rows} <- result do
      {:ok, normalize_anthropic_models(rows, model_type)}
    end
  end

  defp anthropic_headers do
    registry =
      case Providers.get("anthropic") do
        %{validation: %{extra_headers: headers}} when is_list(headers) -> headers
        _ -> []
      end

    if Enum.any?(registry, fn {name, _value} -> String.downcase(name) == "anthropic-version" end),
      do: registry,
      else: [{"anthropic-version", @anthropic_version} | registry]
  rescue
    _ -> [{"anthropic-version", @anthropic_version}]
  end

  defp anthropic_pages(_url, _headers, _filter, _after_id, _acc, page)
       when page > @anthropic_max_pages,
       do: {:error, :invalid_response_format}

  defp anthropic_pages(url, headers, filter, after_id, acc, page) do
    query =
      [{"limit", @anthropic_page_size}] ++
        filter ++ if(after_id, do: [{"after_id", after_id}], else: [])

    case http_get("#{url}?#{URI.encode_query(query)}", headers) do
      {:ok, %{status_code: 200, body: body}} ->
        case decode_anthropic_page(body) do
          {:ok, rows, nil} ->
            {:ok, acc ++ rows}

          {:ok, rows, last_id} ->
            anthropic_pages(url, headers, filter, last_id, acc ++ rows, page + 1)

          error ->
            error
        end

      {:ok, %{status_code: 401}} ->
        {:error, :invalid_api_key}

      {:ok, %{status_code: status}} ->
        Logger.warning("Anthropic models fetch failed: #{status}")
        {:error, {:api_error, status}}

      {:error, reason} ->
        Logger.warning("Anthropic models fetch transport error: #{MessageShape.describe(reason)}")

        {:error, {:connection_error, reason}}
    end
  end

  # `{:ok, rows, last_id}`, with `last_id` nil on the last page.
  defp decode_anthropic_page(body) do
    case Json.decode(body) do
      {:ok, %{"data" => rows, "has_more" => true, "last_id" => last_id}}
      when is_list(rows) and is_binary(last_id) ->
        {:ok, rows, last_id}

      # More pages, but no cursor to ask for them: the list is cut short,
      # and taking it as complete would drop the rest of the models.
      {:ok, %{"has_more" => true}} ->
        {:error, :invalid_response_format}

      {:ok, %{"data" => rows}} when is_list(rows) ->
        {:ok, rows, nil}

      {:ok, _} ->
        {:error, :invalid_response_format}

      {:error, _} ->
        {:error, :invalid_json_response}
    end
  end

  # Anthropic lists no prices (unknown, not free: the card shows none) and
  # no sampling parameters.
  defp normalize_anthropic_models(rows, model_type) do
    rows
    |> Enum.filter(fn row ->
      is_binary(row["id"]) and
        model_matches_type?(row, model_type, Capabilities.from_anthropic(row))
    end)
    |> Enum.map(fn row ->
      %AIModel{
        id: row["id"],
        name: row["display_name"] || row["id"],
        context_length: row["max_input_tokens"],
        max_completion_tokens: row["max_tokens"],
        pricing: %{"prompt" => nil, "completion" => nil},
        capabilities: Capabilities.from_anthropic(row)
      }
    end)
  end

  # Filter models by type based on architecture.modality
  # OpenRouter models have architecture.modality indicating input->output types:
  # - "text->text" = pure text chat/completion
  # - "text+image->text" = multimodal input, text output (vision models)
  # - "text->text+image" = pure text-to-image generation
  # - "text+image->text+image" = multimodal with image generation (can edit images)

  # Native catalogues have capability fields instead of OpenRouter's
  # architecture. Use their answers first, retaining the old heuristics
  # where the provider has not described the model.
  defp model_matches_type?(model, :text, caps) do
    text? =
      case {caps.text_output, output_modalities(model)} do
        {false, _outputs} -> false
        {_text, ["text"]} -> true
        {_text, [_ | _]} -> false
        {true, []} -> true
        _ -> model_matches_type?(model, :text)
      end

    text? and caps.image_output != :yes and not tts_model?(model)
  end

  defp model_matches_type?(model, :vision, caps) do
    case caps.vision do
      :yes -> caps.text_output != false and caps.image_output != :yes
      :no -> false
      :unknown -> model_matches_type?(model, :vision)
    end
  end

  defp model_matches_type?(model, :image_gen, caps) do
    case caps.image_output do
      :yes -> true
      :no -> false
      :unknown -> model_matches_type?(model, :image_gen)
    end
  end

  defp model_matches_type?(model, type, _caps), do: model_matches_type?(model, type)

  defp model_matches_type?(_model, :all), do: true

  defp model_matches_type?(model, :text) do
    # A TTS model would otherwise slip into the chat list — Mistral's
    # Voxtral TTS models carry no modality and would match the [] branch
    # below — so exclude them explicitly to keep the chat picker clean.
    not tts_model?(model) and
      case output_modalities(model) do
        # Text out, whatever goes in: a model that also takes images
        # ("text+image->text") is a chat model too.
        ["text"] -> true
        # No modality field at all (Mistral, DeepSeek — OpenAI-compatible
        # /models endpoints don't return architecture metadata). Treat as
        # text by default since callers asking for `:text` against an
        # endpoint that doesn't expose modality just want "show all the
        # chat models the API listed" — except xAI's `/models` mixes
        # chat models into the same no-modality response as its
        # `grok-imagine-*` image/video generation models, so those need
        # explicit exclusion here.
        [] -> not generative_media_model?(model)
        _ -> false
      end
  end

  defp model_matches_type?(model, :vision) do
    get_modality(model) == "text+image->text"
  end

  defp model_matches_type?(model, :image_gen) do
    case get_modality(model) do
      # Include both pure text-to-image and multimodal image generation
      "text->text+image" -> true
      "text+image->text+image" -> true
      # No modality field at all — same xAI gap `:text`'s "" branch works
      # around below. Without this, `grok-imagine-image`/`-quality` never
      # matched here either, so picking "Image generation" for xAI always
      # returned an empty list despite the models genuinely existing.
      "" -> xai_image_gen_model?(model)
      _ -> false
    end
  end

  # Neither Mistral's nor OpenRouter's `/models` exposes a reliable
  # audio/TTS modality flag, so classify by the model id/name instead:
  # Mistral's TTS models are `voxtral-*-tts-*`, and the convention of
  # putting "tts" in the identifier is consistent across providers.
  # (Speech-to-text / transcription models — `*-transcribe-*` — are NOT
  # matched here; they have no dedicated type yet and stay out of the
  # TTS picker.)
  defp model_matches_type?(model, :tts), do: tts_model?(model)

  defp tts_model?(model) do
    "#{model["id"]} #{model["name"]}"
    |> String.downcase()
    |> String.contains?("tts")
  end

  # xAI's `/models` response has no `architecture.modality` field on any
  # model, so `grok-imagine-image`/`grok-imagine-video` (and their
  # `-quality`/`-1.5` variants) would otherwise fall through to the
  # no-modality "assume text" branch above.
  defp generative_media_model?(model) do
    xai_image_gen_model?(model) or xai_video_gen_model?(model)
  end

  # `image_price` only appears on image-gen entries; the id substring
  # check catches any without it (and is what `:image_gen`'s no-modality
  # branch reuses to actually surface these models, not just exclude
  # them from `:text`).
  defp xai_image_gen_model?(model) do
    Map.has_key?(model, "image_price") or id_contains?(model["id"], "-image")
  end

  # Video-gen entries carry no pricing fields at all — id substring only.
  # No dedicated `:video_gen` model type exists yet, so these stay
  # excluded from every current filter (not just `:text`).
  defp xai_video_gen_model?(model) do
    id_contains?(model["id"], "-video")
  end

  defp id_contains?(id, substring) when is_binary(id) do
    String.contains?(String.downcase(id), substring)
  end

  defp id_contains?(_id, _substring), do: false

  defp get_modality(model) do
    architecture = model["architecture"] || %{}
    architecture["modality"] || ""
  end

  # OpenRouter lists `output_modalities`; the older `modality` string carries
  # the same on its right side ("text+image->text"). `[]` when the model
  # declares neither.
  defp output_modalities(%{"output_modalities" => outputs}) when is_list(outputs), do: outputs

  defp output_modalities(model) do
    architecture = model["architecture"] || %{}

    case {architecture["output_modalities"], get_modality(model)} do
      {outputs, _modality} when is_list(outputs) and outputs != [] ->
        outputs

      {_outputs, ""} ->
        []

      {_outputs, modality} ->
        modality |> String.split("->") |> List.last() |> String.split("+")
    end
  end

  defp provider_from_model(model, fallback_provider) do
    case String.split(model.id, "/", parts: 2) do
      # OpenRouter shape: "anthropic/claude-3-opus" → "anthropic"
      [provider, _name] -> provider
      # Mistral / DeepSeek shape: "mistral-large-latest" with no slash.
      # Group everything under the endpoint's provider key so the form's
      # provider picker has one entry containing all the models. Falls
      # back to "other" only when no fallback was passed.
      [_no_slash] -> fallback_provider || "other"
      _ -> fallback_provider || "other"
    end
  end

  @doc """
  Fetches details for a specific model by ID.

  Returns `{:ok, model}` or `{:error, reason}`.
  """
  def fetch_model(api_key, model_id, opts \\ []) do
    with {:ok, models} <- fetch_models(api_key, opts),
         model when not is_nil(model) <- Enum.find(models, fn m -> m.id == model_id end) do
      {:ok, model}
    else
      nil -> {:error, :model_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Checks if a model supports a specific parameter.

  ## Examples

      iex> model_supports_parameter?(model, "temperature")
      true

      iex> model_supports_parameter?(model, "tools")
      false
  """
  def model_supports_parameter?(%AIModel{} = model, param) do
    param in model.supported_parameters
  end

  def model_supports_parameter?(model, param) when is_map(model) do
    supported = model["supported_parameters"] || []
    param in supported
  end

  @doc """
  Gets the effective max tokens for a model.

  Returns the model's max_completion_tokens if available,
  otherwise falls back to a percentage of context_length.
  """
  def get_model_max_tokens(%AIModel{} = model) do
    cond do
      model.max_completion_tokens ->
        model.max_completion_tokens

      model.context_length ->
        div(model.context_length, 4)

      true ->
        4096
    end
  end

  def get_model_max_tokens(model) when is_map(model) do
    cond do
      model["max_completion_tokens"] ->
        model["max_completion_tokens"]

      model["context_length"] ->
        div(model["context_length"], 4)

      true ->
        4096
    end
  end

  defp normalize_pricing(nil), do: %{"prompt" => nil, "completion" => nil}

  # OpenRouter (and Mistral/DeepSeek, which mirror its shape) nest pricing
  # under a `pricing` map of dollars-per-token.
  defp normalize_pricing(%{"pricing" => pricing}) when is_map(pricing) do
    %{
      "prompt" => parse_price(pricing["prompt"]),
      "completion" => parse_price(pricing["completion"])
    }
  end

  # xAI's `/models` has no `pricing` map — it reports flat
  # `prompt_text_token_price` / `completion_text_token_price` fields in
  # USD cents per 100,000,000 tokens (confirmed against `image_price`,
  # which resolves to clean per-image cent amounts under the same
  # divisor). Convert to the same dollars-per-token shape as the
  # OpenRouter branch above so downstream formatting doesn't need to
  # know which provider a model came from.
  defp normalize_pricing(%{"prompt_text_token_price" => _} = model) do
    %{
      "prompt" => flat_token_price_to_dollars(model["prompt_text_token_price"]),
      "completion" => flat_token_price_to_dollars(model["completion_text_token_price"])
    }
  end

  # A row that names no price at all (OpenAI's `/models`, for one): the
  # price is unknown, not free, so the model card shows no price badge
  # rather than "$0.00" (ported from BeamLabEU/phoenix_kit_ai#42).
  defp normalize_pricing(_model), do: %{"prompt" => nil, "completion" => nil}

  defp flat_token_price_to_dollars(value) when is_number(value), do: value / 10_000_000_000
  defp flat_token_price_to_dollars(_), do: 0

  defp parse_price(nil), do: 0
  defp parse_price(price) when is_number(price), do: price

  defp parse_price(price) when is_binary(price) do
    case Float.parse(price) do
      {float, _} -> float
      :error -> 0
    end
  end

  defp parse_price(_), do: 0

  @doc """
  Converts a provider slug to a human-friendly name.

  OpenRouter model IDs use slugs like "arcee-ai/model-name". This function
  converts the slug portion to a human-readable provider name.

  ## Examples

      iex> humanize_provider("openai")
      "OpenAI"

      iex> humanize_provider("meta-llama")
      "Meta Llama"

      iex> humanize_provider("arcee-ai")
      "Arcee AI"
  """
  def humanize_provider("openai"), do: "OpenAI"
  def humanize_provider("anthropic"), do: "Anthropic"
  def humanize_provider("google"), do: "Google"
  def humanize_provider("meta-llama"), do: "Meta Llama"
  def humanize_provider("mistralai"), do: "Mistral AI"
  def humanize_provider("cohere"), do: "Cohere"
  def humanize_provider("deepseek"), do: "DeepSeek"
  def humanize_provider("x-ai"), do: "xAI"
  def humanize_provider("nvidia"), do: "NVIDIA"
  def humanize_provider("microsoft"), do: "Microsoft"
  def humanize_provider("amazon"), do: "Amazon"
  def humanize_provider("alibaba"), do: "Alibaba"
  def humanize_provider("baidu"), do: "Baidu"
  def humanize_provider("tencent"), do: "Tencent"
  def humanize_provider("ibm-granite"), do: "IBM Granite"
  def humanize_provider("ai21"), do: "AI21 Labs"
  def humanize_provider("perplexity"), do: "Perplexity"
  def humanize_provider("inflection"), do: "Inflection"
  def humanize_provider("qwen"), do: "Qwen"
  def humanize_provider("nousresearch"), do: "Nous Research"
  def humanize_provider("arcee-ai"), do: "Arcee AI"
  def humanize_provider("aion-labs"), do: "Aion Labs"
  def humanize_provider("allenai"), do: "Allen AI"
  def humanize_provider("eleutherai"), do: "EleutherAI"
  def humanize_provider("cognitivecomputations"), do: "Cognitive Computations"
  def humanize_provider("thedrummer"), do: "TheDrummer"
  def humanize_provider("neversleep"), do: "NeverSleep"
  def humanize_provider("anthracite-org"), do: "Anthracite"
  def humanize_provider("arliai"), do: "ArliAI"
  def humanize_provider("mancer"), do: "Mancer"
  def humanize_provider("openrouter"), do: "OpenRouter"
  def humanize_provider("minimax"), do: "MiniMax"
  def humanize_provider("moonshotai"), do: "Moonshot AI"
  def humanize_provider("deepcogito"), do: "DeepCogito"
  def humanize_provider("liquid"), do: "Liquid"
  def humanize_provider("essentialai"), do: "Essential AI"
  def humanize_provider("tngtech"), do: "TNG Tech"
  def humanize_provider("kwaipilot"), do: "KwaiPilot"
  def humanize_provider("z-ai"), do: "Z-AI"
  def humanize_provider("nex-agi"), do: "Nex AGI"
  def humanize_provider("prime-intellect"), do: "Prime Intellect"

  def humanize_provider(provider) when is_binary(provider) do
    provider
    |> String.split("-")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def humanize_provider(_), do: "Unknown"

  defp maybe_add_header(headers, _name, nil), do: headers
  defp maybe_add_header(headers, _name, ""), do: headers

  defp maybe_add_header(headers, name, value) do
    case header_value(value) do
      "" -> headers
      value -> [{name, value} | headers]
    end
  end

  # A header value is visible ASCII and spaces; the HTTP client refuses
  # anything else and the whole call fails. `HTTP-Referer` and `X-Title`
  # come from the site settings, where a project title in Cyrillic or with
  # accents is ordinary, so such a value goes percent-encoded (UTF-8) rather
  # than failing the call or being dropped. Visible ASCII stays as it is;
  # every other byte is encoded — spaces too — and `%` itself as `%25`, so
  # `URI.decode/1` gives the value back.
  # Surrounding whitespace is trimmed; a value of only whitespace is no header.
  defp header_value(value) do
    value = value |> to_string() |> String.trim()

    if value =~ ~r/\A[\x20-\x7E]*\z/,
      do: value,
      else: URI.encode(value, &(&1 in 0x21..0x7E and &1 != ?%))
  end

  defp maybe_add_opt(opts, _key, nil), do: opts
  defp maybe_add_opt(opts, _key, ""), do: opts
  defp maybe_add_opt(opts, key, value), do: Keyword.put(opts, key, value)
end
