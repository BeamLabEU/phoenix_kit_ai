defmodule PhoenixKitAI.TtsPricing do
  @moduledoc """
  Estimated per-request cost for a completed TTS request, in US dollars
  (`Request.cost`, a `Decimal`, as for chat/embeddings).

  No TTS provider self-reports cost the way OpenRouter's chat completions do (there's
  no `usage` object at all in an `/audio/speech` or xAI `/tts` response) — so unlike
  `Completion.extract_usage/1`, this can't extract a real figure from the response. It
  has to come from a hand-maintained rate table instead.

  **Rates as of 2026-07-16 — verify against each provider's current pricing page
  before trusting for billing-critical use.** These will drift; this table needs
  periodic manual updates, same as any other hardcoded rate table. Sources:

  - Mistral (`voxtral-mini-tts-2603`): $16 / 1M characters — https://mistral.ai/pricing/api/
  - xAI (Grok TTS — one flat rate regardless of model, since xAI TTS has no
    per-model pricing tiers): $15.00 / 1M characters —
    https://docs.x.ai/developers/pricing (**corrected 2026-07-16**: originally
    shipped as $4.20/1M in 0.15.0, sourced from an OpenRouter resale listing rather
    than xAI's own direct-API rate — this module only ever calls xAI's own API, so
    that number was never the applicable one)
  - ElevenLabs, by model: $80 / 1M characters for
    v4, v3 and multilingual v2, $40 / 1M for v4 turbo, v3 conversational, flash and
    turbo — https://elevenlabs.io/pricing/api (read 2026-12-26). A model it does not
    list has no cost. The credits its `character-cost` header reports are kept in the
    request row's metadata, not used as the cost: what a credit is worth depends on
    the plan
  - OpenAI (`gpt-4o-mini-tts`): $0.60 / 1M input text tokens + $12 / 1M audio output
    tokens — https://developers.openai.com/api/docs/models/gpt-4o-mini-tts

  Mistral, xAI and ElevenLabs bill per character, and `input_chars` is exact (`String.length/1`
  on the request text), so their cost is exact given the rate is current. OpenAI bills
  per token on both legs, but `/audio/speech` returns no token counts to read back —
  estimating a token count from characters (further split into an input-text leg and
  an audio-output leg) would compound two guesses, so this uses the commonly-cited
  blended rate (~$0.015/minute of generated audio) applied to a duration estimated
  from `audio_bytes` at the assumed bitrate instead — one estimate, not two. Treat it
  as approximate wherever it's displayed.
  """

  alias PhoenixKitAI.{Endpoint, Money}
  alias PhoenixKitAI.Providers.ElevenLabs

  # Dollars per 1M characters.
  @per_million_chars_by_provider %{
    "mistral" => "16",
    "xai" => "15"
  }

  # Blended input+output estimate, dollars per minute of audio — see moduledoc.
  @openai_per_minute "0.015"

  # This package's own TTS output is always MP3 (the only `response_format` any
  # caller currently requests) at 128kbps — used only to back out a duration
  # estimate from `audio_bytes` for the OpenAI leg above. Wrong for a caller
  # requesting a different format/bitrate; there's no exact source for duration
  # either, since /audio/speech returns none.
  @assumed_mp3_bitrate_bps 128_000

  @doc """
  Estimated cost in dollars for a completed TTS request, rounded to the `cost`
  column's 18 places, or `nil` if `provider` isn't in the rate table — same as
  no cost being available today, not a new failure mode. `input_chars` and
  `audio_bytes` are exactly what `PhoenixKitAI.speak/3` already records in the
  request's metadata.
  """
  @spec cost(String.t() | nil, non_neg_integer(), non_neg_integer()) :: Decimal.t() | nil
  def cost(provider, input_chars, audio_bytes), do: cost(provider, nil, input_chars, audio_bytes)

  @doc "`cost/3` for a provider whose rate depends on the model (ElevenLabs)."
  @spec cost(String.t() | nil, String.t() | nil, non_neg_integer(), non_neg_integer()) ::
          Decimal.t() | nil
  def cost(provider, model, input_chars, audio_bytes)
      when is_binary(provider) and is_integer(input_chars) and is_integer(audio_bytes) do
    case per_million_chars(provider, model) do
      nil ->
        openai_cost(provider, audio_bytes)

      rate ->
        rate
        |> Decimal.new()
        |> Decimal.mult(input_chars)
        |> Decimal.div(1_000_000)
        |> Money.round_cost()
    end
  end

  def cost(_provider, _model, _input_chars, _audio_bytes), do: nil

  @doc "Whether `cost/4` has a rate for the provider and model."
  @spec priced?(String.t() | nil, String.t() | nil) :: boolean()
  def priced?(provider, model \\ nil), do: cost(provider, model, 1_000, 1_000) != nil

  defp per_million_chars(provider, model) do
    if ElevenLabs.provider?(provider),
      do: ElevenLabs.rate_per_million_chars(model),
      else: Map.get(@per_million_chars_by_provider, Endpoint.base_provider(provider))
  end

  # minutes = bytes × 8 / bits per second / 60
  defp openai_cost(provider, audio_bytes) do
    if Endpoint.base_provider(provider) == "openai" do
      @openai_per_minute
      |> Decimal.new()
      |> Decimal.mult(audio_bytes * 8)
      |> Decimal.div(@assumed_mp3_bitrate_bps * 60)
      |> Money.round_cost()
    end
  end
end
