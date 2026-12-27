defmodule PhoenixKitAI.ProviderError do
  @moduledoc false

  alias PhoenixKitAI.Json
  # What a provider said when it refused a call.
  #
  # 1. The class its body names where the HTTP status alone misleads:
  #    money (`:insufficient_credits`, never worth a retry) sent as a 429,
  #    a 400 or a 403, and a transient budget sent as a 402. Only what the
  #    providers document, and one wording they do not (Anthropic's
  #    credit-balance 400, below):
  #
  #    * Z.ai — https://docs.z.ai/api-reference/api-code: `error.code` 1113
  #      (insufficient balance or no resource package), 1309 (GLM Coding
  #      Plan expired), 1314 (enterprise package expired), 1316 and 1317
  #      (usage limit reached, no balance for extra usage), each on a 429.
  #      1302 (rate limit) and 1305 (overloaded) stay `:rate_limited`.
  #    * OpenAI — https://developers.openai.com/api/docs/guides/error-codes:
  #      a 429 with `error.code` credit_balance_exhausted,
  #      organization_spend_limit_exceeded, project_spend_limit_exceeded or
  #      organization_usage_limit_exceeded, whose `error.type` "can still
  #      be" insufficient_quota (taken from either field).
  #    * Anthropic — https://platform.claude.com/docs/en/api/errors and
  #      https://platform.claude.com/docs/en/api/rate-limits: 402
  #      billing_error; the spend-cap 429, a rate_limit_error whose
  #      `error.details.error_code` is enforced_spend_limit_reached; the 400
  #      invalid_request_error of a spend limit you set, whose message
  #      starts "You have reached your specified (workspace) API usage
  #      limits". The one undocumented body read here: the 400
  #      invalid_request_error of a prepaid credit balance run out, whose
  #      message starts "Your credit balance is too low". It is on neither
  #      page; the wording is the one quoted in
  #      anthropics/anthropic-sdk-typescript#618 and
  #      anthropics/anthropic-sdk-python#1646. It is matched only on a 400
  #      and only at the start of the message, so no rate limit can be read
  #      as money (and never retried) through it.
  #    * OpenRouter — https://openrouter.ai/docs/api-reference/errors and
  #      https://openrouter.ai/docs/api_reference/limits: 402 (credits); a
  #      403 whose `error.metadata.limit_source` is a spent guardrail,
  #      workspace or key budget. A 402 whose `limit_source` is
  #      openrouter_in_flight_budget is transient (wait for Retry-After and
  #      retry): `:rate_limited`.
  #    * DeepSeek — https://api-docs.deepseek.com/quick_start/error_codes:
  #      402 Insufficient Balance, 429 rate limit; the status says it.
  #    * Mistral (https://docs.mistral.ai/admin/billing-usage/usage-limits)
  #      and xAI (https://docs.x.ai/developers/debugging) document no money
  #      error body: their 402 and 429 go by the status.
  #    * ElevenLabs — https://elevenlabs.io/docs/eleven-api/resources/errors:
  #      the error is under `detail`, not `error`, with the reason in `code`
  #      and an older name of it in `status`. The status misleads both ways:
  #      a wrong key is a 400, and a spent quota (`quota_exceeded`) and a
  #      missing permission of a good key (`missing_permissions`) are 401s.
  #      A 422 has a list there: `[%{loc, msg, type}]` (Mistral's too).
  #
  # 2. A note of the provider's own words for the request row: its status,
  #    code and message — the message trimmed, key-shaped words taken out,
  #    never the whole body nor any other header — the Retry-After of an
  #    error that is not about money, in seconds, and the provider's id of
  #    the request (`request-id`, Anthropic; `x-request-id`, OpenAI and the
  #    others of its shape; `x-amzn-requestid`, Amazon Bedrock), to look the
  #    call up on the provider's side.
  #    The HTTP doors (`Completion`, `Providers.HTTP`) clear the note before
  #    each request and put what the headers say (`put_response/1`);
  #    `Completion.handle_error_status/2` adds the rest;
  #    the row writers in `PhoenixKitAI` take it. It lives in the calling
  #    process, so the `{:error, reason}` shape every caller matches on
  #    stays as it is.

  @key {__MODULE__, :note}
  @max_message 300

  @zai_money ~w(1113 1309 1314 1316 1317)
  @openai_money ~w(insufficient_quota credit_balance_exhausted organization_spend_limit_exceeded
                   project_spend_limit_exceeded organization_usage_limit_exceeded)
  @openrouter_money ~w(openrouter_credits openrouter_guardrail_budget openrouter_workspace_budget
                       openrouter_key_limit)
  @anthropic_money_400 ~r/^(You have reached your specified (workspace )?API usage limits|Your credit balance is too low)/

  # Words that look like a credential: a prefixed key (`sk-…`, `xai-…`),
  # an AWS key id, a bearer token, or a long unbroken token with a digit or
  # both cases in it — a Z.ai `id.secret`, base64, a JWT, a 32-hex request
  # id. A long run of plain words (`organization_usage_limit_exceeded`)
  # stays. A `/`-joined token whose every part reads as a part of a model
  # id or a path — under 16 characters, or with a `-` or `.` in it — is
  # judged part by part, so `meta-llama/llama-3.1-405b-instruct` or
  # `Qwen/Qwen2.5-72B-Instruct` stays readable; any other `/`-joined token
  # is judged whole, so an AWS secret key (40 base64 characters with `/`)
  # goes. The cost: a base64 secret whose `/`-parts all happen to be short
  # or to hold a `-`/`.` is kept. A link keeps its scheme, host and path,
  # each path part judged alone (a key-shaped one goes); its query and
  # fragment values and any user:password go.
  @prefixed_key ~r/\b(?:sk|rk|pk|xai|gsk|key)[-_][A-Za-z0-9_\-\*\.+\/=]{6,}|\bAKIA[0-9A-Z]{16}\b|\bBearer\s+\S+/
  @long_token ~r/[A-Za-z0-9_\-\.+\/=]{32,}/
  @long_part ~r/[A-Za-z0-9_\-\.+=]{32,}/
  @link ~r/\bhttps?:\/\/[^\s]+/
  @code_shape ~r/\A[A-Za-z0-9_.\-]{1,64}\z/
  @request_id_shape ~r/\A[A-Za-z0-9_.:\-]{1,128}\z/

  @doc false
  @spec parse(term()) :: map() | nil
  def parse(body) when is_binary(body) do
    case Json.decode(body) do
      {:ok, %{"error" => %{} = error}} -> error
      {:ok, %{"error" => message}} when is_binary(message) -> %{"message" => message}
      {:ok, %{"detail" => detail}} -> parse_detail(detail)
      _ -> nil
    end
  end

  def parse(_body), do: nil

  # Given the shape of the others, plus `reasons`: every name the body has for
  # what went wrong, which only this shape is judged by (`detail_class/1`).
  defp parse_detail(%{} = detail) do
    reasons = Enum.filter([detail["code"], detail["status"]], &is_binary/1)

    if reasons == [] and not is_binary(detail["message"]),
      do: nil,
      else: Map.merge(detail, %{"code" => List.first(reasons), "reasons" => reasons})
  end

  # Validation errors: where and what, never `input`, which repeats the request.
  defp parse_detail([_ | _] = errors) do
    lines =
      for %{"msg" => msg} = error when is_binary(msg) <- errors do
        case Enum.filter(List.wrap(error["loc"]), &(is_binary(&1) or is_integer(&1))) do
          [] -> msg
          loc -> "#{Enum.join(loc, ".")}: #{msg}"
        end
      end

    if lines != [], do: %{"type" => "validation_error", "message" => Enum.join(lines, "; ")}
  end

  defp parse_detail(_other), do: nil

  @doc false
  # The class a parsed error body names, or nil to go by the status.
  @spec class(integer(), map() | nil) ::
          :insufficient_credits
          | :rate_limited
          | :model_not_found
          | :invalid_api_key
          | :voice_not_found
          | {:missing_permission, String.t() | nil}
          | nil
  def class(_status, nil), do: nil

  def class(status, %{"reasons" => reasons} = error) when is_list(reasons),
    do: detail_class(error) || if(unknown_model?(status, error), do: :model_not_found)

  def class(status, error) do
    cond do
      field(error, ["metadata", "limit_source"]) == "openrouter_in_flight_budget" -> :rate_limited
      money?(status, error) -> :insufficient_credits
      unknown_model?(status, error) -> :model_not_found
      true -> nil
    end
  end

  @detail_classes %{
    "quota_exceeded" => :insufficient_credits,
    "insufficient_credits" => :insufficient_credits,
    "invalid_api_key" => :invalid_api_key,
    "voice_not_found" => :voice_not_found,
    "model_not_found" => :model_not_found
  }

  defp detail_class(%{"reasons" => reasons} = error) do
    if Enum.any?(reasons, &(&1 in ["missing_permissions", "insufficient_permissions"])),
      do: {:missing_permission, permission(error["message"])},
      else: Enum.find_value(reasons, &@detail_classes[&1])
  end

  # "… is missing the permission user_read to execute this operation."
  defp permission(message) when is_binary(message) do
    case Regex.run(~r/\bpermissions? [`'"]?([a-z]+(?:_[a-z]+)+)\b/, message) do
      [_, name] -> name
      nil -> nil
    end
  end

  defp permission(_none), do: nil

  # A model id the provider does not serve (misspelled, or retired since the
  # endpoint was set up): OpenRouter answers 400 "… is not a valid model ID",
  # others 404 "model … not found" / "does not exist".
  defp unknown_model?(status, error) when status in [400, 404] do
    message = if is_binary(error["message"]), do: error["message"], else: ""

    field(error, ["code"]) in ["model_not_found", "invalid_model"] or
      (message =~
         ~r/not a valid model|\bmodel\b.{0,80}?\b(not found|does not exist|doesn't exist)|no such model|unknown model/i and
         not (message =~ ~r/account|billing|quota|credit|balance|payment|key/i))
  end

  defp unknown_model?(_status, _error), do: false

  defp money?(status, error) do
    code_string(field(error, ["code"])) in @zai_money or
      field(error, ["code"]) in @openai_money or
      field(error, ["type"]) in ["insufficient_quota", "billing_error"] or
      field(error, ["details", "error_code"]) == "enforced_spend_limit_reached" or
      field(error, ["metadata", "limit_source"]) in @openrouter_money or
      field(error, ["metadata", "error_type"]) == "payment_required" or
      (status == 400 and is_binary(error["message"]) and
         error["message"] =~ @anthropic_money_400)
  end

  @doc false
  # Adds what the error body said to the note of this request.
  @spec note(integer(), map() | nil, {:error, term()}) :: :ok
  def note(status, error, {:error, reason}) do
    note =
      (Process.get(@key) || %{})
      |> maybe_put(:code, error && code(status, error))
      |> maybe_put(:message, error && message(error))
      |> drop_retry_after(reason)

    if Map.drop(note, [:status]) == %{},
      do: Process.delete(@key),
      else: Process.put(@key, Map.put(note, :status, status))

    :ok
  end

  @doc false
  # A new request: nothing from an earlier one carries over.
  @spec clear() :: :ok
  def clear do
    Process.delete(@key)
    :ok
  end

  @doc false
  # What the headers of a refused request say: its Retry-After, as seconds
  # (an unreadable one is left out; nothing here waits on it, so it is not
  # capped), and the provider's id of the request. Neither is content.
  @spec put_response(Req.Response.t()) :: :ok
  def put_response(%Req.Response{} = response) do
    note =
      %{}
      |> maybe_put(:retry_after_s, retry_after_s(response))
      |> maybe_put(:request_id, request_id(response))

    if note != %{}, do: Process.put(@key, note)
    :ok
  end

  defp retry_after_s(response) do
    case retry_after_ms(response) do
      ms when is_integer(ms) -> div(ms + 999, 1000)
      _ -> nil
    end
  end

  defp retry_after_ms(response) do
    Req.Response.get_retry_after(response)
  rescue
    _ -> nil
  end

  # The first of these headers holding an id-shaped value (letters, digits
  # and `_-.:`, at most 128 characters); anything else is left out.
  defp request_id(response) do
    ["request-id", "x-request-id", "x-amzn-requestid"]
    |> Enum.flat_map(&Req.Response.get_header(response, &1))
    |> Enum.find(&(&1 =~ @request_id_shape))
  end

  @doc false
  # A provider's words as they are kept anywhere: trimmed, key-shaped words out.
  @spec clean(String.t()) :: String.t() | nil
  def clean(text) when is_binary(text), do: message(%{"message" => text})

  @doc false
  # The note of the request that just failed, taken so it reaches one row.
  @spec take() :: map() | nil
  def take, do: Process.delete(@key)

  @doc false
  # The row's `error_message`: the module's text, then the provider's
  # words unless the text already says them, then its code.
  @spec describe(String.t(), map()) :: String.t()
  def describe(text, note) do
    message = if same_words?(note[:message], text), do: nil, else: note[:message]

    case {message, note[:code]} do
      {nil, nil} -> text
      {nil, code} -> "#{text} (#{code})"
      {message, nil} -> "#{text} — #{message}"
      {message, code} -> "#{text} — #{message} (#{code})"
    end
  end

  defp same_words?(nil, _text), do: true
  defp same_words?(message, text), do: String.contains?(plain(text), plain(message))

  defp plain(text), do: text |> String.trim_trailing(".") |> String.downcase()

  defp drop_retry_after(note, :insufficient_credits), do: Map.delete(note, :retry_after_s)
  defp drop_retry_after(note, _reason), do: note

  @doc false
  # The most specific code the body carries that reads as a code: a short
  # token, nothing key-shaped, a number as much as a string. OpenRouter's
  # numeric `code` repeats the status and says nothing more.
  @spec code(integer(), map() | nil) :: String.t() | nil
  def code(_status, nil), do: nil

  def code(status, error) do
    [
      field(error, ["details", "error_code"]),
      field(error, ["metadata", "limit_source"]),
      error["code"],
      field(error, ["metadata", "error_type"]),
      error["type"]
    ]
    |> Enum.find_value(fn
      code when is_integer(code) and code != status -> shaped(Integer.to_string(code))
      code when is_binary(code) -> shaped(code)
      _ -> nil
    end)
  end

  defp shaped(code), do: if(code_shaped?(code), do: code)

  defp code_shaped?(code), do: code =~ @code_shape and redact(code) == code

  defp code_string(code) when is_integer(code), do: Integer.to_string(code)
  defp code_string(code), do: code

  # A NUL goes too: valid in a provider's JSON, refused by Postgres in `text`
  # and `jsonb`, where it would raise and lose the row.
  defp message(%{"message" => message}) when is_binary(message) do
    message
    |> redact()
    |> String.replace("\0", "")
    |> String.split()
    |> Enum.join(" ")
    |> cap()
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp message(_error), do: nil

  defp redact(text) do
    text
    |> String.replace(@link, &redact_link/1)
    |> String.replace(@prefixed_key, "[redacted]")
    |> String.replace(@long_token, &judge_token/1)
  end

  defp judge_token(token) do
    parts = String.split(token, "/")

    if length(parts) > 1 and Enum.all?(parts, &path_part?/1),
      do: String.replace(token, @long_part, &judge/1),
      else: judge(token)
  end

  defp path_part?(part), do: String.length(part) < 16 or String.contains?(part, ["-", "."])

  defp judge(token) do
    if token =~ ~r/[0-9]/ or (token =~ ~r/[a-z]/ and token =~ ~r/[A-Z]/),
      do: "[redacted]",
      else: token
  end

  defp redact_link(link) do
    case String.split(link, ~r/[?#]/, parts: 2, include_captures: true) do
      [base, mark, rest] -> redact_base(base) <> mark <> redact_values(rest)
      [base] -> redact_base(base)
    end
  end

  defp redact_base(base) do
    ~r/\A(https?:\/\/)[^\/@\s]+@/
    |> Regex.replace(base, "\\1[redacted]@")
    |> String.replace(@long_part, &judge/1)
  end

  defp redact_values(rest), do: Regex.replace(~r/=[^&#\s]+/, rest, "=[redacted]")

  # At most @max_message code points, so at most four times as many bytes
  # however many combining marks one character carries.
  defp cap(text) do
    text
    |> String.codepoints()
    |> Enum.take(@max_message)
    |> Enum.join()
  end

  defp field(map, [key]) when is_map(map), do: map[key]
  defp field(map, [key | rest]) when is_map(map), do: field(map[key], rest)
  defp field(_value, _path), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
