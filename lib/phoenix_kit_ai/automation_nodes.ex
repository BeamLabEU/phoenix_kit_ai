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

  alias PhoenixKitAI.Json
  alias PhoenixKitAI.Judging
  alias PhoenixKitAI.Providers.HTTP
  alias PhoenixKitAI.Web.MessageShape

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
  @fallbacks %{
    key: "fallback_models",
    label: "Fallback models",
    type: :list,
    advanced: true,
    help:
      "One model id per line, tried in order on the same connection when the endpoint's model fails (not found, overloaded, an answer that doesn't parse); never on a refusal or a spending limit."
  }
  # Off by default: a node saved before the setting existed has no value
  # for it and keeps sending whatever the model does by default.
  @reasoning_off %{
    key: "reasoning_off",
    label: "Reasoning off",
    type: :boolean,
    default: false,
    help:
      "Asks the model to answer without thinking first: a reasoning model (DeepSeek, Qwen…) can otherwise think at length, and every token of it is paid. Works on OpenRouter, Anthropic, DeepSeek and Z.ai connections, where the model can answer without thinking; another provider may ignore it or refuse the request."
  }
  # Every node that asks a model asks again, on another provider, when the
  # answer is empty (a model that only reasoned wrote nothing) or reasoned
  # although "Reasoning off" said not to (`retry_on:`; the second condition
  # applies only when `reasoning_enabled: false` is sent), the chat and the
  # vision verbs alike. The fallback models come after.
  @retry_on [retry_on: [:empty, :unexpected_reasoning]]

  # "Max tokens" and "Temperature": blank by default, and blank sends nothing,
  # so a node saved before they existed makes the same request (and cache
  # key) as before. What blank means differs by call path: a vision call
  # never applies the endpoint's stored sampling, a chat call does.
  @max_tokens %{
    key: "max_tokens",
    label: "Max tokens",
    type: :integer,
    advanced: true,
    help:
      "The longest answer, in tokens (on most models thinking counts towards it); a longer one is cut off, and a JSON answer cut off fails the step. Empty: none is sent, so the provider's own limit applies."
  }
  @temperature %{
    key: "temperature",
    label: "Temperature",
    type: :number,
    advanced: true,
    help:
      "From 0 to 2: lower is steadier, higher more varied. Empty: none is sent, so the model's own default applies."
  }
  # Judge and Classify: a picture goes the vision way, text alone the chat
  # way (`complete/3`), where the endpoint's stored value is the default.
  @judging_blank "Empty: the endpoint's own value when there is text alone; with a picture none is sent, so the provider's own applies."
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

  defp result_fields("ai.video_frames"),
    do: [
      {"frames", "list of JPEG frames (file ids, or data), for Describe's Image(s)"},
      {"audio", "the soundtrack (MP3, a file id or data), for Transcribe; empty without sound"},
      {"duration", "seconds"}
    ]

  defp result_fields("ai.tags"),
    do: [{"tags", "list of tags"}, {"model", "the model that answered"}]

  defp result_fields(key) when key in ["ai.read_text", "ai.transcribe"],
    do: [{"text", "the words"}, {"language", "their language"}, {"model", "the model"}]

  defp result_fields("ai.embed"),
    do: [
      {"vector", "the numbers (one text)"},
      {"vectors", "one per sentence or entry, each with its text"},
      {"count", "how many vectors (sentences or entries)"},
      {"dimensions", "how many numbers in each"},
      {"space", "model:dimensions, which vectors compare"},
      {"normalized", "true when scaled to length 1"},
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
          "Sends the picture(s) to the AI endpoint you choose, with your prompt; the endpoint decides the model. Answer as: Text (the description, as text), JSON (each field of your schema becomes a field of the result, e.g. describe.mood) or a format you describe in words. The result's text is always the answer as written. The picture is usually {{ file_uuid }} from the trigger: a file in the Media library, read and sent as bytes. Costs one AI call per item (one more when a provider answers empty and another is asked), counted in the run's cost.",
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
          @format_text,
          @reasoning_off,
          @max_tokens,
          @temperature,
          @fallbacks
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
          %{key: "reasons", label: "Ask for a reason per score", type: :boolean, default: true},
          @reasoning_off,
          judging_sampling(@max_tokens),
          judging_sampling(@temperature),
          @fallbacks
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
          %{@image | required: false, help: "Leave empty to classify text only."},
          %{key: "text", label: "Text", type: :template},
          %{key: "labels", label: "Labels", type: :list, required: true},
          %{key: "multi", label: "Several labels may apply", type: :boolean, default: false},
          %{
            key: "min_confidence",
            label: "Drop labels below",
            type: :number,
            default: 0,
            help: "A confidence from 0 to 1: labels the model is less sure of are left out."
          },
          %{key: "instructions", label: "Instructions", type: :text},
          @reasoning_off,
          judging_sampling(@max_tokens),
          judging_sampling(@temperature),
          @fallbacks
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
          },
          @reasoning_off,
          @max_tokens,
          @temperature,
          @fallbacks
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
        settings: [
          @endpoint,
          @image,
          %{
            key: "language",
            label: "Language",
            type: :string,
            advanced: true,
            help: "A hint when the script is ambiguous, e.g. et or ru. Empty: the model decides."
          },
          %{
            key: "instructions",
            label: "Instructions",
            type: :text,
            advanced: true,
            help: "Added to the prompt, e.g. \"Leave out watermarks.\""
          },
          @reasoning_off,
          @max_tokens,
          @temperature,
          @fallbacks
        ],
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
          @reasoning_off,
          %{
            @max_tokens
            | help:
                "The longest answer, in tokens (on most models thinking counts towards it); a longer one is cut off, and a JSON answer cut off fails the step. Empty: the endpoint's own Max tokens; a value here replaces it for this step."
          },
          %{
            @temperature
            | help:
                "From 0 to 2: lower is steadier, higher more varied. Empty: the endpoint's own Temperature; a value here replaces it for this step."
          },
          @fallbacks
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
          %{
            key: "input",
            label: "Embed",
            type: :select,
            default: "one",
            options: [
              {"One text: one vector", "one"},
              {"Each sentence of the text: a vector per sentence", "sentences"},
              {"A list (the field is a list): a vector per entry", "list"}
            ]
          },
          %{key: "text", label: "Text", type: :template, required: true},
          %{
            key: "min_chars",
            label: "Skip sentences shorter than (characters)",
            type: :integer,
            default: 25,
            show_if: {"input", ["sentences"]}
          },
          %{
            key: "dimensions",
            label: "Dimensions",
            type: :integer,
            help:
              "Shorter vectors, for models that offer them (e.g. 512 of text-embedding-3-small's 1536). Empty: the model's own."
          },
          %{
            key: "role",
            label: "Role",
            type: :select,
            default: "document",
            options: [{"Document", "document"}, {"Query", "query"}]
          },
          %{
            key: "normalize",
            label: "Normalise vectors (length 1)",
            type: :boolean,
            # Off: a node saved before this setting existed has no value for it,
            # and the editor shows (and on the next edit stores) the default, so
            # a default of on would silently switch an index it fills to unit
            # vectors.
            default: false,
            help:
              "Scales each vector to length 1, so a dot product is the cosine similarity. Most models already answer so; for one that does not, vectors saved before and after a change of this setting do not compare."
          }
        ],
        sample: %{"dimensions" => 1536, "model" => "openai/text-embedding-3-small"}
      },
      %{
        key: "ai.video_frames",
        name: "Video frames and sound",
        description:
          "Evenly spaced frames of a video, and its soundtrack, for models that don't take video.",
        details:
          "Takes a video (a Media library file, a URL or a data URL), and with ffmpeg on the server cuts N evenly spaced frames (JPEG) and the soundtrack (MP3, empty when the video has none). Put frames into Describe's Image(s) to have a vision model look at the video, and audio into Transcribe for what is said. The frames and sound are kept as files in a hidden media library and the item carries their ids (or, if you choose, the data itself, for short clips). No AI is called. Needs ffmpeg and ffprobe installed on the server.",
        category: "AI",
        icon: "hero-film",
        run: {__MODULE__, :run_video_frames},
        max_attempts: 2,
        timeout: 300_000,
        settings: [
          %{
            key: "video",
            label: "Video",
            type: :template,
            required: true,
            default: "{{ file_uuid }}"
          },
          %{
            key: "frames",
            label: "Frames",
            type: :integer,
            default: 8,
            help: "How many frames to cut, from 1 to 32."
          },
          %{
            key: "width",
            label: "Frame width (pixels)",
            type: :integer,
            default: 640,
            help:
              "The widest a frame may be, from 64 to 2048; a narrower video keeps its own width."
          },
          %{key: "audio", label: "Also the sound", type: :boolean, default: true},
          %{
            key: "audio_quality",
            label: "Audio quality",
            type: :select,
            # A node saved before this setting existed has none and gets this.
            default: "48k",
            options: [
              {"32 kbit/s (smaller, enough for speech)", "32k"},
              {"48 kbit/s", "48k"},
              {"64 kbit/s", "64k"}
            ],
            help: "The MP3's bitrate. Speech is mono at 16 kHz at any of them."
          },
          %{
            key: "keep",
            label: "Keep frames and sound as",
            type: :select,
            default: "files",
            # A node saved before this setting existed carried the data in
            # the item (see keep/2): Automation shows and saves that for it
            # (older Automation ignores the key).
            absent: "inline",
            options: [
              {"Files in the media library (the item carries their ids)", "files"},
              {"Data in the item (short clips only)", "inline"}
            ],
            help:
              "Files keep the item small: every later step copies the item, so frames carried inline cost megabytes per step. They go to a hidden library, \"AI automation media\", and need storage set up."
          }
        ],
        sample: %{"frames" => ["01a2…-uuid"], "duration" => 12.4}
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
          %{key: "language", label: "Language", type: :string, advanced: true},
          %{
            key: "instructions",
            label: "Instructions",
            type: :text,
            advanced: true,
            help:
              "What the model should know: the subject, words to expect, how to write numbers and units. A speech-to-text model (Whisper) reads it as a hint of style and vocabulary."
          },
          %{
            @reasoning_off
            | help:
                "For a model that hears through chat (Gemini, GPT-4o audio, every model on OpenRouter): asks it to answer without thinking first. Works on OpenRouter, DeepSeek and Z.ai connections, where the model can answer without thinking; another provider may ignore it or refuse the request. Anthropic is not among them because its models don't take audio. A speech-to-text model (Whisper) is not sent it."
          },
          %{
            @max_tokens
            | help:
                "The longest transcript, in tokens, for a model that hears through chat (on most models thinking counts towards it); a longer one is cut off. A speech-to-text model (Whisper) is not sent it. Empty: none is sent."
          },
          %{
            @temperature
            | help:
                "Empty: 0, which writes down most faithfully what is said; higher is more varied. A speech-to-text model (Whisper) takes up to 1, a model that hears through chat up to 2."
          }
        ],
        sample: %{"text" => "Hello and welcome.", "language" => "en"}
      }
    ]
  end

  # ── runners ──

  @max_image_bytes 25_000_000
  @max_audio_bytes 25_000_000
  @max_video_bytes 500_000_000

  def run_describe(_input, s, ctx) do
    # A prompt that is a lone `{{ x }}` resolves to the value itself (an
    # earlier step's JSON, a number): read as text, as Chat reads it.
    {prompt, schema} = formatted(s, text_of(s["prompt"]), ctx)

    with :ok <- schema_given(s, schema, ctx),
         {:ok, sampling} <- sampling(s),
         {:ok, images} <- media(s["image"]),
         {:ok, r} <-
           PhoenixKitAI.describe_image(
             s["endpoint"],
             images,
             common(s, ctx) ++
               @retry_on ++
               reasoning(s) ++
               sampling ++
               opt(:prompt, blank(prompt)) ++ opt(:schema, schema) ++ fallbacks(s)
           ) do
      with :ok <- paid(fits_schema(r[:json], schema), r[:cost]) do
        done(answer(r[:text], r[:json], r[:model], schema), r[:cost])
      end
    end
    |> settle(ctx)
  end

  # The format's part of the request: a schema for JSON, an instruction
  # added to the prompt for "custom". A node saved before the format
  # existed, with a schema, is JSON.
  defp formatted(s, prompt, ctx \\ %{}) do
    case format(s, ctx) do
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

  # The node's stored settings decide a node saved before "Answer as"
  # existed (the engine fills in the field's default, "text", before the
  # node runs): with a schema of its own it is JSON.
  defp format(s, ctx) do
    stored = ctx[:stored]

    cond do
      is_map(stored) and not Map.has_key?(stored, "format") ->
        if json_map(stored["schema"]), do: "json", else: "text"

      s["format"] in ["text", "json", "custom"] ->
        s["format"]

      true ->
        if json_map(s["schema"]), do: "json", else: "text"
    end
  end

  # JSON chosen and the schema cleared (or not an object): the step fails
  # rather than answering the example's fields.
  defp schema_given(s, _schema, ctx) do
    if format(s, ctx) == "json" and json_map(s["schema"]) == nil and
         not (is_map(ctx[:stored]) and not Map.has_key?(ctx[:stored], "format")),
       do: {:error, {:fatal, :schema_required}},
       else: :ok
  end

  # An answer must be an object with every field the schema requires;
  # otherwise it is retried (a model can get it right the next time).
  defp fits_schema(_json, nil), do: :ok

  defp fits_schema(%{} = json, %{} = schema) do
    case Enum.reject(List.wrap(schema["required"]), &Map.has_key?(json, &1)) do
      [] -> :ok
      missing -> {:error, {:schema_mismatch, missing}}
    end
  end

  defp fits_schema(_json, _schema), do: {:error, {:schema_mismatch, :not_an_object}}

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

    with {:ok, sampling} <- sampling(s),
         {:ok, subject} <- subject(s, ctx),
         {:ok, r} <-
           Judging.judge(
             s["endpoint"],
             subject,
             criteria,
             common(s, ctx) ++
               @retry_on ++
               reasoning(s) ++
               sampling ++
               opt(:instructions, blank(s["instructions"])) ++
               [reasons: s["reasons"] != false] ++ fallbacks(s)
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
    |> settle(ctx)
  end

  def run_classify(_input, s, ctx) do
    with {:ok, sampling} <- sampling(s),
         {:ok, min_confidence} <- confidence_setting(s["min_confidence"]),
         {:ok, subject} <- subject(s, ctx),
         {:ok, r} <-
           Judging.classify(
             s["endpoint"],
             subject,
             List.wrap(s["labels"]),
             common(s, ctx) ++
               @retry_on ++
               reasoning(s) ++
               sampling ++
               [multi: s["multi"] == true, min_confidence: min_confidence] ++
               opt(:instructions, blank(s["instructions"])) ++ fallbacks(s)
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
    |> settle(ctx)
  end

  def run_tags(_input, s, ctx) do
    with {:ok, count} <- int_setting(s["count"], 25, "count", 1, 200) do
      tags(s, ctx, count)
    end
  end

  defp tags(s, ctx, count) do
    schema = %{
      "type" => "object",
      "properties" => %{"tags" => %{"type" => "array", "items" => %{"type" => "string"}}},
      "required" => ["tags"],
      "additionalProperties" => false
    }

    prompt =
      "List up to #{count} tags for this image. #{s["instructions"]} " <>
        ~s(Answer with JSON only: {"tags": ["…"]}.)

    with {:ok, sampling} <- sampling(s),
         {:ok, images} <- media(s["image"]),
         {:ok, r} <-
           PhoenixKitAI.describe_image(
             s["endpoint"],
             images,
             common(s, ctx) ++
               @retry_on ++
               reasoning(s) ++ sampling ++ [prompt: prompt, schema: schema] ++ fallbacks(s)
           ),
         {:ok, raw} <- paid(tag_list(r[:json]), r[:cost]) do
      tags =
        raw
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.take(count)

      done(%{"tags" => tags, "model" => r[:model]}, r[:cost])
    end
    |> settle(ctx)
  end

  defp tag_list(%{"tags" => tags}) when is_list(tags), do: {:ok, tags}
  defp tag_list(_), do: {:error, {:schema_mismatch, ["tags"]}}

  def run_read_text(_input, s, ctx) do
    with {:ok, sampling} <- sampling(s),
         {:ok, images} <- media(s["image"]),
         {:ok, r} <-
           PhoenixKitAI.extract_text(
             s["endpoint"],
             images,
             common(s, ctx) ++
               @retry_on ++
               reasoning(s) ++
               sampling ++
               opt(:language, blank(s["language"])) ++
               opt(:instructions, blank(s["instructions"])) ++ fallbacks(s)
           ) do
      done(%{"text" => r[:text], "language" => r[:language], "model" => r[:model]}, r[:cost])
    end
    |> settle(ctx)
  end

  def run_chat(_input, s, ctx) do
    # `{{ caption }}` of an item without one: nothing to ask, so nothing is paid.
    with {:ok, _prompt} <- one_text(s["prompt"]) do
      ask_model(s, ctx)
    end
  end

  defp ask_model(s, ctx) do
    {prompt, schema} = formatted(s, text_of(s["prompt"]), ctx)

    messages =
      if(blank(s["system"]), do: [%{role: "system", content: s["system"]}], else: []) ++
        [%{role: "user", content: prompt}]

    with :ok <- schema_given(s, schema, ctx),
         {:ok, sampling} <- sampling(s),
         opts =
           common(s, ctx) ++
             opt(:schema, schema) ++
             if(s["retry_empty"] != false,
               do: @retry_on ++ [require_content: true],
               else: []
             ) ++
             reasoning(s) ++ sampling ++ fallbacks(s),
         {:ok, response} <- PhoenixKitAI.complete_trying(s["endpoint"], messages, opts),
         :ok <- paid(fits_schema(response["json"], schema), response_cost(response)) do
      text =
        case PhoenixKitAI.Completion.extract_content(response) do
          {:ok, t} -> t
          _ -> nil
        end

      done(answer(text, response["json"], response["model"], schema), response_cost(response))
    end
    |> settle(ctx)
  end

  # The usage row's cost (priced whatever the provider reported), else the
  # provider's own figure.
  defp response_cost(response),
    do:
      response["attempts_cost"] || response["cost"] ||
        PhoenixKitAI.Completion.extract_usage(response).cost

  def run_embed(_input, s, ctx) do
    case int_setting(s["dimensions"], nil, "dimensions", 1, 100_000) do
      {:ok, dimensions} -> embed(s, ctx, dimensions)
      error -> error
    end
  end

  defp embed(s, ctx, dimensions) do
    opts =
      common(s, ctx) ++
        opt(:dimensions, dimensions) ++
        [role: if(s["role"] == "query", do: :query, else: :document)] ++
        if(normalize?(s), do: [normalize: true], else: [])

    case s["input"] do
      many when many in ["sentences", "list"] ->
        texts = embed_texts(many, s)
        embed_each(s["endpoint"], texts, opts)

      _ ->
        with {:ok, text} <- one_text(s["text"]),
             {:ok, response} <- PhoenixKitAI.embed(s["endpoint"], text, opts),
             {:ok, vector} <- paid(one_vector(response), response_cost(response)) do
          done(
            %{
              "vector" => vector,
              "dimensions" => length(vector),
              "space" => response["space"],
              "normalized" => Keyword.get(opts, :normalize, false),
              "model" => response["model"]
            },
            response_cost(response)
          )
        end
    end
    |> settle(ctx)
  end

  # Only when asked: a node saved before "Normalise vectors" existed has no
  # value and keeps its vectors as the model gives them, so an index it fills
  # does not change scale; a step's own override is honoured either way.
  defp normalize?(s), do: s["normalize"] == true

  defp one_text(v) do
    case String.trim(text_of(v)) do
      "" -> {:error, {:fatal, :empty_input}}
      text -> {:ok, text}
    end
  end

  # An answer without a vector is an error: a step that saves it would
  # otherwise store nothing as if it were the text's vector.
  defp one_vector(%{"data" => [%{"embedding" => [_ | _] = vector} | _]}), do: {:ok, vector}
  defp one_vector(_response), do: {:error, :invalid_response_format}

  # A setting's value as text: lists and maps (a whole result) as JSON.
  defp text_of(nil), do: ""
  defp text_of(v) when is_binary(v), do: v
  defp text_of(v) when is_map(v) or is_list(v), do: JSON.encode!(v)
  defp text_of(v), do: to_string(v)

  # No texts is an empty result, not an error: an item without sentences
  # long enough has nothing to embed.
  defp embed_each(_endpoint, [], _opts),
    do: done(%{"vectors" => [], "count" => 0}, nil)

  defp embed_each(endpoint, texts, opts) do
    with {:ok, response} <- PhoenixKitAI.embed_many(endpoint, texts, opts),
         {:ok, _first} <- paid(one_vector(response), response_cost(response)) do
      # Paired by the index the provider gave, not by position: a missing
      # vector leaves its text out instead of shifting the rest.
      pairs =
        (response["data"] || [])
        |> Enum.with_index()
        |> Enum.flat_map(&pair(&1, texts))

      first = pairs |> List.first() |> then(&(&1 && &1["vector"]))

      done(
        %{
          "vectors" => pairs,
          "count" => length(pairs),
          "dimensions" => if(is_list(first), do: length(first)),
          "space" => response["space"],
          "normalized" => Keyword.get(opts, :normalize, false),
          "model" => response["model"]
        },
        response_cost(response)
      )
    end
  end

  defp pair({d, i}, texts) do
    case Enum.at(texts, d["index"] || i) do
      nil -> []
      t -> [%{"text" => t, "vector" => d["embedding"]}]
    end
  end

  @doc false
  # The texts of a many-vector embed: sentences of the text (at least
  # `min_chars` long), or the entries of a list.
  def embed_texts("sentences", s) do
    min = if is_integer(s["min_chars"]), do: s["min_chars"], else: 25

    s["text"]
    |> text_of()
    |> String.split(~r/(?<=[.!?…])\s+|\n+/u)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(String.length(&1) >= min))
    |> Enum.uniq()
  end

  def embed_texts("list", s) do
    s["text"]
    |> case do
      l when is_list(l) -> l
      t when is_binary(t) -> String.split(t, "\n")
      _ -> []
    end
    |> Enum.map(&(&1 |> text_of() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  def run_video_frames(_input, s, ctx) do
    # Checked before the download: out of range used to be clamped (100
    # frames gave 32) and a non-number became the default, unsaid.
    with {:ok, frames} <- int_setting(s["frames"], 8, "frames", 1, 32),
         {:ok, width} <- int_setting(s["width"], 640, "width", 64, 2048),
         {:ok, bytes} <- video_bytes(s["video"]),
         {:ok, r} <-
           bytes
           |> PhoenixKitAI.Video.split(
             frames: frames,
             width: width,
             audio: s["audio"] != false,
             audio_bitrate: s["audio_quality"],
             # Within the node's 300 s with the download (60 s), the probe
             # (60 s) and storing what was cut: on Video's own defaults (270 s
             # of frames, 120 s of sound) the engine killed the step first,
             # leaving ffmpeg and the file.
             total_timeout: 110_000,
             audio_timeout: 45_000
           )
           |> video_timeout(),
         {:ok, frames, audio} <- keep_media(keep(s, ctx), r, ctx) do
      {:ok, %{"frames" => frames, "audio" => audio, "duration" => Float.round(r.duration, 2)}}
    end
    |> settle(ctx)
  end

  defp video_timeout({:error, :timeout}), do: {:error, :video_timeout}
  defp video_timeout(result), do: result

  # A node saved before "Keep frames and sound as" existed goes on carrying
  # the data in the item, as it did (whatever reads its frames expects it).
  defp keep(s, ctx) do
    case ctx[:stored] do
      %{} = stored when not is_map_key(stored, "keep") -> "inline"
      _ -> if s["keep"] == "inline", do: "inline", else: "files"
    end
  end

  defp keep_media("inline", r, _ctx), do: {:ok, r.frames, r.audio}

  defp keep_media("files", r, ctx) do
    stem = media_stem(ctx)

    with {:ok, frames} <- store_frames(r.frames, stem),
         {:ok, audio} <- store_data_url(r.audio, stem <> "-sound.mp3") do
      {:ok, frames, audio}
    end
  end

  defp store_frames(frames, stem) do
    frames
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {frame, i}, {:ok, acc} ->
      case store_data_url(frame, "#{stem}-frame-#{i}.jpg") do
        {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, uuids} -> {:ok, Enum.reverse(uuids)}
      error -> error
    end
  end

  defp store_data_url(nil, _name), do: {:ok, nil}

  defp store_data_url("data:" <> rest, name) do
    with [meta, data] <- String.split(rest, ",", parts: 2),
         {:ok, bytes} <- Base.decode64(data) do
      PhoenixKitAI.AutomationMedia.store(bytes, name, meta |> String.split(";") |> hd())
    else
      _ -> {:error, {:fatal, :not_a_video}}
    end
  end

  # Names the files by the run and step, for a person browsing the library.
  defp media_stem(ctx) do
    case ctx[:run_uuid] do
      run when is_binary(run) -> "run-#{String.slice(run, -12, 12)}-#{ctx[:node_id] || "video"}"
      _ -> "video"
    end
  end

  defp video_bytes(value) do
    case value |> List.wrap() |> List.flatten() |> Enum.reject(&(&1 in [nil, ""])) do
      [] ->
        {:error, {:fatal, :video_came_out_empty}}

      ["http" <> _ = url | _] ->
        fetch_video(url)

      [%{"url" => "http" <> _ = url} | _] ->
        fetch_video(url)

      [one | _] ->
        case one_media(one, @max_video_bytes) do
          {:ok, %{data: bytes}} -> {:ok, bytes}
          {:ok, "data:" <> rest} -> decode_data_url(rest)
          error -> error
        end
    end
  end

  defp fetch_video(url) do
    case HTTP.fetch_image(url, max_bytes: @max_video_bytes) do
      {:ok, bytes, _type} -> {:ok, bytes}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_data_url(rest) do
    case String.split(rest, ",", parts: 2) do
      [_meta, b64] ->
        case Base.decode64(b64, ignore: :whitespace, padding: false) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, {:fatal, :not_a_video}}
        end

      _ ->
        {:error, {:fatal, :not_a_video}}
    end
  end

  defp fallbacks(s) do
    case s["fallback_models"]
         |> then(fn
           v when is_binary(v) -> String.split(v, ~r/[\s,]+/)
           v -> List.wrap(v)
         end)
         |> Enum.map(&String.trim(to_string(&1)))
         |> Enum.reject(&(&1 == "")) do
      [] -> []
      models -> [fallback_models: models]
    end
  end

  def run_transcribe(_input, s, ctx) do
    with {:ok, sampling} <- sampling(s),
         {:ok, [audio | _]} <- media(s["audio"], @max_audio_bytes),
         {:ok, audio} <- audio_bytes(audio),
         {:ok, r} <-
           PhoenixKitAI.transcribe(
             s["endpoint"],
             audio,
             common(s, ctx) ++
               reasoning(s) ++
               sampling ++
               opt(:language, blank(s["language"])) ++
               opt(:instructions, blank(s["instructions"]))
           ) do
      done(%{"text" => r[:text], "language" => r[:language], "model" => r[:model]}, r[:cost])
    end
    |> settle(ctx)
  end

  # The speech verb takes bytes or a data URL, not an address: a URL is
  # fetched first (same host policy as images).
  defp audio_bytes("http" <> _ = url) do
    case HTTP.fetch_image(url, max_bytes: @max_audio_bytes) do
      {:ok, bytes, type} -> {:ok, %{data: bytes, content_type: type}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp audio_bytes(other), do: {:ok, other}

  # ── helpers ──

  @doc """
  Endpoints as `{name, uuid}` for the node settings; no node speaks, so a
  speech-only provider's are left out.
  """
  def endpoint_options do
    {endpoints, total} = PhoenixKitAI.list_endpoints(enabled: true, page_size: 200)

    for e <- all_endpoints(2, total, endpoints),
        not PhoenixKitAI.Endpoint.speech_only?(e.provider),
        do: {e.name, e.uuid}
  rescue
    _ -> []
  end

  # Every page, not just the first: an install with more enabled endpoints
  # than one page holds would otherwise lose the rest from the dropdown.
  defp all_endpoints(page, total, acc) do
    {endpoints, _} = PhoenixKitAI.list_endpoints(enabled: true, page: page, page_size: 200)
    acc = acc ++ endpoints

    if endpoints == [] or length(acc) >= total,
      do: acc,
      else: all_endpoints(page + 1, total, acc)
  end

  # A step's second attempt skips the request cache: the first attempt's
  # answer is cached (a JSON object missing a field the schema requires is
  # a success to the cache), and asking again would only replay it.
  defp common(_s, ctx) do
    [run: ctx.cost_tag, step: ctx.node_id, source: "automation"] ++
      budget(ctx) ++ if(retry_attempt?(ctx), do: [cache: false], else: [])
  end

  defp retry_attempt?(%{attempt: attempt}) when is_integer(attempt), do: attempt > 1
  defp retry_attempt?(_ctx), do: false

  # Max tokens and Temperature, checked: blank sends nothing; a value out of
  # range fails the step for good (the same value fails every try).
  defp sampling(s) do
    with {:ok, max_tokens} <- max_tokens(blank(s["max_tokens"])),
         {:ok, temperature} <- temperature(blank(s["temperature"])) do
      {:ok, opt(:max_tokens, max_tokens) ++ opt(:temperature, temperature)}
    end
  end

  defp max_tokens(nil), do: {:ok, nil}
  defp max_tokens(n) when is_integer(n) and n > 0, do: {:ok, n}

  defp max_tokens(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} -> max_tokens(n)
      _ -> invalid_setting("max_tokens")
    end
  end

  defp max_tokens(_v), do: invalid_setting("max_tokens")

  defp temperature(nil), do: {:ok, nil}
  defp temperature(t) when is_number(t) and t >= 0 and t <= 2, do: {:ok, t}

  defp temperature(v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {t, ""} -> temperature(t)
      _ -> invalid_setting("temperature")
    end
  rescue
    # A number past a float's range ("1e400", 309 nines) raises.
    ArgumentError -> invalid_setting("temperature")
  end

  defp temperature(_v), do: invalid_setting("temperature")

  defp invalid_setting(key), do: {:error, {:fatal, {:invalid_setting, key}}}

  # A whole number from `min` to `max` (a string of one too, from an
  # override); blank is `default`. Anything else fails the step before any
  # call: Tags with a count of 0 paid for an answer it threw away, and -3
  # kept the last three tags.
  defp int_setting(v, default, key, min, max) do
    case blank(v) do
      nil -> {:ok, default}
      n when is_integer(n) and n >= min and n <= max -> {:ok, n}
      n when is_float(n) and n == trunc(n) -> int_setting(trunc(n), default, key, min, max)
      n when is_binary(n) -> parsed_int(String.trim(n), default, key, min, max)
      _ -> invalid_setting(key)
    end
  end

  # "8", and a whole number written as a float ("8.0", "1e1") as the video
  # step itself reads one.
  defp parsed_int(text, default, key, min, max) do
    case Integer.parse(text) do
      {n, ""} ->
        int_setting(n, default, key, min, max)

      _ ->
        case float_parse(text) do
          {f, ""} when f == trunc(f) -> int_setting(trunc(f), default, key, min, max)
          _ -> invalid_setting(key)
        end
    end
  end

  # A confidence to keep labels from: 0 to 1, as the model is asked to give
  # them (50, meant as a percent, dropped every label and passed).
  defp confidence_setting(v) do
    case blank(v) do
      nil -> {:ok, 0}
      n when is_number(n) and n >= 0 and n <= 1 -> {:ok, n}
      n when is_binary(n) -> parsed_confidence(float_parse(String.trim(n)))
      _ -> invalid_setting("min_confidence")
    end
  end

  # `Float.parse/1` raises on a number past a float's range ("9" × 309).
  defp float_parse(text) do
    Float.parse(text)
  rescue
    ArgumentError -> :error
  end

  defp parsed_confidence({n, ""}), do: confidence_setting(n)
  defp parsed_confidence(_parsed), do: invalid_setting("min_confidence")

  # Judge and Classify say what blank means on each of their two paths.
  defp judging_sampling(%{help: help} = setting) do
    first = help |> String.split(" Empty: ") |> hd()
    %{setting | help: first <> " " <> @judging_blank}
  end

  # "Reasoning off": the call's own `reasoning_enabled: false`, sent on the
  # chat and vision request (a vision call never applies the endpoint's
  # stored reasoning settings, so this is its only switch). The endpoint's
  # stored effort and thinking budget are cleared with it, or a chat call
  # would send `"enabled": false` beside `"effort": "high"`. Off by default.
  defp reasoning(s) do
    if s["reasoning_off"] == true,
      do: [reasoning_enabled: false, reasoning_effort: nil, reasoning_max_tokens: nil],
      else: []
  end

  # The run's whole budget, as the AI module's own ceiling for its calls;
  # with the run's start, so the check reads only the run's own rows. The
  # ceiling is compared with everything the run has spent, so it takes the
  # whole budget, never what is left of it (`budget_left`): the remainder
  # would count the spend twice and stop a $1 run at $0.50.
  defp budget(%{budget: %Decimal{} = limit} = ctx) do
    since =
      case ctx[:run_started_at] do
        %DateTime{} = at -> [run_since: at]
        _ -> []
      end

    [run_budget: Decimal.max(limit, Decimal.new(0))] ++ since
  end

  # An Automation release that passes only what is left (`budget_left`): that remainder
  # is the ceiling for what is spent from now on, counted from the start of the current
  # second. Rows are stamped to the second, so counting from the next one missed this
  # step's own calls made in this second (a retry, a provider fallback, a batch) and let
  # them overspend the remainder. The price is the other way round, and safe: a step
  # that ended earlier in the same second counts twice, which can stop a run early.
  defp budget(%{budget_left: %Decimal{} = left}) do
    since = DateTime.utc_now() |> DateTime.truncate(:second)
    [run_budget: Decimal.max(left, Decimal.new(0)), run_since: since]
  end

  defp budget(_), do: []

  defp subject(s, ctx) do
    # `{{ describe }}` (a map) or `{{ price }}` (a number) is text to judge.
    text = blank(text_of(s["text"]))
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
  def media(value, max \\ @max_image_bytes) do
    value
    |> List.wrap()
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.reduce_while({:ok, []}, fn v, {:ok, acc} ->
      case one_media(v, max) do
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

  defp one_media("http" <> _ = url, _max), do: {:ok, url}
  defp one_media("data:" <> _ = url, _max), do: {:ok, url}
  defp one_media(%{"file_uuid" => uuid}, max), do: one_media(uuid, max)
  defp one_media(%{"url" => url}, max), do: one_media(url, max)

  defp one_media(value, max) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> storage_file(uuid, max)
      :error -> {:error, {:fatal, {:not_media, :text}}}
    end
  end

  # The value's shape, never the value: it is the item's own data (a caption,
  # a customer's message), and the error is stored with the run.
  defp one_media(other, _max),
    do: {:error, {:fatal, {:not_media, MessageShape.describe(other)}}}

  # A workflow reads any library's files, hidden ones included (the
  # Instagram library is): who may edit workflows (or a step's input) decides
  # what they send to a provider. Deliberate: a run has no actor to check
  # (a triggered run is started by nobody), so `automation.edit` and
  # `automation.operate` are trusted-staff permissions, and their
  # descriptions say so. A file over the node's limit is refused before it
  # is read.
  defp storage_file(uuid, max) do
    storage = PhoenixKit.Modules.Storage

    case storage.get_file(uuid) do
      %{size: size} when is_integer(size) and size > max ->
        {:error, {:fatal, {:file_too_large, size, max}}}

      _ ->
        read_storage_file(storage, uuid)
    end
  rescue
    # The exception's module only — its message can carry row values or a
    # path, and the tuple travels to the engine as the node's error.
    e -> {:error, {:storage, e.__struct__}}
  end

  defp read_storage_file(storage, uuid) do
    case storage.retrieve_file(uuid) do
      {:ok, path, file} ->
        try do
          {:ok,
           %{data: File.read!(path), content_type: file.mime_type || "application/octet-stream"}}
        after
          File.rm(path)
        end

      # No such file: the same on every try.
      {:error, reason} when reason in ["File not found", "Original file instance not found"] ->
        {:error, {:fatal, {:storage, reason}}}

      # A bucket that did not answer reads as a miss here, and may answer on
      # the step's next try.
      {:error, reason} ->
        {:error, {:storage, to_string(reason)}}
    end
  end

  # An error the same input will meet again is final (no retry, no second
  # payment): bad input, configuration, size, refusals of the gate. A
  # provider's or the network's trouble stays retryable.
  @final [
    :invalid_image_input,
    :unknown_audio_format,
    :empty_input,
    :endpoint_not_found,
    :invalid_endpoint_identifier,
    :endpoint_disabled,
    :ffmpeg_missing,
    :not_a_video,
    :model_not_found,
    :invalid_api_key,
    :insufficient_credits,
    :money_migration_required,
    :invalid_fallback_models,
    :run_budget_without_run,
    :endpoint_no_model,
    :missing_api_key,
    :integration_not_configured,
    :integration_deleted,
    :labels_look_like_options,
    :invalid_subject,
    :no_uploader
  ]
  @final_tags [
    :unsafe_url,
    :fetch_failed,
    :image_too_large,
    :audio_too_large,
    :model_unfit,
    :model_unverified,
    :run_budget_reached,
    :budget_exceeded,
    :task_limit_exceeded,
    :task_disabled,
    :task_blocked,
    :policy_refused,
    :unpriced_model,
    :content_policy,
    # Cut off at Max tokens: the same step asks with the same limit and is
    # cut off again, paid twice (a reasoning model's thinking fills it).
    :output_truncated,
    :frame_failed,
    :audio_failed,
    :invalid_criteria,
    :invalid_labels,
    :invalid_run_budget,
    :invalid_run_since,
    :budget_unmigrated,
    :task_limit_unmigrated
  ]

  @failed_cost_key {__MODULE__, :failed_cost}

  # A step that failed after it was billed (an answer that did not fit its
  # schema, an empty answer asked again) still cost what it cost: when the
  # run takes a failed step's cost (`ctx.error_cost`, the Automation engine
  # says so), the error carries it, `{:error, reason, %{cost: cost}}`, so the
  # run's total counts it. An engine that does not say so gets
  # `{:error, reason}` as before.
  defp settle(result, ctx) do
    cut_off? = PhoenixKitAI.take_cut_off()

    result
    |> cut_off(cut_off?)
    |> settle()
    |> case do
      {:error, reason} = error ->
        cost = add_cost(Process.delete(@failed_cost_key), PhoenixKitAI.take_unparsed_cost())

        if is_map(ctx) and Map.get(ctx, :error_cost) == true and positive_cost?(cost),
          do: {:error, reason, %{cost: cost}},
          else: error

      other ->
        other
    end
  end

  # An empty answer cut off at the output limit, kept because no other host
  # could take the retry: the same step asked again is cut off again.
  defp cut_off({:error, :empty_response}, true), do: {:error, {:fatal, :output_truncated}}
  defp cut_off(result, _cut_off?), do: result

  defp positive_cost?(nil), do: false
  defp positive_cost?(cost), do: Decimal.positive?(to_decimal(cost))

  # A paid answer the step could not use: its cost is kept for the error
  # (`settle/2`).
  defp paid(:ok, _cost), do: :ok
  defp paid({:ok, _} = ok, _cost), do: ok

  defp paid(error, cost) do
    if cost, do: Process.put(@failed_cost_key, add_cost(Process.get(@failed_cost_key), cost))
    error
  end

  defp settle({:error, {:fatal, _}} = e), do: e

  # A download that may go better next time: a status that says so, or the
  # network's trouble (an exception from the HTTP client). `is_integer` is
  # load-bearing: by term order every atom is `>= 500`, and a redirect with
  # no Location (an atom here) fails the same way on every retry.
  defp settle({:error, {:fetch_failed, _, status}} = e)
       when is_integer(status) and (status in [408, 429] or status >= 500),
       do: e

  defp settle({:error, {:fetch_failed, _, reason}} = e) when is_exception(reason), do: e

  defp settle({:error, r}) when r in @final, do: {:error, {:fatal, r}}

  defp settle({:error, r}) when is_tuple(r) and elem(r, 0) in @final_tags,
    do: {:error, {:fatal, r}}

  defp settle(other), do: other

  # The answer's cost plus what the step's billed but unusable answers came
  # to (an empty answer asked again, a model that fell back): the node runs
  # in a process of its own, so the sum is this step's.
  defp done(result, cost) do
    cost = add_cost(cost, PhoenixKitAI.take_unparsed_cost())
    meta = if cost, do: %{cost: cost}, else: %{}
    if meta == %{}, do: {:ok, result}, else: {:ok, result, meta}
  end

  defp add_cost(nil, extra), do: extra
  defp add_cost(cost, nil), do: cost
  defp add_cost(cost, extra), do: Decimal.add(to_decimal(cost), extra)

  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(n) when is_integer(n), do: Decimal.new(n)
  defp to_decimal(n) when is_float(n), do: Decimal.from_float(n)

  defp opt(_key, nil), do: []
  defp opt(_key, ""), do: []
  defp opt(key, value), do: [{key, value}]

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp blank(v), do: v

  defp json_map(%{} = m) when map_size(m) > 0, do: m

  defp json_map(s) when is_binary(s) and s != "" do
    case Json.decode(s) do
      {:ok, %{} = m} -> m
      _ -> nil
    end
  end

  defp json_map(_), do: nil
end
