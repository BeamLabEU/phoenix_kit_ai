defmodule PhoenixKitAI.Errors do
  @moduledoc """
  Central mapping from error atoms (returned by the AI module's public
  API) to translated human-readable strings.

  Keeping the API layer locale-agnostic means callers and integration
  consumers can pattern-match on atoms and decide their own presentation.
  Anything user-facing (flash messages, error banners) goes through
  `message/1` which wraps each mapping in `gettext/1` using the
  `PhoenixKitAI.Gettext` backend.

  ## Supported reason shapes

    * plain atoms — `:endpoint_not_found`, `:invalid_api_key`, etc.
    * tagged tuples — `{:api_error, status}`, `{:connection_error, reason}`,
      `{:prompt_error, :not_found | :disabled | :empty_content | :invalid_identifier}`,
      `{:missing_permission, permission | nil}` (a restricted ElevenLabs key)
    * unknown reasons — rendered as `"Unexpected error: <inspect>"` via
      gettext so nothing ever silently surfaces a raw struct

  ## Example

      iex> PhoenixKitAI.Errors.message(:invalid_api_key)
      "Invalid API key"

      iex> PhoenixKitAI.Errors.message({:api_error, 503})
      "API error: 503"
  """

  use Gettext, backend: PhoenixKitAI.Gettext

  alias PhoenixKit.Utils.Number

  @doc """
  Translates an error reason (atom or tagged tuple) into a user-facing
  string via gettext.
  """
  @spec message(term()) :: String.t()
  def message(:endpoint_not_found), do: gettext("Endpoint not found")
  def message(:endpoint_disabled), do: gettext("Endpoint is disabled")
  def message(:request_failed), do: gettext("The request could not be completed")
  def message(:invalid_endpoint_identifier), do: gettext("Invalid endpoint identifier")
  def message(:invalid_api_key), do: gettext("Invalid API key")
  def message(:api_key_forbidden), do: gettext("API key forbidden")
  def message(:model_not_found), do: gettext("Model not found")
  def message(:voice_not_found), do: gettext("Voice not found")

  def message(:voice_required),
    do:
      gettext("This provider needs a voice: pass voice_id:, or set the endpoint's default voice")

  def message(:speech_only_provider),
    do: gettext("This endpoint's provider only turns text into speech")

  def message({:missing_permission, permission}) when is_binary(permission),
    do:
      gettext("The API key is valid but lacks the permission %{permission}",
        permission: permission
      )

  def message({:missing_permission, _unnamed}),
    do: gettext("The API key is valid but lacks a permission this needs")

  def message(:insufficient_credits), do: gettext("Insufficient credits")
  def message(:rate_limited), do: gettext("Rate limited")
  def message(:request_timeout), do: gettext("Request timeout")

  def message(:concurrency_limit_timeout),
    do: gettext("Too many AI requests are running; this one waited too long for its turn")

  def message(:concurrency_queue_full),
    do: gettext("Too many AI requests are waiting; try again shortly")

  def message(:invalid_json_response), do: gettext("Invalid JSON response")
  def message(:no_choices_in_response), do: gettext("No choices in response")
  def message(:empty_response), do: gettext("The model's answer was empty")
  def message(:not_openrouter), do: gettext("Only an OpenRouter endpoint can report its credit")
  def message(:missing_api_key), do: gettext("The endpoint has no API key")

  def message({:unsupported_input, kinds}) when is_list(kinds),
    do:
      gettext("This model doesn't accept %{kinds}",
        kinds: Enum.map_join(kinds, ", ", &PhoenixKitAI.Tasks.need_label/1)
      )

  def message(:ambiguous_amount),
    do: gettext("A money amount is dollars with a decimal point, such as 20.00")

  def message(:invalid_response_format), do: gettext("Invalid response format")
  def message(:invalid_image_input), do: gettext("Invalid image input")

  def message(:invalid_embedding_input),
    do: gettext("Embedding input must be text or an image")

  def message(:invalid_embedding_role),
    do: gettext("An embedding role must be query or document")

  def message(:invalid_statements),
    do: gettext("Statements must be a list of texts")

  def message(:invalid_batch_items), do: gettext("Batch items must be a list")
  def message(:invalid_labels), do: gettext("Labels must be a list of words")

  def message(:invalid_run),
    do: gettext("A run needs a name: a non-empty string, atom or integer")

  def message(:item_timeout), do: gettext("The item took too long and was stopped")

  def message(:labels_look_like_options),
    do: gettext("Labels must be a list of words; pass options as the fourth argument")

  def message(:invalid_fallback_models),
    do: gettext("Fallback models must be a list of model ids")

  def message(:invalid_confirm), do: gettext("confirm: must be true or a list of images")

  def message({:unsupported_option, :group, reason}),
    do: gettext("A batch cannot group items here (%{reason})", reason: inspect(reason))

  def message(:missing_in_group),
    do: gettext("The answer for this item was missing from its group's answer")

  def message({:item_exit, _tag}), do: gettext("The item failed with an internal error")
  def message({:invalid_budget, _reason}), do: gettext("The budget must be an amount in dollars")

  def message({:policy_refused, reason}) when is_binary(reason) and reason != "", do: reason

  def message({:policy_refused, :policy_failed}),
    do: gettext("The site's check for AI calls failed, so the call was not made")

  def message({:policy_refused, _reason}), do: gettext("The site does not allow this AI call")

  def message({:unpriced_model, model}),
    do:
      gettext(
        "The cost of %{model} cannot be counted on this endpoint, and this site refuses calls it cannot count. Set a price on the endpoint.",
        model: to_string(model)
      )

  def message({:run_budget_reached, _run}),
    do: gettext("This run has spent its budget; it stops here for now")

  def message(:run_budget_without_run),
    do: gettext("A run budget needs a run tag (run:)")

  def message({:invalid_run_budget, _reason}),
    do: gettext("The run budget must be an amount in dollars")

  def message({:invalid_run_since, _value}),
    do: gettext("The run's start time (run_since:) must be a DateTime")

  def message({:exception, _kind}), do: gettext("The item failed with an internal error")

  # One request of `embed_many/3` raised or exited. The reason can carry a
  # stacktrace, so it stays out of the message.
  def message({:embedding_batch_exit, _reason}),
    do: gettext("The item failed with an internal error")

  def message({:unsupported_batch_verb, verb}),
    do: gettext("A batch cannot run %{verb}", verb: inspect(verb))

  # The model answered with prose (usually a refusal) instead of an image.
  # The prose travels in the tuple so the request log keeps the reason;
  # the user-facing message stays generic.
  def message({:no_image_in_response, _text}), do: gettext("The model returned no image")

  def message(:invalid_audio_response) do
    gettext("The TTS provider returned an unreadable audio response.")
  end

  def message(:empty_input), do: gettext("Input cannot be empty")
  def message(:endpoint_no_model), do: gettext("Endpoint has no model configured")

  def message(:integration_deleted) do
    gettext(
      "The integration used by this endpoint has been deleted. Please select a new one in the endpoint settings."
    )
  end

  def message(:integration_not_configured) do
    gettext(
      "No integration configured for this endpoint. Set up the API key in Settings → Integrations."
    )
  end

  def message({:api_error, status}) when is_integer(status) do
    gettext("API error: %{status}", status: status)
  end

  def message({:connection_error, reason}) do
    gettext("Connection error: %{reason}", reason: connection_reason(reason))
  end

  def message({:prompt_error, :not_found}), do: gettext("Prompt not found")
  def message({:prompt_error, :disabled}), do: gettext("Prompt is disabled")
  def message({:prompt_error, :empty_content}), do: gettext("Prompt has no content")
  def message({:prompt_error, :invalid_identifier}), do: gettext("Invalid prompt identifier")
  def message({:prompt_error, :content_not_string}), do: gettext("Content must be a string")

  def message({:prompt_error, {:missing_variables, vars}}) when is_list(vars) do
    gettext("Missing prompt variables: %{vars}", vars: Enum.join(vars, ", "))
  end

  def message({:prompt_error, reason}) do
    gettext("Prompt error: %{reason}", reason: inspect(reason))
  end

  def message(:not_supported), do: gettext("Not supported by this provider")
  def message(:reference_image_required), do: gettext("This operation needs a reference image")

  def message({:unsupported_option, key, value}) do
    shown =
      if is_binary(value) and byte_size(value) > 120,
        do: "<#{byte_size(value)} bytes>",
        else: inspect(value)

    gettext("The model does not accept %{option} = %{value}", option: key, value: shown)
  end

  def message({:too_many_images, count, max}) do
    gettext("Too many images: %{count} given, the model takes at most %{max}",
      count: count,
      max: max
    )
  end

  def message({:unknown_operation, operation}) do
    gettext("Unknown image operation: %{operation}", operation: inspect(operation))
  end

  def message({:missing_parameter, operation, key}) do
    gettext("Image operation %{operation} needs %{key}", operation: operation, key: key)
  end

  def message({:no_json_in_response, _text}), do: gettext("The model did not answer with JSON")

  def message({:output_truncated, _text}),
    do:
      gettext("The answer was cut off at the output limit; allow more output tokens (max_tokens)")

  def message({:model_not_listed, model}) do
    gettext("The provider's model list does not include %{model}", model: model)
  end

  def message({:budget_exceeded, :global}),
    do: gettext("The AI budget for the last 24 hours has been used up")

  def message({:budget_exceeded, :global_month}),
    do: gettext("The AI budget for this month has been used up")

  def message({:budget_exceeded, :endpoint}),
    do: gettext("This endpoint's budget for the last 24 hours has been used up")

  def message({:budget_exceeded, :user}),
    do: gettext("You have used your AI allowance for the last 24 hours")

  def message({:budget_exceeded, :user_calls}),
    do: gettext("You have made as many AI requests as allowed for the last 24 hours")

  def message({:budget_unmigrated, _scope}),
    do: gettext("AI spending limits need an update before AI requests can run again")

  def message({:task_limit_unmigrated, _task}),
    do: gettext("This task's spending limit needs an update before it can run again")

  def message(:money_migration_required),
    do: gettext("AI requests are paused until the latest database update has run")

  def message({:task_limit_exceeded, :task, unit, period}) do
    gettext("This AI task has reached its %{name}",
      name: PhoenixKitAI.GuardEvents.limit_name(unit, period)
    )
  end

  def message({:task_limit_exceeded, :user, unit, period}) do
    gettext("You have reached your %{name} in this AI task",
      name: PhoenixKitAI.GuardEvents.limit_name(unit, period)
    )
  end

  # The group only: the block's reason is not for the blocked person, and a
  # refusal is a journal row every holder of `ai` reads.
  def message({:task_disabled, _key}),
    do: gettext("This AI task's module is switched off, so the task cannot run")

  def message({:task_blocked, _group}),
    do: gettext("You are blocked from this AI task until an administrator lifts the block")

  def message({:model_unfit, missing}) when is_list(missing) do
    gettext("The endpoint's model cannot do what this task needs: %{needs}",
      needs: PhoenixKitAI.Tasks.need_labels(missing)
    )
  end

  def message({:model_unverified, unclear}) when is_list(unclear) do
    gettext(
      "It is not known whether the endpoint's model can do what this task needs (%{needs}). Mark the model's capabilities on the endpoint first.",
      needs: PhoenixKitAI.Tasks.need_labels(unclear)
    )
  end

  def message({:no_provider_for_params, []}) do
    gettext(
      "No provider of this model accepts all the request's parameters. Remove the ones it does not support from the endpoint."
    )
  end

  def message({:no_provider_for_params, params}) when is_list(params) do
    gettext(
      "No provider of this model accepts all the request's parameters (%{params}). Remove the ones it does not support from the endpoint.",
      params: Enum.join(params, ", ")
    )
  end

  def message({:capabilities_unavailable, _reason}),
    do: gettext("The provider's model list could not be fetched")

  def message({:conflicting_operations, first, second}) do
    gettext("Image operations %{first} and %{second} cannot be combined",
      first: first,
      second: second
    )
  end

  def message(:content_policy), do: gettext("The provider refused this content")

  def message({:content_policy, reason}) do
    gettext("The provider refused this content: %{reason}", reason: reason)
  end

  def message({:audio_too_large, bytes, max}) do
    gettext("Recording too large: %{bytes} bytes, the limit is %{max}", bytes: bytes, max: max)
  end

  def message(:unknown_audio_format),
    do: gettext("The recording's format could not be detected; pass it as format:")

  def message(:invalid_audio_input),
    do: gettext("The recording must be bytes, a map with data:, or a data URL")

  def message({:image_too_large, bytes, max}) do
    gettext("Image too large: %{bytes} bytes, the limit is %{max}", bytes: bytes, max: max)
  end

  # Shared by the image verbs and `PhoenixKitAI.Fetch`. None of these renders
  # the URL: it can carry a query string, a user and password, or a target
  # a remote server chose.
  def message({:unsafe_url, _url}), do: gettext("That URL cannot be fetched from here")

  # Only the image download returns these two.
  def message({:fetch_failed, _url, _reason}), do: gettext("The image could not be downloaded")

  def message({:fetch_failed, :too_many_redirects}),
    do: gettext("The image could not be downloaded")

  # `PhoenixKitAI.Fetch`: a page.
  def message({:fetch_failed, _reason}), do: gettext("The page could not be downloaded")

  def message({:disallowed_by_robots, _url}),
    do: gettext("The site's robots.txt does not allow fetching this page")

  def message({:redirect_without_location, _url}),
    do: gettext("The page redirected without saying where to")

  def message(:too_many_redirects), do: gettext("The page redirected too many times")

  def message(:deadline),
    do: gettext("Fetching the page took longer than its deadline allows")

  def message({:http_status, status}) when is_integer(status),
    do: gettext("The site answered with HTTP status %{status}", status: status)

  def message({:too_large, max}) when is_integer(max),
    do:
      gettext("The page is larger than %{max} bytes",
        max: Number.format(max, locale: :current)
      )

  def message({:unsupported_content_type, _type}),
    do: gettext("The page is not HTML or plain text")

  def message({:unsupported_content_encoding, _encoding}),
    do: gettext("The page was sent compressed, which is not supported")

  def message(:forbidden), do: gettext("You are not allowed to do this")
  def message(:module_disabled), do: gettext("The AI module is disabled")

  def message({:cutoff_in_future, kind}) do
    gettext("The cleanup boundary for %{kind} is in the future", kind: retention_kind(kind))
  end

  def message({:invalid_cutoff, kind}) do
    gettext("The cleanup boundary for %{kind} is not a date and time", kind: retention_kind(kind))
  end

  def message({:invalid_retention, kind}) do
    gettext("Invalid retention period for %{kind}", kind: retention_kind(kind))
  end

  def message(:prune_running), do: gettext("A journal cleanup is already running")

  def message(:stale_retention),
    do: gettext("The retention periods were changed by someone else; reload the page")

  def message({:foreign_key_blocks, table}) do
    gettext(
      "The table %{table} references the AI journal or the guard events in a way that would block or spread the deletion; nothing was deleted",
      table: table
    )
  end

  def message(:preview_timeout),
    do: gettext("Counting what would be deleted took too long")

  def message({:unknown_kind, _key}), do: gettext("Unknown kind of journal retention")

  def message(:settings_write_failed),
    do: gettext("The retention periods could not be saved")

  def message(:retention_busy),
    do: gettext("The retention periods are being saved by someone else; try again")

  def message(:enqueue_failed), do: gettext("The journal cleanup could not be queued")
  def message(:nothing_to_run), do: gettext("Choose what to clean up")

  def message(:preview_failed),
    do: gettext("Counting what would be deleted failed")

  def message({:prune_failed, "foreign_key_blocks"}),
    do:
      gettext(
        "A table references the AI journal or the guard events in a way that would block or spread the deletion; nothing was deleted"
      )

  def message({:prune_failed, "cutoff_in_future"}),
    do: gettext("A cleanup boundary was in the future; nothing was deleted")

  def message({:prune_failed, "invalid_cutoff"}),
    do: gettext("A cleanup boundary was not a date and time; nothing was deleted")

  def message({:prune_failed, "invalid_args"}),
    do: gettext("The cleanup job's arguments could not be read; nothing was deleted")

  def message({:prune_failed, "periods_changed"}),
    do: gettext("The periods changed after this cleanup was queued; nothing was deleted")

  def message({:prune_failed, _class}), do: gettext("The journal cleanup failed")

  # Passthrough for strings so legacy callers returning {:error, "..."}
  # still render something. New code should return atoms/tuples.
  # Automation nodes (`PhoenixKitAI.AutomationNodes`).
  def message(:image_came_out_empty),
    do: gettext("The image setting came out empty for this item, so there was nothing to look at")

  def message(:no_media), do: gettext("The item has no picture or file for this step")

  def message(:video_came_out_empty),
    do: gettext("The video setting came out empty for this item, so there was nothing to split")

  def message(:video_timeout), do: gettext("Splitting the video took too long")

  def message(:ffmpeg_missing),
    do: gettext("ffmpeg is not installed on the server, so the video could not be split")

  def message(:not_a_video), do: gettext("The file is not a video ffmpeg can read")
  def message({:frame_failed, _i}), do: gettext("A frame could not be cut from the video")
  def message({:audio_failed, _}), do: gettext("The video's sound could not be taken")

  def message({:invalid_setting, "max_tokens"}),
    do: gettext("Max tokens must be a whole number above 0")

  def message({:invalid_setting, "temperature"}),
    do: gettext("Temperature must be a number from 0 to 2")

  def message({:invalid_setting, "count"}),
    do: gettext("How many must be a whole number from 1 to 200")

  def message({:invalid_setting, "dimensions"}),
    do: gettext("Dimensions must be a whole number above 0")

  def message({:invalid_setting, "frames"}),
    do: gettext("Frames must be a whole number from 1 to 32")

  def message({:invalid_setting, "width"}),
    do: gettext("Frame width must be a whole number from 64 to 2048")

  def message({:invalid_setting, "min_confidence"}),
    do: gettext("Drop labels below must be a number from 0 to 1")

  def message(:schema_required),
    do: gettext("JSON is chosen, but the schema is empty or not an object")

  def message({:schema_mismatch, missing}) when is_list(missing),
    do:
      gettext("The answer lacks fields the schema requires: %{fields}",
        fields: Enum.join(missing, ", ")
      )

  def message({:schema_mismatch, _}), do: gettext("The answer is not a JSON object")

  def message({:file_too_large, size, max}),
    do:
      gettext("The file is too large (%{size} MB; at most %{max} MB)",
        size: div(size, 1_000_000),
        max: div(max, 1_000_000)
      )

  def message(:nothing_to_judge), do: gettext("Nothing to judge: no image and no text")

  def message({:not_media, _value}),
    do: gettext("The value given as media is not a file or an address")

  def message({:storage, _reason}),
    do: gettext("The file could not be read from the media library")

  def message({:storage_write, :no_buckets_configured}),
    do:
      gettext(
        "The frames could not be kept: no storage is set up. Set it up under Media, or keep the frames as data in the item"
      )

  def message({:storage_write, _reason}),
    do: gettext("The frames could not be stored in the media library")

  def message(:no_uploader),
    do: gettext("The frames could not be stored: the site has no Owner to own the files")

  # Judging (`PhoenixKitAI.Judging`).
  def message({:invalid_judgement, :no_json}),
    do: gettext("The judge did not answer with scores")

  def message({:invalid_judgement, problems}) when is_list(problems) do
    {missing, out_of_range} =
      Enum.split_with(problems, &match?({_key, :missing}, &1))

    case {criterion_keys(missing), criterion_keys(out_of_range)} do
      {[], []} ->
        gettext("The judge's scores could not be used")

      {[], range} ->
        gettext("The judge scored outside the scale for: %{criteria}",
          criteria: Enum.join(range, ", ")
        )

      {missing, []} ->
        gettext("The judge gave no score for: %{criteria}", criteria: Enum.join(missing, ", "))

      {missing, range} ->
        gettext(
          "The judge gave no score for: %{missing}; and scored outside the scale for: %{range}",
          missing: Enum.join(missing, ", "),
          range: Enum.join(range, ", ")
        )
    end
  end

  def message({:invalid_judgement, _}), do: gettext("The judge's scores could not be used")

  def message({:invalid_criteria, :empty}), do: gettext("Add at least one criterion to judge by")

  def message({:invalid_criteria, :duplicate_keys}),
    do: gettext("Two criteria have the same key")

  def message({:invalid_criteria, _}),
    do:
      gettext(
        "A criterion is not valid: each needs a name, a scale from low to high and a weight of 0 or more"
      )

  def message({:invalid_labels, :empty}), do: gettext("Add at least one label to choose from")

  def message({:invalid_labels, _}),
    do: gettext("Each label needs a name, and no two labels may have the same one")

  def message({:invalid_classification, _}),
    do: gettext("The model picked none of the labels")

  def message(:invalid_subject), do: gettext("Nothing to judge: no image and no text")

  def message(reason) when is_binary(reason), do: reason

  def message(reason) do
    gettext("Unexpected error: %{reason}", reason: inspect(reason))
  end

  # The criteria named in a judgement's problems, as text.
  defp criterion_keys(problems) do
    for {key, _problem} <- problems, is_binary(key) or is_atom(key), do: to_string(key)
  end

  defp retention_kind(:content), do: gettext("the content of journal entries")
  defp retention_kind(:requests), do: gettext("journal entries")
  defp retention_kind(:guard_events), do: gettext("guard events")
  defp retention_kind(other), do: inspect(other)

  # A connection error's kind, never its contents: a transport reason is an
  # atom or a tuple of atoms (`{:tls_alert, …}`), and anything else (an
  # exception from a caller's own adapter) is named by its module only.
  defp connection_reason(reason) when is_atom(reason), do: inspect(reason)

  defp connection_reason({:http_error, module, tag}) when is_atom(module) and is_atom(tag),
    do: "#{inspect(module)} #{inspect(tag)}"

  defp connection_reason({:http_error, module}) when is_atom(module), do: inspect(module)
  defp connection_reason({tag, _detail}) when is_atom(tag), do: inspect(tag)
  defp connection_reason(%{__exception__: true, __struct__: module}), do: inspect(module)
  defp connection_reason(_reason), do: gettext("unknown")
end
