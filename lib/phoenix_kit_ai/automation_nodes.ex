defmodule PhoenixKitAI.AutomationNodes do
  @moduledoc """
  The AI module's nodes for `phoenix_kit_automation` (plain data: this module
  does not depend on Automation; `PhoenixKitAI.automation_nodes/0` hands
  these over and Automation discovers them).

  Every node takes an endpoint, whose model and settings it uses (no
  per-node model: to try another model, make another endpoint), and records
  its call under the run
  (`run:` the run's tag, `step:` the node id), so a run's AI spend is in the
  usage journal by step and model; the cost goes back to Automation for the
  run's own total and budget.

  Media settings (`image`, `audio`) take, after their placeholders are
  filled: a PhoenixKit Storage file uuid, an `http(s)` URL, or a list of
  them. A Storage file is read and its bytes inlined (a provider never gets
  a permanent Storage URL).
  """

  alias PhoenixKitAI.Judging

  @endpoint %{
    key: "endpoint",
    label: "Endpoint",
    type: :select,
    required: true,
    options: {__MODULE__, :endpoint_options, []}
  }
  @image %{
    key: "image",
    label: "Image(s)",
    type: :template,
    required: true,
    default: "{{ file_uuid }}",
    help: "A Storage file uuid, a URL, or a list of them."
  }
  # How the answer comes back: free text, JSON by a schema, or an
  # instruction of one's own. JSON puts the schema's fields straight on the
  # result (`describe.mood`), beside `text` (the raw answer) and `model`.
  @format %{
    key: "format",
    label: "Answer as",
    type: :select,
    default: "text",
    options: [
      {"Text", "text"},
      {"JSON (fields by a schema)", "json"},
      {"Text in a format I describe", "custom"}
    ]
  }
  @format_text %{
    key: "format_text",
    label: "Answer format",
    type: :text,
    show_if: {"format", ["custom"]},
    placeholder: "One sentence, no adjectives.",
    help: "Added to the prompt as an instruction."
  }
  @example_schema %{
    "type" => "object",
    "properties" => %{
      "summary" => %{"type" => "string", "description" => "One or two sentences"},
      "subjects" => %{"type" => "array", "items" => %{"type" => "string"}},
      "mood" => %{"type" => "string"}
    },
    "required" => ["summary", "subjects", "mood"]
  }

  @doc false
  def nodes do
    Enum.map(node_list(), fn n -> Map.put(n, :result_fields, result_fields(n.key)) end)
  end

  # What each node adds to the item, for the editor's Output section.
  defp result_fields(key) when key in ["ai.describe", "ai.chat"],
    do: {__MODULE__, :answer_fields, []}

  defp result_fields("ai.judge"),
    do: [
      {"total", "sum of the scores"},
      {"max", "highest possible total"},
      {"normalized", "total from 0 to 1, for an If"},
      {"weighted", "total with the criteria's weights"},
      {"scores", "each criterion's score and reason"},
      {"summary", "one line"},
      {"model", "the model that answered"}
    ]

  defp result_fields("ai.classify"),
    do: [
      {"label", "the best label"},
      {"labels", "every label that fits, with its confidence"},
      {"reason", "why"},
      {"model", "the model that answered"}
    ]

  defp result_fields("ai.tags"),
    do: [{"tags", "list of tags"}, {"model", "the model that answered"}]

  defp result_fields(key) when key in ["ai.read_text", "ai.transcribe"],
    do: [{"text", "the words"}, {"language", "their language"}, {"model", "the model"}]

  defp result_fields("ai.embed"),
    do: [
      {"vector", "the numbers"},
      {"dimensions", "how many"},
      {"space", "model:dimensions, which vectors compare"},
      {"model", "the model"}
    ]

  defp result_fields(_), do: nil

  @doc false
  def answer_fields(settings) do
    fields =
      case formatted(settings, "") do
        {_, %{"properties" => %{} = props}} ->
          Enum.map(props, fn {k, v} -> {k, (is_map(v) && v["description"]) || type_name(v)} end)

        _ ->
          []
      end

    fields ++ [{"text", "the answer as written"}, {"model", "the model that answered"}]
  end

  defp type_name(%{"type" => "array"}), do: "list"
  defp type_name(%{"type" => t}) when is_binary(t), do: t
  defp type_name(_), do: nil

  defp node_list do
    [
      %{
        key: "ai.describe",
        name: "Describe image",
        description:
          "A vision model describes the image(s): as text, as JSON fields, or in your format.",
        details:
          "Sends the picture(s) to the AI endpoint you choose, with your prompt; the endpoint decides the model. Answer as: Text (the description, as text), JSON (each field of your schema becomes a field of the result, e.g. describe.mood) or a format you describe in words. The result's text is always the answer as written. The picture is usually {{ file_uuid }} from the trigger: a file in the Media library, read and sent as bytes. Costs one AI call per item, counted in the run's cost.",
        category: "AI",
        icon: "hero-eye",
        run: {__MODULE__, :run_describe},
        max_attempts: 2,
        timeout: 180_000,
        settings: [
          @endpoint,
          @image,
          %{
            key: "prompt",
            label: "Prompt",
            type: :template,
            default: "Describe this image in detail."
          },
          @format,
          schema_field(),
          @format_text
        ],
        sample: %{
          "text" => "A woman in a red coat on a rainy street.",
          "model" => "google/gemma-4-26b"
        }
      },
      %{
        key: "ai.judge",
        name: "Judge",
        description:
          "Scores the item against criteria; totals are computed, not trusted to the model.",
        details:
          "Asks a vision model to score the picture (and any text you add) on each criterion, with a reason (1 to 10 unless your criteria set another scale). The total, the weighted total and normalized (0 to 1) are worked out here, not trusted to the model, so an If after it can route by them. Criteria: a ready set (photography) or your own. One AI call per item.",
        category: "AI",
        icon: "hero-scale",
        run: {__MODULE__, :run_judge},
        max_attempts: 2,
        timeout: 180_000,
        settings: [
          @endpoint,
          %{@image | required: false, help: "Leave empty to judge text only."},
          %{
            key: "text",
            label: "Text / context",
            type: :template,
            help: "A caption or description the judge reads (or the subject, without an image)."
          },
          %{
            key: "preset",
            label: "Criteria",
            type: :select,
            default: "photography",
            options: [
              {"Photography (8 criteria, 1–10)", "photography"},
              {"My own (below)", "custom"}
            ]
          },
          %{
            key: "criteria",
            label: "Own criteria (JSON)",
            type: :json,
            default: [],
            help: ~s([{"key": "beauty", "description": "…", "scale": [1, 10], "weight": 2}])
          },
          %{key: "instructions", label: "What to look for", type: :text},
          %{key: "reasons", label: "Ask for a reason per score", type: :boolean, default: true}
        ],
        sample: %{
          "total" => 52,
          "max" => 80,
          "normalized" => 0.61,
          "summary" => "Strong light, busy frame."
        }
      },
      %{
        key: "ai.classify",
        name: "Classify",
        description: "Picks labels from a fixed list, each with a confidence.",
        details:
          "Asks the model which of your labels fit the picture and/or text, each with a confidence from 0 to 1, and adds them as labels. Only labels from your list come back; set Several labels may apply for more than one, and a minimum confidence to drop weak ones. One AI call per item.",
        category: "AI",
        icon: "hero-tag",
        run: {__MODULE__, :run_classify},
        max_attempts: 2,
        timeout: 180_000,
        settings: [
          @endpoint,
          %{@image | required: false},
          %{key: "text", label: "Text", type: :template},
          %{key: "labels", label: "Labels", type: :list, required: true},
          %{key: "multi", label: "Several labels may apply", type: :boolean, default: false},
          %{key: "min_confidence", label: "Drop labels below", type: :number, default: 0},
          %{key: "instructions", label: "Instructions", type: :text}
        ],
        sample: %{
          "label" => "portrait",
          "labels" => [%{"label" => "portrait", "confidence" => 0.9}]
        }
      },
      %{
        key: "ai.tags",
        name: "Tag image",
        description: "Short lowercase tags for search, in one call.",
        details:
          "Asks a vision model for short lowercase search tags for the picture (subjects, setting, colours, mood\u2026) and adds them as tags, a list. One AI call per item.",
        category: "AI",
        icon: "hero-hashtag",
        run: {__MODULE__, :run_tags},
        max_attempts: 2,
        timeout: 180_000,
        settings: [
          @endpoint,
          @image,
          %{key: "count", label: "How many", type: :integer, default: 25},
          %{
            key: "instructions",
            label: "Instructions",
            type: :text,
            default: "Subjects, setting, clothing, colours, mood, style. One to three words each."
          }
        ],
        sample: %{"tags" => ["red coat", "rain", "street", "night"]}
      },
      %{
        key: "ai.read_text",
        name: "Read text in image",
        description: "Text in the picture (signs, labels, captions), with its language.",
        details:
          "Asks a vision model to read any text visible in the picture (signs, labels, captions, watermarks) and adds it as text, with the language it is in. An image with no text gives empty text. One AI call per item.",
        category: "AI",
        icon: "hero-document-text",
        run: {__MODULE__, :run_read_text},
        max_attempts: 2,
        timeout: 180_000,
        settings: [@endpoint, @image],
        sample: %{"text" => "CAFÉ", "language" => "fr"}
      },
      %{
        key: "ai.chat",
        name: "Ask a model",
        description:
          "A prompt (with the item's fields), answered as text or as JSON by a schema.",
        details:
          "Sends your prompt to the AI endpoint (its model) and adds the answer: as text, as JSON (each field of your schema becomes a field of the result) or in a format you describe. Put fields of the item into the prompt with {{ field }}, for example {{ caption }} or an earlier node's result. Works with text only; use Describe image for pictures. One AI call per item.",
        category: "AI",
        icon: "hero-chat-bubble-left-right",
        run: {__MODULE__, :run_chat},
        max_attempts: 2,
        timeout: 180_000,
        settings: [
          @endpoint,
          %{key: "system", label: "System prompt", type: :text},
          %{key: "prompt", label: "Prompt", type: :template, required: true},
          @format,
          schema_field(),
          @format_text,
          %{
            key: "retry_empty",
            label: "Ask again on an empty answer",
            type: :boolean,
            default: true
          },
          %{key: "reasoning_off", label: "Reasoning off", type: :boolean, default: false}
        ],
        sample: %{"text" => "…"}
      },
      %{
        key: "ai.embed",
        name: "Embed text",
        description: "A vector for similarity search, added to the item for you to save.",
        details:
          "Turns text into a vector (a list of numbers) for similarity search, and adds it as vector with its dimensions and the model that made it. The text usually joins earlier results, e.g. the description and the caption. The vector is only added to the item: save it with Save record, or have the site store it where it searches. One AI call per item.",
        category: "AI",
        icon: "hero-cube-transparent",
        run: {__MODULE__, :run_embed},
        max_attempts: 3,
        settings: [
          @endpoint,
          %{key: "text", label: "Text", type: :template, required: true},
          %{key: "dimensions", label: "Dimensions", type: :integer, advanced: true},
          %{
            key: "role",
            label: "Role",
            type: :select,
            default: "document",
            options: [{"Document", "document"}, {"Query", "query"}]
          }
        ],
        sample: %{"dimensions" => 1536, "model" => "openai/text-embedding-3-small"}
      },
      %{
        key: "ai.transcribe",
        name: "Transcribe audio",
        description: "Speech to text from an audio (or video sound) file.",
        details:
          "Turns speech in an audio file, or a video's sound, into text, and adds text and the language it was in. The audio is usually {{ file_uuid }} from the trigger. One AI call per item.",
        category: "AI",
        icon: "hero-microphone",
        run: {__MODULE__, :run_transcribe},
        max_attempts: 2,
        timeout: 300_000,
        settings: [
          @endpoint,
          %{
            key: "audio",
            label: "Audio",
            type: :template,
            required: true,
            default: "{{ file_uuid }}"
          },
          %{key: "language", label: "Language", type: :string, advanced: true}
        ],
        sample: %{"text" => "Hello and welcome.", "language" => "en"}
      }
    ]
  end

  # ── runners ──

  def run_describe(_input, s, ctx) do
    {prompt, schema} = formatted(s, s["prompt"])

    with {:ok, images} <- media(s["image"]),
         {:ok, r} <-
           PhoenixKitAI.describe_image(
             s["endpoint"],
             images,
             common(s, ctx) ++ opt(:prompt, blank(prompt)) ++ opt(:schema, schema)
           ) do
      done(answer(r[:text], r[:json], r[:model], schema), r[:cost])
    end
  end

  # The format's part of the request: a schema for JSON, an instruction
  # added to the prompt for "custom". A node saved before the format
  # existed, with a schema, is JSON.
  defp formatted(s, prompt) do
    case format(s) do
      "json" ->
        {prompt, json_map(s["schema"]) || @example_schema}

      "custom" ->
        case blank(s["format_text"]) do
          nil -> {prompt, nil}
          f -> {"#{prompt}\n\nAnswer format: #{f}", nil}
        end

      _ ->
        {prompt, nil}
    end
  end

  defp format(s) do
    case s["format"] do
      f when f in ["text", "json", "custom"] -> f
      _ -> if json_map(s["schema"]), do: "json", else: "text"
    end
  end

  # JSON: the schema's fields on the result itself, beside the raw text and
  # the model (a field of the schema named text or model wins).
  defp answer(text, json, model, schema) do
    base = %{"text" => text, "model" => model}

    case {schema, json} do
      {%{}, %{} = fields} -> Map.merge(base, fields)
      _ -> base
    end
  end

  @doc false
  def schema_field do
    %{
      key: "schema",
      label: "JSON schema",
      type: :json,
      default: @example_schema,
      show_if: {"format", ["json"]},
      help:
        "The fields to answer with. Each property becomes a field of the result, e.g. summary, subjects, mood; an answer that doesn't fit fails the step."
    }
  end

  def run_judge(_input, s, ctx) do
    criteria =
      case s["preset"] do
        "custom" -> List.wrap(s["criteria"])
        _ -> :photography
      end

    with {:ok, subject} <- subject(s, ctx),
         {:ok, r} <-
           Judging.judge(
             s["endpoint"],
             subject,
             criteria,
             common(s, ctx) ++
               opt(:instructions, blank(s["instructions"])) ++ [reasons: s["reasons"] != false]
           ) do
      scores =
        Map.new(r.scores, fn {k, v} -> {k, %{"score" => v.score, "reason" => v.reason}} end)

      done(
        %{
          "scores" => scores,
          "total" => r.total,
          "max" => r.max,
          "weighted" => r.weighted,
          "normalized" => r.normalized,
          "summary" => r.summary,
          "model" => r.model
        },
        r.cost
      )
    end
  end

  def run_classify(_input, s, ctx) do
    with {:ok, subject} <- subject(s, ctx),
         {:ok, r} <-
           Judging.classify(
             s["endpoint"],
             subject,
             List.wrap(s["labels"]),
             common(s, ctx) ++
               [multi: s["multi"] == true, min_confidence: s["min_confidence"] || 0] ++
               opt(:instructions, blank(s["instructions"]))
           ) do
      done(
        %{
          "label" => r.label,
          "labels" => Enum.map(r.labels, &%{"label" => &1.label, "confidence" => &1.confidence}),
          "reason" => r.reason,
          "model" => r.model
        },
        r.cost
      )
    end
  end

  def run_tags(_input, s, ctx) do
    count = s["count"] || 25

    schema = %{
      "type" => "object",
      "properties" => %{"tags" => %{"type" => "array", "items" => %{"type" => "string"}}},
      "required" => ["tags"],
      "additionalProperties" => false
    }

    prompt =
      "List up to #{count} tags for this image. #{s["instructions"]} " <>
        ~s(Answer with JSON only: {"tags": ["…"]}.)

    with {:ok, images} <- media(s["image"]),
         {:ok, r} <-
           PhoenixKitAI.describe_image(
             s["endpoint"],
             images,
             common(s, ctx) ++ [prompt: prompt, schema: schema]
           ) do
      tags =
        (get_in(r, [:json, "tags"]) || [])
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.take(count)

      done(%{"tags" => tags, "model" => r[:model]}, r[:cost])
    end
  end

  def run_read_text(_input, s, ctx) do
    with {:ok, images} <- media(s["image"]),
         {:ok, r} <- PhoenixKitAI.extract_text(s["endpoint"], images, common(s, ctx)) do
      done(%{"text" => r[:text], "language" => r[:language], "model" => r[:model]}, r[:cost])
    end
  end

  def run_chat(_input, s, ctx) do
    {prompt, schema} = formatted(s, to_string(s["prompt"]))

    messages =
      if(blank(s["system"]), do: [%{role: "system", content: s["system"]}], else: []) ++
        [%{role: "user", content: prompt}]

    opts =
      common(s, ctx) ++
        opt(:schema, schema) ++
        if(s["retry_empty"] != false,
          do: [retry_on: [:empty, :unexpected_reasoning], require_content: true],
          else: []
        ) ++
        if(s["reasoning_off"] == true, do: [reasoning_enabled: false], else: [])

    with {:ok, response} <- PhoenixKitAI.complete(s["endpoint"], messages, opts) do
      text =
        case PhoenixKitAI.Completion.extract_content(response) do
          {:ok, t} -> t
          _ -> nil
        end

      cost = PhoenixKitAI.Completion.extract_usage(response).cost
      done(answer(text, response["json"], response["model"], schema), cost)
    end
  end

  def run_embed(_input, s, ctx) do
    opts =
      [run: ctx.cost_tag, step: ctx.node_id, source: "automation"] ++
        opt(:dimensions, s["dimensions"]) ++
        [role: if(s["role"] == "query", do: :query, else: :document)]

    with {:ok, response} <- PhoenixKitAI.embed(s["endpoint"], to_string(s["text"]), opts) do
      vector = get_in(response, ["data", Access.at(0), "embedding"])
      cost = PhoenixKitAI.Completion.extract_usage(response).cost

      done(
        %{
          "vector" => vector,
          "dimensions" => if(is_list(vector), do: length(vector)),
          "space" => response["space"],
          "model" => response["model"]
        },
        cost
      )
    end
  end

  def run_transcribe(_input, s, ctx) do
    with {:ok, [audio | _]} <- media(s["audio"]),
         {:ok, r} <-
           PhoenixKitAI.transcribe(
             s["endpoint"],
             audio,
             [run: ctx.cost_tag, step: ctx.node_id, source: "automation"] ++
               opt(:language, blank(s["language"]))
           ) do
      done(%{"text" => r[:text], "language" => r[:language], "model" => r[:model]}, r[:cost])
    end
  end

  # ── helpers ──

  @doc "Endpoints as `{name, uuid}` for the node settings."
  def endpoint_options do
    {endpoints, _} = PhoenixKitAI.list_endpoints(enabled: true, page_size: 200)
    Enum.map(endpoints, &{&1.name, &1.uuid})
  rescue
    _ -> []
  end

  defp common(_s, ctx) do
    [run: ctx.cost_tag, step: ctx.node_id, source: "automation"] ++ budget(ctx)
  end

  # The run's budget, as the AI module's own ceiling for its calls.
  defp budget(%{budget_left: %Decimal{} = left}),
    do: [run_budget: Decimal.max(left, Decimal.new(0))]

  defp budget(_), do: []

  defp subject(s, ctx) do
    text = blank(s["text"])
    # The node was set to read an image and the item gave none: judging the
    # words alone would pass for a verdict on the picture.
    image_expected? = blank(get_in(ctx, [Access.key(:configured, %{}), "image"])) != nil

    case blank(s["image"]) do
      nil when image_expected? ->
        {:error, {:fatal, :image_came_out_empty}}

      nil when is_binary(text) ->
        {:ok, {:text, text}}

      nil ->
        {:error, {:fatal, :nothing_to_judge}}

      image ->
        with {:ok, images} <- media(image) do
          {:ok, if(text, do: %{images: images, text: text}, else: images)}
        end
    end
  end

  @doc false
  # Media values → what the verbs take: Storage files read into bytes, URLs as they are.
  def media(value) do
    value
    |> List.wrap()
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.reduce_while({:ok, []}, fn v, {:ok, acc} ->
      case one_media(v) do
        {:ok, m} -> {:cont, {:ok, [m | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} -> {:error, {:fatal, :no_media}}
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp one_media("http" <> _ = url), do: {:ok, url}
  defp one_media("data:" <> _ = url), do: {:ok, url}
  defp one_media(%{"file_uuid" => uuid}), do: one_media(uuid)
  defp one_media(%{"url" => url}), do: one_media(url)

  defp one_media(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> storage_file(uuid)
      :error -> {:error, {:fatal, {:not_media, String.slice(value, 0, 60)}}}
    end
  end

  defp one_media(other), do: {:error, {:fatal, {:not_media, inspect(other, limit: 3)}}}

  defp storage_file(uuid) do
    storage = PhoenixKit.Modules.Storage

    case storage.retrieve_file(uuid) do
      {:ok, path, file} ->
        try do
          {:ok,
           %{data: File.read!(path), content_type: file.mime_type || "application/octet-stream"}}
        after
          File.rm(path)
        end

      {:error, reason} ->
        {:error, {:fatal, {:storage, to_string(reason)}}}
    end
  rescue
    e -> {:error, {:storage, Exception.message(e)}}
  end

  defp done(result, cost) do
    meta = if cost, do: %{cost: cost}, else: %{}
    if meta == %{}, do: {:ok, result}, else: {:ok, result, meta}
  end

  defp opt(_key, nil), do: []
  defp opt(_key, ""), do: []
  defp opt(key, value), do: [{key, value}]

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp blank(v), do: v

  defp json_map(%{} = m) when map_size(m) > 0, do: m

  defp json_map(s) when is_binary(s) and s != "" do
    case Jason.decode(s) do
      {:ok, %{} = m} -> m
      _ -> nil
    end
  end

  defp json_map(_), do: nil
end
