defmodule PhoenixKitAI.CallCost do
  @moduledoc """
  What a call cost, in US dollars (`Request.cost`, a `Decimal`), and where the
  figure came from. The first source that has a price wins:

    1. `"provider"` — the cost the provider reports in `usage.cost`
       (OpenRouter);
    2. `"catalogue"` — the price the operator's catalogue lists for the model
       (OpenRouter's `pricing`, through `PhoenixKitAI.Capabilities`);
    3. `"manual"` — the price entered on the endpoint
       (`PhoenixKitAI.ManualPrice`);
    4. `"table"` — Anthropic's built-in rates (`PhoenixKitAI.AnthropicPricing`,
       for an Anthropic endpoint), last, so a manual price corrects them.

  The model priced is the one the answer names; when no source prices it,
  the endpoint's model is tried — so an answer naming an unknown model is
  still counted when the endpoint's model has a price, and a money limit is
  not bypassed by it. A catalogue price is per TOKEN (OpenRouter's `pricing`),
  a manual price and Anthropic's rates per 1M tokens: each base has its own
  path (`ManualPrice.cost/3` for the second), and the total is rounded once, to
  the column's 18 places (`Money.round_cost/1`). A call without tokens (an answer with no usage, or
  an empty one) says nothing about its size and gets no cost, not a priced $0.

  Chat, embeddings and the vision verbs (`describe_image/3`, `extract_text/3`,
  `compare_images/4` — chat calls with images; the model sent is the call's
  `model:`, else the endpoint's) are priced here. Making or editing images
  (`generate_image/3`, `edit_image/4`, `process_image/4`) is priced per image
  or per call, which a price per token does not fit: those rows keep only the
  provider's own cost.
  """

  alias PhoenixKitAI.{
    AnthropicPricing,
    Capabilities,
    Completion,
    Endpoint,
    ManualPrice,
    Money,
    Request
  }

  @sources ["catalogue", "manual", "table"]

  @type source :: String.t()

  @doc """
  A call's `cost` and what its usage row's metadata gets: `reported` (the
  provider's cost, dollars) with `cost_source: "provider"`, else the first
  priced source for `model` then for the endpoint's model, else `{nil, %{}}` —
  and `{nil, %{}}` for a call without tokens. The cost is rounded to the
  column's 18 places.
  """
  @spec for_call(
          Endpoint.t() | map(),
          String.t() | nil,
          Decimal.t() | nil,
          integer() | nil,
          integer() | nil
        ) :: {Decimal.t() | nil, map()}
  def for_call(_endpoint, _model, %Decimal{} = reported, _input_tokens, _output_tokens),
    do: {Money.round_cost(reported), %{cost_source: "provider"}}

  def for_call(_endpoint, _model, nil, input_tokens, output_tokens)
      when input_tokens in [nil, 0] and output_tokens in [nil, 0],
      do: {nil, %{}}

  def for_call(endpoint, model, nil, input_tokens, output_tokens) do
    input_tokens = input_tokens || 0
    output_tokens = output_tokens || 0

    [model, Map.get(endpoint, :model)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.find_value({nil, %{}}, &priced(endpoint, &1, input_tokens, output_tokens))
  end

  defp priced(endpoint, model, input_tokens, output_tokens) do
    Enum.find_value(@sources, fn source ->
      case cost(price(source, endpoint, model, input_tokens), input_tokens, output_tokens) do
        nil -> nil
        cost -> {Money.round_cost(cost), %{cost_source: source}}
      end
    end)
  end

  # A catalogue lists dollars per TOKEN; the manual and the table prices are
  # dollars per 1M tokens. Two bases, two functions: a shared one is how a
  # factor of a million goes missing.
  defp cost({:per_token, input, output}, input_tokens, output_tokens) do
    input
    |> Decimal.mult(input_tokens)
    |> Decimal.add(Decimal.mult(output, output_tokens))
  end

  defp cost({:per_million, pricing}, input_tokens, output_tokens),
    do: ManualPrice.cost(pricing, input_tokens, output_tokens)

  defp cost(nil, _input_tokens, _output_tokens), do: nil

  @doc """
  Whether some source prices calls on the endpoint's model: its provider
  reports what a call cost (OpenRouter), or a catalogue, a manual or the
  built-in price is there for it.
  """
  @spec reports_cost?(Endpoint.t() | map()) :: boolean()
  def reports_cost?(%{provider: provider, model: model} = endpoint) do
    (is_binary(provider) and Endpoint.base_provider(provider) == "openrouter") or
      Enum.any?(@sources, &(price(&1, endpoint, model, 0) != nil))
  end

  def reports_cost?(_endpoint), do: false

  @doc "Where a usage row's cost came from (`cost_source`), or nil."
  @spec source(map()) :: source() | nil
  def source(%{metadata: %{"cost_source" => source}}) when is_binary(source), do: source
  def source(%{metadata: %{cost_source: source}}) when is_binary(source), do: source
  def source(_request), do: nil

  # A source's price for the model: `{:per_token, input, output}` or
  # `{:per_million, %{"input" => _, "output" => _}}`, dollars as `Decimal`s.
  defp price("catalogue", endpoint, model, _input_tokens) when is_binary(model) do
    with %Capabilities{prompt_price: input, completion_price: output}
         when is_number(input) and is_number(output) <-
           endpoint |> Capabilities.resolved_base_url() |> Capabilities.lookup(model),
         {:ok, input} <- Money.to_decimal(input),
         {:ok, output} <- Money.to_decimal(output) do
      {:per_token, input, output}
    else
      _ -> nil
    end
  end

  # The manual price names its model: it prices that one, not another model
  # that answered (a fallback) before the table can. A dated snapshot of it is
  # the same model (`Request.other_model/2`): Anthropic answers an alias with
  # one, and the table would otherwise win over the operator's own price.
  defp price("manual", endpoint, model, _input_tokens) do
    with nil <- Request.other_model(Map.get(endpoint, :model), model),
         %{} = pricing <- ManualPrice.get(endpoint) do
      {:per_million, pricing}
    else
      _ -> nil
    end
  end

  defp price("table", %{provider: provider} = endpoint, model, input_tokens)
       when is_binary(provider) do
    if Completion.anthropic?(endpoint) do
      case AnthropicPricing.per_million(model, input_tokens) do
        nil -> nil
        pricing -> {:per_million, pricing}
      end
    end
  end

  defp price(_source, _endpoint, _model, _input_tokens), do: nil
end
