defmodule PhoenixKitAI.Fetch.Robots do
  @moduledoc """
  robots.txt, parsed and matched the way RFC 9309 says: the groups whose
  user-agent names our product token (compared case-insensitively, the
  line's value read up to its first character that cannot be in a token, so
  `PhoenixKitAI/1.0` names `phoenixkitai`), else the `*` groups; in them the
  rule matching the most octets wins (`*` matches any run of characters, a
  trailing `$` anchors the end), an `Allow` winning a tie; no matching rule
  allows, and `/robots.txt` itself is always allowed. Paths and rules are
  compared percent-encoded: a non-ASCII octet is encoded, an encoded
  unreserved character decoded. Lines other than `User-agent`, `Allow`,
  `Disallow` and `Crawl-delay` (a `Sitemap`, say) are ignored and do not
  end a group. `Crawl-delay` (seconds), which the RFC leaves out, is read
  from the same groups. A rule longer than 4 096 octets is ignored.
  """

  @rule_max 4_096
  @keys ~w(user-agent allow disallow crawl-delay)

  @type rule :: {:allow | :disallow, String.t()}
  @type t :: %{rules: [rule()], crawl_delay: number() | nil}

  @doc "Everything allowed: a robots.txt that is missing (4xx) or empty."
  @spec allow_all() :: t()
  def allow_all, do: %{rules: [], crawl_delay: nil}

  @doc "Everything disallowed: a robots.txt that could not be read (5xx, unreachable)."
  @spec deny_all() :: t()
  def deny_all, do: %{rules: [{:disallow, "/"}], crawl_delay: nil}

  @doc "The rules of `body` that apply to `agent` (our product token, e.g. `\"PhoenixKitAI\"`)."
  @spec parse(String.t(), String.t()) :: t()
  def parse(body, agent) when is_binary(body) do
    agent = agent |> to_string() |> token()
    groups = groups(body)

    ours = Enum.filter(groups, fn {agents, _lines} -> agent != "" and agent in agents end)

    # Every group naming us counts (a file may split one); with none, every
    # `*` group.
    lines =
      case ours do
        [] ->
          groups
          |> Enum.filter(fn {agents, _} -> "*" in agents end)
          |> Enum.flat_map(&elem(&1, 1))

        _ ->
          Enum.flat_map(ours, &elem(&1, 1))
      end

    # An empty Disallow allows everything: it is no rule.
    rules =
      for {key, value} <- lines,
          key in ["allow", "disallow"],
          value != "",
          byte_size(value) <= @rule_max do
        {if(key == "allow", do: :allow, else: :disallow), normalize(value)}
      end

    delay =
      Enum.find_value(lines, fn
        {"crawl-delay", value} -> parse_delay(value)
        _ -> nil
      end)

    %{rules: rules, crawl_delay: delay}
  end

  @doc "Whether `path` (with its query string) may be fetched under `robots`."
  @spec allowed?(t(), String.t()) :: boolean()
  def allowed?(%{rules: rules}, path) do
    path = if path in [nil, ""], do: "/", else: normalize(path)

    if robots_txt?(path) do
      true
    else
      rules
      |> Enum.filter(fn {_kind, pattern} -> matches?(pattern, path) end)
      |> Enum.max_by(fn {kind, pattern} -> {byte_size(pattern), kind == :allow} end, fn -> nil end)
      |> case do
        nil -> true
        {kind, _pattern} -> kind == :allow
      end
    end
  end

  defp robots_txt?(path), do: path == "/robots.txt" or String.starts_with?(path, "/robots.txt?")

  # ── parsing ──────────────────────────────────────────────────────────

  # A group is one or more User-agent lines followed by its rules; a
  # User-agent line after a rule starts the next group.
  defp groups(body) do
    body
    |> String.split(~r/\r\n|\r|\n/)
    |> Enum.map(&line/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce({[], nil}, fn
      {"user-agent", agent}, {groups, {agents, lines, :agents}} ->
        {groups, {[token(agent) | agents], lines, :agents}}

      {"user-agent", agent}, {groups, current} ->
        {close(groups, current), {[token(agent)], [], :agents}}

      _line, {groups, nil} ->
        # A rule before any User-agent belongs to no group.
        {groups, nil}

      # Crawl-delay is no rule of RFC 9309's: it does not end the run of
      # User-agent lines that starts a group.
      {"crawl-delay", _} = line, {groups, {agents, lines, mode}} ->
        {groups, {agents, [line | lines], mode}}

      line, {groups, {agents, lines, _}} ->
        {groups, {agents, [line | lines], :rules}}
    end)
    |> then(fn {groups, current} -> close(groups, current) end)
    |> Enum.reverse()
  end

  defp close(groups, nil), do: groups
  defp close(groups, {agents, lines, _}), do: [{agents, Enum.reverse(lines)} | groups]

  defp line(raw) do
    raw = raw |> String.split("#", parts: 2) |> hd() |> String.trim()

    with [key, value] <- String.split(raw, ":", parts: 2),
         key = key |> String.trim() |> String.downcase(),
         true <- key in @keys do
      {key, String.trim(value)}
    else
      _ -> nil
    end
  end

  # A user-agent value as a product token: `*`, else its leading run of
  # letters, `_` and `-`, lower-cased (`PhoenixKitAI/1.0 (+url)` → `phoenixkitai`).
  defp token(value) do
    value = String.trim(value)

    if String.starts_with?(value, "*") do
      "*"
    else
      case Regex.run(~r/\A[a-zA-Z_-]+/, value) do
        [token] -> String.downcase(token)
        nil -> ""
      end
    end
  end

  defp parse_delay(value) do
    case Float.parse(value) do
      {delay, _} when delay >= 0 -> delay
      _ -> nil
    end
  end

  # ── matching ─────────────────────────────────────────────────────────

  # The literal pieces between `*` are found leftmost first, each after the
  # one before: the first anchored at the start, after a trailing `$` the
  # last anchored at the end. Taking the leftmost place of a piece never
  # loses a match a later place would have, so this decides the same as
  # trying every place — linear in the path per rule (`:binary.match/3`),
  # where advancing a set of positions octet by octet was pattern × path.
  defp matches?(pattern, path) do
    {pattern, anchored?} =
      if String.ends_with?(pattern, "$"),
        do: {binary_part(pattern, 0, byte_size(pattern) - 1), true},
        else: {pattern, false}

    [first | rest] = :binary.split(pattern, "*", [:global])

    cond do
      not String.starts_with?(path, first) -> false
      rest == [] and anchored? -> path == first
      rest == [] -> true
      anchored? -> anchored_tail?(path, byte_size(first), rest)
      true -> find_pieces(path, byte_size(first), rest) != nil
    end
  end

  # The pieces before the last found in order, and the last one the path's
  # end, starting no earlier than where they left off.
  defp anchored_tail?(path, from, pieces) do
    {middle, [last]} = Enum.split(pieces, -1)

    case find_pieces(path, from, middle) do
      nil ->
        false

      after_middle ->
        byte_size(path) - byte_size(last) >= after_middle and String.ends_with?(path, last)
    end
  end

  # Where the pieces end, each found leftmost after the one before; nil
  # when one is not there.
  defp find_pieces(_path, from, []), do: from
  defp find_pieces(path, from, ["" | rest]), do: find_pieces(path, from, rest)

  defp find_pieces(path, from, [piece | rest]) do
    case :binary.match(path, piece, scope: {from, byte_size(path) - from}) do
      {at, len} -> find_pieces(path, at + len, rest)
      :nomatch -> nil
    end
  end

  # RFC 9309 §2.2.2: compared percent-encoded — a non-ASCII (or control or
  # space) octet encoded, an encoded unreserved character decoded, the hex
  # of every other escape upper-cased.
  # Consecutive `*` are one.
  defp normalize(text) do
    text
    |> String.replace(~r/\*{2,}/, "*")
    |> decode_unreserved()
    |> URI.encode(&(&1 > 0x20 and &1 < 0x7F))
  end

  defp decode_unreserved(text) do
    Regex.replace(~r/%([0-9a-fA-F]{2})/, text, fn _whole, hex ->
      char = String.to_integer(hex, 16)

      if unreserved?(char),
        do: <<char>>,
        else: "%" <> String.upcase(hex)
    end)
  end

  defp unreserved?(char),
    do: char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?-, ?., ?_, ?~]
end
