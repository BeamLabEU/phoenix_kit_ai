defmodule PhoenixKitAI.Judging do
  @moduledoc """
  Rating and sorting with a model: `judge/4` scores a subject against named
  criteria, `classify/4` picks labels from a fixed list. Both ask for a JSON
  object, check every number and label the model gives back, and do the
  arithmetic themselves: the model never computes a total, and a score out
  of range or a label that is not on the list is an error, not data.

  ## The subject

    * images: anything `PhoenixKitAI.describe_image/3` takes (bytes, a URL,
      `%{data:, content_type:}`, a list of them), sent to a vision model;
    * `{:text, "…"}`: text only, sent through `PhoenixKitAI.complete/3`;
    * `%{images: [...], text: "…"}`: both (the text goes before the
      criteria, as context: a caption, a description).

  ## Criteria

  A list of maps (string or atom keys) or plain names:

      [%{key: "composition", name: "Composition",
         description: "Balance, framing, use of space", weight: 2},
       "lighting"]

  `key` is how the score comes back (derived from the name when missing; a
  name with letters that have no ASCII form — another script, or ß and the
  like — gets `criterion_1`, `criterion_2`, … by its place in the list, so
  give those a key of your own to rely on),
  `scale` defaults to `{1, 10}`, `weight` to 1. `criteria(:photography)` is
  the eight-criterion set of the BANK's 2025 rating test.

  Every option of the underlying verb passes through (`model:`, `provider:`,
  `temperature:`, `run:`, `step:`, `source:` …); `fallback_models:` works on
  both paths (a subject of text alone has its models tried here, as
  `complete/3` has none: `complete_trying/5`).
  """

  @photography [
    {"technical_excellence", "Technical excellence",
     "Focus, exposure, sharpness, noise; is it technically well made?"},
    {"lighting", "Lighting", "Quality, direction and mood of the light"},
    {"composition", "Composition", "Framing, balance, lines, use of space"},
    {"creativity", "Creativity", "Originality of the idea and the way it is shot"},
    {"emotional_impact", "Emotional impact", "Does it make the viewer feel something?"},
    {"subject_execution", "Subject execution",
     "How well the subject is presented: pose, styling, timing"},
    {"color_tonal", "Colour and tone", "Colour palette, grading, tonal range"},
    {"overall_impact", "Overall impact", "The picture as a whole"}
  ]

  @type criterion :: %{
          key: String.t(),
          name: String.t(),
          description: String.t() | nil,
          scale: {number(), number()},
          weight: number()
        }

  @doc "A named set of criteria: `:photography` (eight criteria, 1–10)."
  @spec criteria(atom()) :: [criterion()]
  def criteria(:photography) do
    Enum.map(@photography, fn {key, name, description} ->
      %{key: key, name: name, description: description, scale: {1, 10}, weight: 1}
    end)
  end

  @doc """
  Scores `subject` against `criteria`.

  Returns `{:ok, %{scores: %{key => %{score:, reason:}}, total:, weighted:,
  max:, normalized:, summary:, model:, request_uuid:, cost:}}` where `total`
  is the plain sum, `weighted` the weighted mean on the criteria's own
  scale, and `normalized` that mean mapped to 0..1. Options besides the
  verb's: `:instructions` (what the judge should look for, e.g. "for an
  advertising portfolio"), `:reasons` (`false` asks for numbers only,
  cheaper).

  Errors: `{:error, {:invalid_judgement, problems}}` when a score is
  missing, not a number or out of range (the call is still billed and
  logged), plus everything the verb can return.
  """
  @spec judge(String.t() | struct(), term(), [map() | String.t()] | atom(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def judge(endpoint, subject, criteria, opts \\ [])

  def judge(endpoint, subject, preset, opts) when is_atom(preset),
    do: judge(endpoint, subject, criteria(preset), opts)

  def judge(endpoint, subject, criteria, opts) when is_list(criteria) do
    with {:ok, criteria} <- normalize_criteria(criteria) do
      reasons? = Keyword.get(opts, :reasons, true)
      schema = judge_schema(criteria, reasons?)
      prompt = judge_prompt(criteria, opts[:instructions], reasons?)

      with {:ok, answer} <- ask(endpoint, subject, prompt, schema, opts),
           {:ok, scores} <- read_scores(answer.json, criteria) do
        {:ok, Map.merge(totals(scores, criteria), answer_fields(answer, answer.json))}
      end
    end
  end

  @doc """
  Picks labels for `subject` from `labels` (strings, or maps with `key` and
  `description`).

  Options: `multi: true` (any number of labels, default one), `:instructions`,
  `:min_confidence` (labels below it are dropped; default 0). Returns
  `{:ok, %{label:, labels: [%{label:, confidence:}], reason:, …}}`, labels
  sorted by confidence; `label` is the top one (nil when none passed).
  A label the model invents is dropped and reported in `unknown_labels`.
  """
  @spec classify(String.t() | struct(), term(), [map() | String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def classify(endpoint, subject, labels, opts \\ []) do
    with {:ok, labels} <- normalize_labels(labels) do
      multi? = Keyword.get(opts, :multi, false)
      schema = classify_schema(labels)
      prompt = classify_prompt(labels, multi?, opts[:instructions])

      with {:ok, answer} <- ask(endpoint, subject, prompt, schema, opts) do
        read_labels(answer, labels, multi?, Keyword.get(opts, :min_confidence, 0))
      end
    end
  end

  # ── asking ──────────────────────────────────────────────────────────

  defp ask(endpoint, subject, prompt, schema, opts) do
    verb_opts = Keyword.drop(opts, [:instructions, :reasons, :multi, :min_confidence])

    case subject_parts(subject) do
      {:images, images, context} ->
        PhoenixKitAI.describe_image(
          endpoint,
          images,
          Keyword.merge(verb_opts, prompt: with_context(prompt, context), schema: schema)
        )

      {:text, text} ->
        messages = [%{role: "user", content: with_context(prompt, text)}]
        # `complete/3` takes no `fallback_models:`: the models are tried here,
        # by the vision verbs' rules, and refused as they refuse them.
        {models, verb_opts} = Keyword.pop(verb_opts, :fallback_models)

        with {:ok, models} <- fallback_list(models),
             {:ok, response} <-
               complete_trying(
                 endpoint,
                 messages,
                 Keyword.put(verb_opts, :schema, schema),
                 models
               ) do
          {:ok,
           %{
             json: response["json"],
             text: nil,
             model: response["model"],
             request_uuid: response["request_uuid"],
             cost: response_cost(response)
           }}
        end

      :invalid ->
        {:error, :invalid_subject}
    end
  end

  # Every entry a model id, as `describe_image/3` requires: a blank one
  # would send the endpoint's model again under another name.
  defp fallback_list(nil), do: {:ok, []}

  defp fallback_list(models) when is_list(models) do
    if Enum.all?(models, &(is_binary(&1) and String.trim(&1) != "")),
      do: {:ok, models},
      else: {:error, :invalid_fallback_models}
  end

  defp fallback_list(_models), do: {:error, :invalid_fallback_models}

  @doc false
  # `complete/3` again with the next of `models` when the error is one
  # another model could avoid, never on a refusal or a spending limit: the
  # rules of the vision verbs' `fallback_models:`. A fallback that is itself
  # retired or unfit moves on to the next, and with none left the call
  # fails with the first model's error. The Automation chat node uses it too.
  @spec complete_trying(term(), [map()], keyword(), [String.t()], {:error, term()} | nil) ::
          {:ok, map()} | {:error, term()}
  def complete_trying(endpoint, messages, opts, models, first \\ nil) do
    with {:error, reason} = error <- PhoenixKitAI.complete(endpoint, messages, opts) do
      case {PhoenixKitAI.next_model?(reason, first), models} do
        {true, [next | rest]} ->
          opts = Keyword.put(opts, :model, next)
          complete_trying(endpoint, messages, opts, rest, first || error)

        _ ->
          PhoenixKitAI.final_error(error, first)
      end
    end
  end

  defp subject_parts({:text, text}) when is_binary(text), do: {:text, text}

  defp subject_parts(%{} = map) when is_map_key(map, :images) or is_map_key(map, "images") do
    images = Map.get(map, :images) || Map.get(map, "images")
    text = Map.get(map, :text) || Map.get(map, "text")

    case List.wrap(images) do
      [] -> if is_binary(text), do: {:text, text}, else: :invalid
      list -> {:images, list, text}
    end
  end

  defp subject_parts(nil), do: :invalid
  defp subject_parts(images), do: {:images, List.wrap(images), nil}

  defp with_context(prompt, nil), do: prompt
  defp with_context(prompt, ""), do: prompt
  defp with_context(prompt, context), do: "Context:\n#{context}\n\n#{prompt}"

  # What the answer cost: a retried call's whole spend (`attempts_cost`, as
  # the Automation node reads it), else the answer's own cost — booking only
  # the last attempt would under-count a judgement that needed a retry.
  defp response_cost(%{"attempts_cost" => %Decimal{} = cost}), do: cost
  defp response_cost(%{"cost" => %Decimal{} = cost}), do: cost
  defp response_cost(%{"usage" => %{"cost" => cost}}) when is_number(cost), do: cost
  defp response_cost(_), do: nil

  defp answer_fields(answer, json) do
    %{
      summary: string_or_nil(json["summary"]),
      model: answer[:model],
      request_uuid: answer[:request_uuid],
      cost: answer[:cost],
      fallbacks: answer[:fallbacks] || []
    }
  end

  # ── judge ───────────────────────────────────────────────────────────

  defp normalize_criteria([]), do: {:error, {:invalid_criteria, :empty}}

  defp normalize_criteria(list) do
    criteria =
      list |> Enum.with_index(1) |> Enum.map(fn {given, place} -> criterion(given, place) end)

    cond do
      Enum.any?(criteria, &match?({:error, _}, &1)) ->
        {:error, {:invalid_criteria, Enum.filter(criteria, &match?({:error, _}, &1))}}

      length(Enum.uniq_by(criteria, & &1.key)) != length(criteria) ->
        {:error, {:invalid_criteria, :duplicate_keys}}

      true ->
        {:ok, criteria}
    end
  end

  defp criterion(name, place) when is_binary(name), do: criterion(%{name: name}, place)

  defp criterion(%{} = map, place) do
    name = get(map, :name) || get(map, :key)
    key = get(map, :key) || derived_key(name, place)
    {low, high} = scale(get(map, :scale))
    weight = get(map, :weight) || 1

    case criterion_problem(name, key, {low, high}, weight) do
      nil ->
        %{
          key: key,
          name: name,
          description: get(map, :description),
          scale: {low, high},
          weight: weight
        }

      :no_name ->
        {:error, {:no_name, map}}

      problem ->
        {:error, {problem, key}}
    end
  end

  defp criterion(other, _place), do: {:error, {:not_a_criterion, other}}

  defp criterion_problem(name, _key, _scale, _weight) when not is_binary(name) or name == "",
    do: :no_name

  defp criterion_problem(_name, key, _scale, _weight) when not is_binary(key) or key == "",
    do: :no_key

  defp criterion_problem(_name, _key, {low, high}, _weight)
       when not (is_number(low) and is_number(high) and low < high),
       do: :bad_scale

  defp criterion_problem(_name, _key, _scale, weight)
       when not (is_number(weight) and weight >= 0),
       do: :bad_weight

  defp criterion_problem(_name, _key, _scale, _weight), do: nil

  defp scale(nil), do: {1, 10}
  defp scale({low, high}), do: {low, high}
  defp scale([low, high]), do: {low, high}
  defp scale(%{} = map), do: {get(map, :min), get(map, :max)}
  defp scale(_), do: {nil, nil}

  defp judge_schema(criteria, reasons?) do
    # No `minimum` / `maximum`: Anthropic's strict mode refuses them. The
    # range is in the prompt, in each score's `description` (which strict
    # mode takes), and checked in `read_scores/2`.
    score_props =
      Map.new(criteria, fn %{key: key, scale: {low, high}} ->
        score = %{
          "type" => "number",
          "description" => "A number from #{fmt(low)} to #{fmt(high)}"
        }

        value =
          if reasons?,
            do: %{
              "type" => "object",
              "properties" => %{"score" => score, "reason" => %{"type" => "string"}},
              "required" => ["score", "reason"],
              "additionalProperties" => false
            },
            else: score

        {key, value}
      end)

    keys = Enum.map(criteria, & &1.key)

    %{
      "type" => "object",
      "properties" => %{
        "scores" => %{
          "type" => "object",
          "properties" => score_props,
          "required" => keys,
          "additionalProperties" => false
        },
        "summary" => %{"type" => "string"}
      },
      "required" => ["scores", "summary"],
      "additionalProperties" => false
    }
  end

  defp judge_prompt(criteria, instructions, reasons?) do
    lines =
      Enum.map_join(criteria, "\n", fn %{key: key, name: name, description: d, scale: {lo, hi}} ->
        "- #{key} (#{name}, #{fmt(lo)}–#{fmt(hi)})" <> if(d, do: ": #{d}", else: "")
      end)

    """
    You are an expert judge. Rate what you are shown on each criterion below, using the
    whole scale: the low end for poor, the middle for ordinary, the top only for exceptional.
    #{if instructions, do: "\n" <> instructions <> "\n", else: ""}
    Criteria:
    #{lines}

    Answer with JSON only: {"scores": {"<key>": #{if reasons?, do: ~s({"score": <number>, "reason": "<one sentence>"}), else: "<number>"}, ...}, "summary": "<two sentences>"}.
    """
  end

  defp read_scores(json, criteria) when is_map(json) do
    # A model outside strict mode can answer a list here: every score is missing.
    scores = if is_map(json["scores"]), do: json["scores"], else: %{}

    {ok, problems} =
      Enum.reduce(criteria, {%{}, []}, fn %{key: key, scale: {low, high}}, {acc, problems} ->
        {score, reason} =
          case Map.get(scores, key) do
            %{"score" => s} = m -> {s, m["reason"]}
            s -> {s, nil}
          end

        score = number(score)

        cond do
          score == nil -> {acc, [{key, :missing} | problems]}
          score < low or score > high -> {acc, [{key, {:out_of_range, score}} | problems]}
          true -> {Map.put(acc, key, %{score: score, reason: string_or_nil(reason)}), problems}
        end
      end)

    if problems == [], do: {:ok, ok}, else: {:error, {:invalid_judgement, Enum.reverse(problems)}}
  end

  defp read_scores(_json, _criteria), do: {:error, {:invalid_judgement, :no_json}}

  defp totals(scores, criteria) do
    total = Enum.reduce(criteria, 0, fn %{key: k}, acc -> acc + scores[k].score end)
    weight_sum = Enum.reduce(criteria, 0, &(&1.weight + &2))

    weighted =
      if weight_sum > 0,
        do:
          Enum.reduce(criteria, 0, fn c, acc -> acc + scores[c.key].score * c.weight end) /
            weight_sum

    normalized =
      if weight_sum > 0,
        do:
          Enum.reduce(criteria, 0, fn %{key: k, scale: {lo, hi}, weight: w}, acc ->
            acc + (scores[k].score - lo) / (hi - lo) * w
          end) / weight_sum

    %{
      scores: scores,
      total: total,
      max: Enum.reduce(criteria, 0, fn %{scale: {_lo, hi}}, acc -> acc + hi end),
      weighted: weighted && Float.round(weighted / 1, 3),
      normalized: normalized && Float.round(normalized / 1, 4)
    }
  end

  # ── classify ────────────────────────────────────────────────────────

  defp normalize_labels([]), do: {:error, {:invalid_labels, :empty}}

  defp normalize_labels(list) do
    labels =
      Enum.map(list, fn
        label when is_binary(label) -> %{key: label, description: nil}
        %{} = m -> %{key: get(m, :key) || get(m, :name), description: get(m, :description)}
        other -> %{key: other, description: nil}
      end)

    if Enum.all?(labels, &(is_binary(&1.key) and &1.key != "")) and
         length(Enum.uniq_by(labels, & &1.key)) == length(labels),
       do: {:ok, labels},
       else: {:error, {:invalid_labels, :bad_or_duplicate}}
  end

  defp classify_schema(labels) do
    keys = Enum.map(labels, & &1.key)

    entry = %{
      "type" => "object",
      "properties" => %{
        "label" => %{"type" => "string", "enum" => keys},
        "confidence" => %{"type" => "number"}
      },
      "required" => ["label", "confidence"],
      "additionalProperties" => false
    }

    %{
      "type" => "object",
      "properties" => %{
        "labels" => %{"type" => "array", "items" => entry},
        "reason" => %{"type" => "string"}
      },
      "required" => ["labels", "reason"],
      "additionalProperties" => false
    }
  end

  defp classify_prompt(labels, multi?, instructions) do
    list =
      Enum.map_join(labels, "\n", fn %{key: k, description: d} ->
        "- #{k}" <> if(d, do: ": #{d}", else: "")
      end)

    """
    Classify what you are shown. #{if multi?, do: "Choose every label that applies (possibly none).", else: "Choose exactly one label."}
    Use only these labels, spelled exactly as written:
    #{list}
    #{if instructions, do: "\n" <> instructions <> "\n", else: ""}
    Give each chosen label a confidence from 0 to 1.
    Answer with JSON only: {"labels": [{"label": "<label>", "confidence": <0..1>}], "reason": "<one sentence>"}.
    """
  end

  defp read_labels(answer, labels, multi?, min_confidence) do
    json = answer.json

    if is_map(json) and is_list(json["labels"]) do
      known = MapSet.new(labels, & &1.key)

      {good, unknown} =
        json["labels"]
        |> Enum.map(&label_entry/1)
        |> Enum.split_with(fn {l, _c} -> MapSet.member?(known, l) end)

      picked =
        good
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.map(fn {l, c} -> %{label: l, confidence: c && min(max(c, 0), 1)} end)
        |> Enum.filter(&((&1.confidence || 0) >= min_confidence))
        |> Enum.sort_by(&(-(&1.confidence || 0)))
        |> Enum.take(if multi?, do: length(good), else: 1)

      {:ok,
       Map.merge(answer_fields(answer, json), %{
         label: picked |> List.first() |> then(&(&1 && &1.label)),
         labels: picked,
         reason: string_or_nil(json["reason"]),
         unknown_labels: unknown |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1)
       })}
    else
      {:error, {:invalid_classification, :no_labels}}
    end
  end

  defp label_entry(%{"label" => l} = m), do: {l, number(m["confidence"])}
  defp label_entry(l) when is_binary(l), do: {l, nil}
  defp label_entry(_), do: {nil, nil}

  # ── helpers ─────────────────────────────────────────────────────────

  defp get(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  # ASCII, since a strict schema may take no other property name. A name with
  # letters that have no ASCII form would lose them (and collide with its
  # neighbour), so its place in the list names it.
  defp derived_key(name, place) when is_binary(name) do
    plain = name |> String.normalize(:nfd) |> String.replace(~r/\p{Mn}/u, "") |> String.downcase()
    slug = plain |> String.replace(~r/[^a-z0-9]+/u, "_") |> String.trim("_")

    if slug == "" or String.match?(plain, ~r/(?![a-z])\p{L}/u),
      do: "criterion_#{place}",
      else: slug
  end

  defp derived_key(_name, _place), do: nil

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> f
      _ -> nil
    end
  end

  defp number(_), do: nil

  defp string_or_nil(s) when is_binary(s) and s != "", do: s
  defp string_or_nil(_), do: nil

  defp fmt(n) when is_float(n), do: :erlang.float_to_binary(n, [:short])
  defp fmt(n), do: to_string(n)
end
