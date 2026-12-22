defmodule PhoenixKitAI.ContentHashes do
  @moduledoc """
  "Has this content changed since last time?" — a stored hash per source, so a
  crawler (or any repeated ingest) skips the pages whose text is what it was.

  `PhoenixKitAI.RequestCache` keys on the *request*: a re-rendered prompt, a
  new model or an edited endpoint is a miss, and the cache is ETS on one node,
  gone on restart. A crawler wants the opposite: a key on the *content* the
  model would see — the extracted text, not the HTML around it, which changes
  with every ad and timestamp — kept across restarts. That is this table:
  one row per `(namespace, source_key)` holding the hash of what was last
  recorded for it.

      text = PhoenixKitAI.Fetch.fetch(url) |> ... # the clean text
      case PhoenixKitAI.ContentHashes.check("saali:pages", url, text) do
        {:unchanged, _hash} -> :skip
        {status, hash} when status in [:new, :changed] ->
          with {:ok, _} <- process(text),
               do: PhoenixKitAI.ContentHashes.record("saali:pages", url, {:hash, hash})
      end

  `check/3` only reads; `record/4` writes, so a page whose processing failed
  is not marked as done. `changed?/3` is the boolean of `check/3`.

  ## The hash

  `hash/2` is `"sha256:" <> hex` over the content after normalisation:
  Unicode NFC, every run of whitespace one space, trimmed — so a re-crawl that
  only re-indents the page or swaps `\\r\\n` for `\\n` is unchanged.
  `normalize: false` hashes the bytes as given. A map of fields
  (`%{"title" => …, "body" => …}`) is hashed field by field in key order, so
  the order a map happens to list them in never matters. A struct is hashed by
  what it says it is — its module, then its string form or its fields, as a
  nested value is. A caller that
  already holds a hash passes `{:hash, hash}` anywhere content is taken.

  ## Keys

  `namespace` is the caller's (`"saali:pages"`, `"catalogue:import"`;
  at most 255 bytes); `source_key` names the source in it (a URL, an id;
  at most 2 048 bytes — a URL in its percent-encoded form fits). Bytes, not
  characters: the pair is one entry of a unique B-tree index, which takes
  at most about 2 700 bytes. `"ai."` namespaces are this module's own
  (`PhoenixKitAI.Translations` pins translations under `"ai.translation:…"`).
  Rows are kept until deleted (`delete/2`, `delete_namespace/1`); journal
  retention does not touch them. `unchecked_since/3` lists the sources a crawl
  did not see again — pages that went away.
  """

  import Ecto.Query

  alias PhoenixKitAI.ContentHash

  @namespace_max 255
  @key_max 2048
  @hash_max 100

  @type content :: String.t() | %{optional(term()) => term()} | {:hash, String.t()}
  @type status :: :new | :changed | :unchanged

  @doc """
  The hash of `content` (see the moduledoc). Options: `normalize:` (default
  `true`).
  """
  @spec hash(content(), keyword()) :: String.t()
  def hash(content, opts \\ [])

  def hash({:hash, hash}, _opts) when is_binary(hash), do: hash

  def hash(text, opts) when is_binary(text) do
    "sha256:" <> hex(:crypto.hash(:sha256, normalize(text, opts)))
  end

  # A struct by what it says it is, as a nested value is encoded
  # (`encode_value/2`): its module, then its string form or its fields.
  def hash(%_{} = value, opts) do
    "sha256:" <> hex(:crypto.hash(:sha256, encode_value(value, opts)))
  end

  def hash(%{} = fields, opts) when not is_struct(fields) do
    "sha256:" <> hex(:crypto.hash(:sha256, encode_fields(fields, opts)))
  end

  @doc """
  Whether `content` differs from what was last recorded for the source:
  `{:new, hash}` when nothing was, `{:changed, hash}` or `{:unchanged, hash}`.
  Reads only. `{:error, reason}` for an invalid namespace or key.
  """
  @spec check(String.t(), String.t(), content(), keyword()) ::
          {status(), String.t()} | {:error, term()}
  def check(namespace, source_key, content, opts \\ []) do
    with :ok <- validate(namespace, source_key),
         {:ok, hash} <- stored_form(hash(content, opts)) do
      case get(namespace, source_key) do
        nil -> {:new, hash}
        %ContentHash{content_hash: ^hash} -> {:unchanged, hash}
        %ContentHash{} -> {:changed, hash}
      end
    end
  end

  @doc "True unless `content` is what was last recorded for the source (a new source is changed)."
  @spec changed?(String.t(), String.t(), content(), keyword()) :: boolean()
  def changed?(namespace, source_key, content, opts \\ []) do
    match?(
      {status, _} when status in [:new, :changed],
      check(namespace, source_key, content, opts)
    )
  end

  @doc """
  Records `content` as what the source holds now using an upsert. `changed_at`
  moves only when the hash differs from the stored one; `checked_at` always.
  Options: `normalize:`, `metadata:` (a map stored with the row, replacing the
  previous one; nothing content-like belongs there — keep it to ids and
  counts), `now:` (a `DateTime`, for tests and backfills).

  Returns `{:ok, status, row}` with the status observed by the read before the upsert
  (concurrent writers may observe the same previous value), or `{:error, reason}` (`:invalid_hash` for a `{:hash, hash}` that is
  empty or longer than 100 bytes).
  """
  @spec record(String.t(), String.t(), content(), keyword()) ::
          {:ok, status(), ContentHash.t()} | {:error, term()}
  def record(namespace, source_key, content, opts \\ []) do
    with :ok <- validate(namespace, source_key),
         {:ok, hash} <- stored_form(hash(content, opts)) do
      now = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> usec()
      previous = get(namespace, source_key)

      status =
        case previous do
          nil -> :new
          %ContentHash{content_hash: ^hash} -> :unchanged
          _ -> :changed
        end

      row = %ContentHash{
        namespace: namespace,
        source_key: source_key,
        content_hash: hash,
        content_bytes: bytes(content),
        metadata: clean_metadata(Keyword.get(opts, :metadata)),
        changed_at: now,
        checked_at: now,
        inserted_at: now,
        updated_at: now
      }

      # `changed_at` keeps the stored moment when the hash is the same, also
      # under a concurrent writer: the comparison is the database's.
      on_conflict =
        from(c in ContentHash,
          update: [
            set: [
              content_hash: fragment("EXCLUDED.content_hash"),
              content_bytes: fragment("EXCLUDED.content_bytes"),
              metadata: fragment("EXCLUDED.metadata"),
              checked_at: fragment("EXCLUDED.checked_at"),
              updated_at: fragment("EXCLUDED.updated_at"),
              changed_at:
                fragment(
                  "CASE WHEN ? = EXCLUDED.content_hash THEN ? ELSE EXCLUDED.changed_at END",
                  c.content_hash,
                  c.changed_at
                )
            ]
          ]
        )

      case repo().insert(row,
             on_conflict: on_conflict,
             conflict_target: [:namespace, :source_key],
             returning: true
           ) do
        {:ok, row} -> {:ok, status, row}
        {:error, _} = error -> error
      end
    end
  end

  @doc "The stored row of a source, or nil."
  @spec get(String.t(), String.t()) :: ContentHash.t() | nil
  def get(namespace, source_key) when is_binary(namespace) and is_binary(source_key),
    do: repo().get_by(ContentHash, namespace: namespace, source_key: source_key)

  def get(_namespace, _source_key), do: nil

  @doc "The stored hash of a source, or nil."
  @spec stored_hash(String.t(), String.t()) :: String.t() | nil
  def stored_hash(namespace, source_key) do
    case get(namespace, source_key) do
      %ContentHash{content_hash: hash} -> hash
      nil -> nil
    end
  end

  @doc """
  The sources of `namespace` not recorded since `since` (a `DateTime`): what
  a crawl that started at `since` did not see again. Options: `limit:`
  (default 1 000).
  """
  @spec unchecked_since(String.t(), DateTime.t(), keyword()) :: [ContentHash.t()]
  def unchecked_since(namespace, %DateTime{} = since, opts \\ []) when is_binary(namespace) do
    from(c in ContentHash,
      where: c.namespace == ^namespace and c.checked_at < ^since,
      order_by: [asc: c.checked_at, asc: c.source_key],
      limit: ^Keyword.get(opts, :limit, 1_000)
    )
    |> repo().all()
  end

  @doc "Forgets one source: the next `check/3` reads it as new."
  @spec delete(String.t(), String.t()) :: :ok
  def delete(namespace, source_key) do
    from(c in ContentHash, where: c.namespace == ^namespace and c.source_key == ^source_key)
    |> repo().delete_all()

    :ok
  end

  @doc "Forgets every source of a namespace; returns how many."
  @spec delete_namespace(String.t()) :: non_neg_integer()
  def delete_namespace(namespace) when is_binary(namespace) do
    {count, _} = from(c in ContentHash, where: c.namespace == ^namespace) |> repo().delete_all()
    count
  end

  # ── internals ─────────────────────────────────────────────────────────

  defp validate(namespace, source_key) do
    cond do
      not valid_text?(namespace, @namespace_max) or String.trim(namespace) == "" ->
        {:error, :invalid_namespace}

      not valid_text?(source_key, @key_max) ->
        {:error, :invalid_source_key}

      true ->
        :ok
    end
  end

  # The column holds 100 characters: a caller's own `{:hash, hash}` longer
  # than that is refused here, not by the insert raising.
  @doc false
  def valid_hash?(hash), do: valid_text?(hash, @hash_max)

  defp stored_form(hash) do
    if valid_hash?(hash), do: {:ok, hash}, else: {:error, :invalid_hash}
  end

  defp valid_text?(value, max) do
    is_binary(value) and byte_size(value) in 1..max and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp normalize(text, opts) do
    if Keyword.get(opts, :normalize, true) do
      text
      |> String.normalize(:nfc)
      |> String.split()
      |> Enum.join(" ")
    else
      text
    end
  end

  # The material a map of fields is hashed over: an encoding of our own,
  # length-prefixed and tagged by type, so a stored hash stays what it was
  # across OTP releases (`term_to_binary/2`, even `:deterministic`, promises
  # no stable bytes between them) and a text never reads as a number, a list
  # or a nested map. Keys are strings (`:title` and `"title"` are one key),
  # in byte order.
  defp encode_fields(fields, opts) do
    pairs =
      fields
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(&elem(&1, 0))

    IO.iodata_to_binary([
      "M",
      Integer.to_string(length(pairs)),
      ":"
      | Enum.map(pairs, fn {key, value} -> [sized(key), encode_value(value, opts)] end)
    ])
  end

  defp encode_value(text, opts) when is_binary(text), do: ["s", sized(normalize(text, opts))]
  defp encode_value(nil, _opts), do: "n"
  defp encode_value(true, _opts), do: "T"
  defp encode_value(false, _opts), do: "F"

  defp encode_value(value, _opts) when is_integer(value),
    do: ["i", sized(Integer.to_string(value))]

  defp encode_value(value, _opts) when is_float(value),
    do: ["f", sized(:erlang.float_to_binary(value, [:short]))]

  defp encode_value(value, _opts) when is_atom(value), do: ["a", sized(Atom.to_string(value))]

  defp encode_value(values, opts) when is_list(values),
    do: ["l", Integer.to_string(length(values)), ":" | Enum.map(values, &encode_value(&1, opts))]

  defp encode_value(value, opts) when is_tuple(value),
    do: ["t", encode_value(Tuple.to_list(value), opts)]

  # A struct by what it says it is (`Decimal`, `Date`, `DateTime`…), else by
  # its fields.
  defp encode_value(%module{} = value, opts) do
    case String.Chars.impl_for(value) do
      nil -> ["S", sized(inspect(module)), encode_fields(Map.from_struct(value), opts)]
      _impl -> ["S", sized(inspect(module)), sized(to_string(value))]
    end
  end

  defp encode_value(%{} = value, opts), do: ["m", encode_fields(value, opts)]
  # A pid, a reference, a function: no content to compare; its printed form.
  defp encode_value(value, _opts), do: ["x", sized(inspect(value))]

  defp sized(text), do: [Integer.to_string(byte_size(text)), ":", text]

  # The columns are `utc_datetime_usec`, whose dump refuses a DateTime of
  # lower precision (one parsed from ISO 8601 without a fraction, say).
  defp usec(%DateTime{microsecond: {value, _precision}} = now),
    do: %{now | microsecond: {value, 6}}

  defp bytes(text) when is_binary(text), do: byte_size(text)

  defp bytes(%{} = fields) when not is_struct(fields) do
    Enum.reduce(fields, 0, fn
      {_key, value}, acc when is_binary(value) -> acc + byte_size(value)
      _, acc -> acc
    end)
  end

  defp bytes(_content), do: nil

  # The row's metadata as its JSON column stores and returns it: string keys,
  # NUL out of every string, invalid UTF-8 replaced — the same cleaning a
  # review's payload gets (`PhoenixKitAI.Review.json_map/1`), so a bad string
  # is cleaned rather than refused by the database or raising in the encoder.
  # A value that is not a map is left to the insert to refuse, as before.
  defp clean_metadata(%{} = metadata), do: PhoenixKitAI.Review.json_map(metadata)
  defp clean_metadata(nil), do: %{}
  defp clean_metadata(other), do: other

  defp hex(digest), do: Base.encode16(digest, case: :lower)

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
