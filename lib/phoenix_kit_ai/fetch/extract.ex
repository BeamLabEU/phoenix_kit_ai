defmodule PhoenixKitAI.Fetch.Extract do
  @moduledoc """
  An HTML page's main content as clean text, plus what its head says about it.

  No HTML parser is a dependency of this module, so this is a tolerant
  tag scanner with a readability-style heuristic, not a DOM:

    1. Comments and the contents of `script`, `style`, `noscript`,
       `template`, `svg`, `iframe`, `canvas`, `object` and `textarea` are
       dropped first.
    2. The title (`og:title`, else `<title>`), description (`description`,
       else `og:description`), `lang`, canonical URL and site name are read
       from what is left.
    3. The page is walked block by block. `nav`, `header`, `footer`, `aside`,
       `form`, `button`, `select`, `dialog` and `menu` are boilerplate and
       dropped with everything inside them, and so is any element whose
       `class` / `id` / `role` names boilerplate (`menu`, `sidebar`, `cookie`,
       `breadcrumb`, `share`, `comment`, `banner`, …) unless it also names
       content (`article`, `content`, `main`, `post`, `entry`, `body`, `text`).
       A void element (`<br class="nav">`) is never dropped that way; one
       whose end tag may be left out (`p`, `li`, `dt`, `dd`, `tr`, `td`,
       `th`, `option`) ends where a browser ends it — at the next `<p>` or
       `<div>` after a `<p>`, the next item of its list, its parent's end tag.
    4. When the page marks its main content (`main`, `article`,
       `role="main"`) and that holds at least a fifth of the text, only it is
       kept.
    5. A short block that is mostly link text (a row of links outside any
       `nav`) is dropped — not a heading (a post's title linking to the
       post) and not preformatted text.

  The text keeps the structure a model reads well: blocks separated by a blank
  line, headings as `#`…`######`, list items as `- `, entities decoded,
  whitespace collapsed, a block repeated right after itself dropped.
  """

  @raw_text ~w(script style noscript template svg iframe canvas object textarea)
  @boilerplate ~w(nav header footer aside form button select dialog menu)
  @void ~w(area base br col embed hr img input link meta param source track wbr)
  @block ~w(address article blockquote body dd details div dl dt figcaption figure h1 h2 h3 h4 h5 h6 hr li main ol p pre section summary table tbody td tfoot th thead tr ul br)
  @main ~w(main article)

  # Elements whose end tag may be left out: the opening tags that end one,
  # and the elements that, open inside it, hold a nested one instead.
  @cells {~w(td th tr tbody thead tfoot), ~w(table)}
  @implied_end %{
    "p" =>
      {~w(address article aside blockquote details div dl fieldset figcaption figure footer form h1 h2 h3 h4 h5 h6 header hr main menu nav ol p pre section table ul),
       []},
    "li" => {~w(li), ~w(ul ol menu)},
    "dt" => {~w(dt dd), ~w(dl)},
    "dd" => {~w(dt dd), ~w(dl)},
    "tr" => {~w(tr tbody thead tfoot), ~w(table)},
    "td" => @cells,
    "th" => @cells,
    "option" => {~w(option optgroup), []}
  }

  @type t :: %{
          text: String.t(),
          title: String.t() | nil,
          description: String.t() | nil,
          lang: String.t() | nil,
          canonical: String.t() | nil,
          site_name: String.t() | nil,
          main_content?: boolean()
        }

  @doc "The main text and metadata of `html` (see the moduledoc)."
  @spec extract(String.t()) :: t()
  def extract(html) when is_binary(html) do
    html = html |> utf8() |> strip_raw()
    meta = metadata(html)
    blocks = blocks(html)

    main = Enum.filter(blocks, & &1.main?)
    total = blocks |> Enum.map(& &1.chars) |> Enum.sum()
    main_chars = main |> Enum.map(& &1.chars) |> Enum.sum()
    use_main? = main != [] and main_chars * 5 >= total and main_chars > 0

    text =
      if(use_main?, do: main, else: blocks)
      |> Enum.reject(&link_row?/1)
      |> Enum.map(&render/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.dedup()
      |> Enum.join("\n\n")

    Map.merge(meta, %{text: text, main_content?: use_main?})
  end

  @doc "Decodes HTML entities (named ones in common use, and every numeric one)."
  @spec decode_entities(String.t()) :: String.t()
  def decode_entities(text) do
    Regex.replace(re(:entity), text, fn whole, name ->
      entity(name) || whole
    end)
  end

  # ── stage 1 ──────────────────────────────────────────────────────────

  # A page that is not UTF-8 is read as Latin-1 (close enough to
  # windows-1252 for text a model reads).
  defp utf8(html) do
    if String.valid?(html) do
      html
    else
      case :unicode.characters_to_binary(html, :latin1) do
        bin when is_binary(bin) -> bin
        _ -> String.replace_invalid(html)
      end
    end
  end

  # Every scan here is linear in the page: a lazy `<x>.*?</x>` regex retries
  # from each opening tag that has no closing one, which is quadratic on a
  # hostile page (tens of thousands of `<script>` with no `</script>`).
  defp strip_raw(html) do
    html =
      html
      |> drop_between("<!--", "-->")
      |> drop_between("<![CDATA[", "]]>")
      |> without_stray_lt()

    # An unclosed one runs to the end of the page.
    Enum.reduce(@raw_text, html, &drop_elements(&2, &1, :to_end))
  end

  # A run of `<` with no `>` between them: only its first and its last can
  # be part of a tag (`<a title="x<y">`, `a < b</p>`); the ones in between
  # become spaces. After it each `<x[^>]*>` attempt scans at most two
  # openers' worth of page before its `>`, so no regex below rescans the
  # page from each of a run of unclosed `<script ` (5 MB of them took
  # minutes). One binary scan, linear.
  defp without_stray_lt(html) do
    case :binary.matches(html, ["<", ">"]) do
      [] -> html
      marks -> html |> strays(marks, [], 0, []) |> IO.iodata_to_binary()
    end
  end

  # `run` holds the `<` positions since the last `>`, newest first.
  defp strays(html, [{at, 1} | rest], run, from, acc) do
    if :binary.at(html, at) == ?< do
      strays(html, rest, [at | run], from, acc)
    else
      {from, acc} = blank_inner(html, run, from, acc)
      strays(html, rest, [], from, acc)
    end
  end

  defp strays(html, [], run, from, acc) do
    {from, acc} = blank_inner(html, run, from, acc)
    [acc, binary_part(html, from, byte_size(html) - from)]
  end

  # Every `<` of the run but its first and its last, replaced by a space.
  defp blank_inner(html, [_last | inner_and_first], from, acc) when length(inner_and_first) > 1 do
    inner_and_first
    |> Enum.reverse()
    |> tl()
    |> Enum.reduce({from, acc}, fn at, {from, acc} ->
      {at + 1, [acc, binary_part(html, from, at - from), " "]}
    end)
  end

  defp blank_inner(_html, _run, from, acc), do: {from, acc}

  # Each `open … close` span replaced by a space; an `open` with no `close`
  # after it is left as it is.
  defp drop_between(html, open, close), do: drop_between(html, open, close, [])

  defp drop_between(html, open, close, acc) do
    with {start, len} <- :binary.match(html, open),
         rest = binary_part(html, start + len, byte_size(html) - start - len),
         {close_start, close_len} <- :binary.match(rest, close) do
      after_close = close_start + close_len
      tail = binary_part(rest, after_close, byte_size(rest) - after_close)
      drop_between(tail, open, close, [acc, binary_part(html, 0, start), " "])
    else
      :nomatch -> IO.iodata_to_binary([acc, html])
    end
  end

  # Each `<tag …>…</tag>` (any case) replaced by a space, the first closing
  # tag ending it. An opening tag with no closing one after it drops the rest
  # of the page (`:to_end`) or is left as it is (`:keep`).
  defp drop_elements(html, tag, unclosed) do
    open = Regex.compile!("<#{tag}\\b[^>]*>", "i")
    close = Regex.compile!("</#{tag}\\s*>", "i")
    drop_elements(html, open, close, unclosed, 0, [])
  end

  defp drop_elements(html, open, close, unclosed, from, acc) do
    case element_span(html, open, close, from) do
      {:span, start, stop} ->
        kept = binary_part(html, from, start - from)
        drop_elements(html, open, close, unclosed, stop, [acc, kept, " "])

      {:unclosed, start} when unclosed == :to_end ->
        IO.iodata_to_binary([acc, binary_part(html, from, start - from), " "])

      _none ->
        IO.iodata_to_binary([acc, binary_part(html, from, byte_size(html) - from)])
    end
  end

  # The byte span of the first element at or after `from`: `{:span, start, stop}`,
  # `{:unclosed, start}` or nil. Each search starts where the last one ended.
  defp element_span(html, open, close, from) do
    with [{start, len}] <- Regex.run(open, html, return: :index, offset: from) do
      case Regex.run(close, html, return: :index, offset: start + len) do
        [{close_start, close_len}] -> {:span, start, close_start + close_len}
        nil -> {:unclosed, start}
      end
    end
  end

  # The text between the first `<tag …>` and the `</tag>` after it, or nil.
  defp element_text(html, tag) do
    open = Regex.compile!("<#{tag}\\b[^>]*>", "i")
    close = Regex.compile!("</#{tag}\\s*>", "i")

    with [{start, len}] <- Regex.run(open, html, return: :index),
         [{close_start, _}] <- Regex.run(close, html, return: :index, offset: start + len) do
      binary_part(html, start + len, close_start - start - len)
    end
  end

  # ── stage 2 ──────────────────────────────────────────────────────────

  defp metadata(html) do
    metas = metas(html)

    %{
      title:
        clean(metas["og:title"]) ||
          clean(element_text(html, "title")),
      description: clean(metas["description"]) || clean(metas["og:description"]),
      lang: clean(first(~r/<html\b[^>]*\blang\s*=\s*["']?([^"'\s>]+)/i, html)),
      canonical: canonical(html),
      site_name: clean(metas["og:site_name"])
    }
  end

  defp metas(html) do
    ~r/<meta\b([^>]*)>/i
    |> Regex.scan(html, capture: :all_but_first)
    |> Enum.reduce(%{}, fn [attrs], acc ->
      attrs = attributes(attrs)
      name = attrs["name"] || attrs["property"]

      if is_binary(name) and is_binary(attrs["content"]),
        do: Map.put_new(acc, String.downcase(name), attrs["content"]),
        else: acc
    end)
  end

  defp canonical(html) do
    ~r/<link\b([^>]*)>/i
    |> Regex.scan(html, capture: :all_but_first)
    |> Enum.find_value(fn [attrs] ->
      attrs = attributes(attrs)

      if attrs["rel"]
         |> to_string()
         |> String.downcase()
         |> String.split()
         |> Enum.member?("canonical"),
         do: clean(attrs["href"])
    end)
  end

  defp attributes(text) do
    :attribute
    |> re()
    |> Regex.scan(text)
    |> Map.new(fn [_ | [name | values]] ->
      {String.downcase(name), values |> Enum.reject(&(&1 == "")) |> List.first("")}
    end)
  end

  defp first(regex, html) do
    case Regex.run(regex, html, capture: :all_but_first) do
      [value | _] -> value
      _ -> nil
    end
  end

  defp clean(nil), do: nil

  defp clean(text) do
    case text |> strip_tags() |> decode_entities() |> squeeze() do
      "" -> nil
      value -> value
    end
  end

  defp strip_tags(text), do: Regex.replace(~r/<[^>]*>/, text, " ")

  # ── stage 3: blocks ──────────────────────────────────────────────────

  # The walk's state: the open drop (tag name, depth of the same name and
  # the count of each other name opened inside it),
  # the open main-content elements (each its tag name and the depth of
  # that name inside it, innermost first), how deep inside a link it is, the block being
  # filled (its kind and text) and the blocks done (newest first).
  defp blocks(html) do
    body =
      case Regex.run(~r/<body\b[^>]*>(.*)/is, html, capture: :all_but_first) do
        [inner] -> inner
        _ -> drop_elements(html, "head", :keep)
      end

    state = %{drop: nil, main: [], link: 0, kind: :p, text: [], links: [], done: []}

    ~r/<[^>]*>/
    |> Regex.split(body, include_captures: true)
    |> Enum.reduce(state, &step/2)
    |> flush()
    |> Map.fetch!(:done)
    |> Enum.reverse()
  end

  defp step("<" <> _ = tag, state) do
    case tag_info(tag) do
      nil -> state
      info -> on_tag(info, state)
    end
  end

  defp step(_text, %{drop: {_, _, _}} = state), do: state

  defp step(text, state) do
    text = decode_entities(text)
    state = %{state | text: [state.text, text]}
    if state.link > 0, do: %{state | links: [state.links, text]}, else: state
  end

  # Inside a dropped element: the depth of its own name, and how many of
  # each other name were opened inside it.
  defp on_tag(tag, %{drop: {_, _, _} = drop} = state) do
    case in_drop(tag, drop) do
      {:inside, drop} -> %{state | drop: drop}
      :closed -> %{state | drop: nil}
      # Ended by a tag that belongs outside it: the tag counts there.
      :ended -> on_tag(tag, %{state | drop: nil})
    end
  end

  # A void element never starts a drop (nothing would close it): a
  # `<br class="nav">` is a line break.
  defp on_tag({:open, name, attrs}, state) do
    cond do
      name in @void and name != "br" ->
        state

      name not in @void and
          (name in @boilerplate or (unlikely?(attrs) and name not in ["body", "html", "main"])) ->
        state |> flush() |> Map.put(:drop, {name, 1, %{}})

      true ->
        state
        |> then(&if(name in @block, do: flush(&1), else: &1))
        |> open(name, attrs)
    end
  end

  defp on_tag({:close, name}, state) do
    state
    |> then(&if(name in @block, do: flush(&1), else: &1))
    |> close(name)
  end

  # A dropped element whose end tag may be left out (`<p>`, `<li>`, a table
  # cell…) ends where a browser ends it: at an opening tag that implies its
  # end (a `<p>` or a `<div>` after a `<p>`, the next `<li>` of its list),
  # or at the closing tag of an element it is inside. Any other element
  # ends only at its own closing tag.
  defp in_drop({:open, tag, _attrs}, {name, depth, inner} = drop) do
    cond do
      implied_end?(name, tag, inner) -> :ended
      tag in @void -> {:inside, drop}
      tag == name -> {:inside, {name, depth + 1, inner}}
      true -> {:inside, {name, depth, Map.update(inner, tag, 1, &(&1 + 1))}}
    end
  end

  defp in_drop({:close, name}, {name, 1, _inner}), do: :closed
  defp in_drop({:close, name}, {name, depth, inner}), do: {:inside, {name, depth - 1, inner}}

  defp in_drop({:close, tag}, {name, depth, inner} = drop) do
    case Map.get(inner, tag, 0) do
      0 when is_map_key(@implied_end, name) -> :ended
      0 -> {:inside, drop}
      n -> {:inside, {name, depth, Map.put(inner, tag, n - 1)}}
    end
  end

  # `tag` opening inside a dropped `name` ends it: one of the tags that end
  # it, and none of the elements that would hold a nested one (a `<ul>`
  # inside a dropped `<li>`) open inside it.
  defp implied_end?(name, tag, inner) do
    case @implied_end do
      %{^name => {enders, holders}} ->
        tag in enders and Enum.all?(holders, &(Map.get(inner, &1, 0) == 0))

      _ ->
        false
    end
  end

  defp open(state, "a", _attrs), do: %{state | link: state.link + 1}

  defp open(state, name, attrs) do
    state = %{state | main: open_main(state.main, name, attrs)}

    case name do
      "li" -> %{state | kind: :li}
      "h" <> n when n in ~w(1 2 3 4 5 6) -> %{state | kind: {:h, String.to_integer(n)}}
      "pre" -> %{state | kind: :pre}
      _ -> state
    end
  end

  # Main content ends where the element that opened it closes — the same
  # tag name back at its depth — so a `<div role="main">` ends at its own
  # `</div>`, not at the page's end.
  # Each open main-content element is `{name, inner}`: `inner` counts the
  # elements opened while it was the innermost one, by name, so a closing
  # tag is matched to what it closes.
  defp open_main(stack, name, attrs) do
    cond do
      name in @main or attrs["role"] == "main" ->
        [{name, %{}} | stack]

      stack == [] ->
        stack

      true ->
        [{top, inner} | rest] = stack
        [{top, Map.update(inner, name, 1, &(&1 + 1))} | rest]
    end
  end

  # A closing tag closes, from the innermost main element out, the first
  # element of its name: one opened inside an entry (counted down), or the
  # entry itself — and, like a browser, every main element left open inside
  # what it closes.
  defp close_main(stack, name) do
    case Enum.split_while(stack, fn {open, inner} ->
           open != name and Map.get(inner, name, 0) == 0
         end) do
      {_inside, [{open, inner} | rest]} ->
        if Map.get(inner, name, 0) > 0,
          do: [{open, Map.update!(inner, name, &(&1 - 1))} | rest],
          else: rest

      {_inside, []} ->
        stack
    end
  end

  defp close(state, "a"), do: %{state | link: max(state.link - 1, 0)}

  # The kind a list item, heading or preformatted block gave lasts until it
  # closes, so a `<p>` inside an `<li>` is still the item; a list's end
  # ends an item left without its `</li>`.
  defp close(state, name) when name in ~w(li ul ol menu h1 h2 h3 h4 h5 h6 pre),
    do: %{state | kind: :p, main: close_main(state.main, name)}

  defp close(state, name), do: %{state | main: close_main(state.main, name)}

  defp flush(%{text: text, links: links, kind: kind, main: main} = state) do
    text = IO.iodata_to_binary(text)
    squeezed = if kind == :pre, do: String.trim(text), else: squeeze(text)

    done =
      if squeezed == "" do
        state.done
      else
        link_chars = links |> IO.iodata_to_binary() |> squeeze() |> String.length()

        [
          %{
            kind: kind,
            text: squeezed,
            chars: String.length(squeezed),
            link_chars: link_chars,
            main?: main != []
          }
          | state.done
        ]
      end

    %{state | text: [], links: [], done: done}
  end

  # Only the name is matched by a regex, anchored at the start; the rest is
  # the attributes. (A single regex over the whole tag backtracks through a
  # long run of whitespace at every position: quadratic on a hostile tag.)
  defp tag_info(tag) do
    with true <- String.ends_with?(tag, ">"),
         inner = binary_part(tag, 1, byte_size(tag) - 2),
         [whole, slash, name] <- Regex.run(re(:tag_name), inner) do
      name = String.downcase(name)

      if slash == "/" do
        {:close, name}
      else
        attrs =
          inner
          |> binary_part(byte_size(whole), byte_size(inner) - byte_size(whole))
          |> String.trim_trailing()
          |> String.replace_suffix("/", "")

        {:open, name, attributes(attrs)}
      end
    else
      _ -> nil
    end
  end

  defp unlikely?(attrs) do
    names = Enum.map_join(["class", "id", "role"], " ", &Map.get(attrs, &1, ""))

    String.trim(names) != "" and Regex.match?(re(:unlikely), names) and
      not Regex.match?(re(:likely), names)
  end

  # ── stage 5 ──────────────────────────────────────────────────────────

  # A row of links: mostly link text and short. A long paragraph full of
  # links is still text.
  # A heading that is a link (a post's title linking to the post) is the
  # title, and preformatted text is never a row of links.
  defp link_row?(%{kind: :pre}), do: false
  defp link_row?(%{kind: {:h, _}}), do: false
  defp link_row?(%{chars: chars, link_chars: links}), do: chars < 300 and links * 2 > chars

  defp render(%{kind: :li, text: text}), do: "- " <> text
  defp render(%{kind: {:h, n}, text: text}), do: String.duplicate("#", n) <> " " <> text
  defp render(%{text: text}), do: text

  # A no-break space is a space here (`String.split/1` keeps it).
  defp squeeze(text),
    do: text |> String.replace("\u00A0", " ") |> String.split() |> Enum.join(" ")

  # ── regexes ──────────────────────────────────────────────────────────

  # The regexes run once per tag or text run, compiled once per node: a
  # `~r` in a function body is compiled again on every call under OTP 28,
  # which on a page of 100 000 tags is most of the time spent.
  defp re(name) do
    key = {__MODULE__, :re, name}

    case :persistent_term.get(key, nil) do
      nil ->
        regex = compile(name)
        :persistent_term.put(key, regex)
        regex

      regex ->
        regex
    end
  end

  defp compile(:entity), do: ~r/&(#[xX][0-9a-fA-F]+|#[0-9]+|[a-zA-Z][a-zA-Z0-9]*);/

  # A name starts only where no name character precedes it, and nothing
  # backtracks into it: otherwise a long name with no usable value after it
  # is retried from each of its characters (quadratic).
  defp compile(:attribute),
    do:
      ~r/(?<![-a-zA-Z0-9_:.])([a-zA-Z_:][-a-zA-Z0-9_:.]*+)\s*+=\s*+(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/

  defp compile(:tag_name), do: ~r/\A\s*(\/?)\s*([a-zA-Z][a-zA-Z0-9:-]*)/

  defp compile(:unlikely),
    do:
      ~r/(?:^|[\s_\-])(?:nav|navbar|menu|header|footer|sidebar|side-bar|breadcrumbs?|cookies?|consent|banner|advert|ads?|sponsor|social|share|sharing|related|recommended|comments?|popup|modal|newsletter|subscribe|signup|login|skip|masthead|toolbar|pagination|pager)(?:$|[\s_\-])/i

  defp compile(:likely), do: ~r/article|content|main|post|entry|body|text|story/i

  # ── entities ─────────────────────────────────────────────────────────

  @named %{
    "amp" => "&",
    "lt" => "<",
    "gt" => ">",
    "quot" => "\"",
    "apos" => "'",
    "nbsp" => " ",
    "ndash" => "–",
    "mdash" => "—",
    "hellip" => "…",
    "lsquo" => "‘",
    "rsquo" => "’",
    "ldquo" => "“",
    "rdquo" => "”",
    "laquo" => "«",
    "raquo" => "»",
    "bdquo" => "„",
    "copy" => "©",
    "reg" => "®",
    "trade" => "™",
    "euro" => "€",
    "pound" => "£",
    "yen" => "¥",
    "cent" => "¢",
    "deg" => "°",
    "middot" => "·",
    "bull" => "•",
    "times" => "×",
    "shy" => "",
    "zwj" => "",
    "zwnj" => ""
  }

  defp entity("#x" <> hex), do: codepoint(Integer.parse(hex, 16))
  defp entity("#X" <> hex), do: codepoint(Integer.parse(hex, 16))
  defp entity("#" <> dec), do: codepoint(Integer.parse(dec))
  defp entity(name), do: Map.get(@named, name)

  defp codepoint({cp, ""}) when cp in 1..0xD7FF or cp in 0xE000..0x10FFFF, do: <<cp::utf8>>
  defp codepoint(_), do: nil
end
