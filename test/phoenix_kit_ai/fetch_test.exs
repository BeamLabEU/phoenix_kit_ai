defmodule PhoenixKitAI.FetchTest do
  @moduledoc """
  `PhoenixKitAI.Fetch` against `Req.Test` stubs — no network: robots.txt,
  retries, the per-host pace, redirects, the size bound and the extraction.
  """

  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias PhoenixKitAI.Fetch
  alias PhoenixKitAI.Fetch.{Extract, HostState, Pinned, Robots}

  @page """
  <!doctype html>
  <html lang="et">
  <head>
    <title>Saal A — Example</title>
    <meta name="description" content="A hall for 40 &amp; more">
    <meta property="og:site_name" content="Example">
    <link rel="canonical" href="https://example.test/saal-a">
    <style>body { color: red }</style>
    <script>var nav = "<nav>not a tag</nav>";</script>
  </head>
  <body>
    <header><a href="/">Home</a> <a href="/halls">Halls</a></header>
    <nav><ul><li><a href="/a">A</a></li><li><a href="/b">B</a></li></ul></nav>
    <div class="cookie-banner">We use cookies. <button>OK</button></div>
    <main>
      <h1>Saal A</h1>
      <p>A bright hall with room for forty people, a projector and a small kitchen.</p>
      <ul><li><p>Projector</p></li><li>Kitchen</li></ul>
      <p>Price: 50&nbsp;€ per hour &mdash; weekends 70&#160;€.</p>
      <div class="share"><a href="/fb">Facebook</a> <a href="/x">X</a></div>
    </main>
    <aside>Other halls nearby</aside>
    <footer>© Example 2026 · <a href="/privacy">Privacy</a></footer>
  </body>
  </html>
  """

  setup do
    case Process.whereis(HostState) do
      nil -> start_supervised!(HostState)
      _ -> :ok
    end

    HostState.clear()
    on_exit(&HostState.clear/0)
    :ok
  end

  defp opts(extra \\ []) do
    Keyword.merge(
      [
        req_options: [plug: {Req.Test, __MODULE__}],
        allow_internal: true,
        rate_limit_ms: 0,
        base_delay_ms: 0
      ],
      extra
    )
  end

  # Routes by path: robots.txt answers `robots`, everything else `page`.
  defp stub(robots, page) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:hit, conn.request_path, Plug.Conn.get_req_header(conn, "user-agent")})

      case conn.request_path do
        "/robots.txt" -> robots.(conn)
        _ -> page.(conn)
      end
    end)
  end

  defp html(conn, body, status \\ 200) do
    conn
    |> Plug.Conn.put_resp_content_type("text/html")
    |> Plug.Conn.send_resp(status, body)
  end

  defp text(conn, body, status \\ 200) do
    conn
    |> Plug.Conn.put_resp_content_type("text/plain")
    |> Plug.Conn.send_resp(status, body)
  end

  describe "fetch/2" do
    test "returns the main content as clean text, with the head's metadata" do
      stub(&text(&1, "", 404), &html(&1, @page))

      assert {:ok, page} = Fetch.fetch("https://example.test/saal-a", opts())

      assert page.title == "Saal A — Example"
      assert page.description == "A hall for 40 & more"
      assert page.lang == "et"
      assert page.canonical == "https://example.test/saal-a"
      assert page.site_name == "Example"
      assert page.status == 200
      assert page.content_type == "text/html"
      assert page.final_url == "https://example.test/saal-a"
      assert page.main_content?
      assert page.attempts == 1
      assert page.bytes == byte_size(@page)
      refute Map.has_key?(page, :html)

      assert page.text ==
               """
               # Saal A

               A bright hall with room for forty people, a projector and a small kitchen.

               - Projector

               - Kitchen

               Price: 50 € per hour — weekends 70 €.\
               """

      for gone <- [
            "Home",
            "Halls",
            "cookies",
            "Other halls",
            "Privacy",
            "Facebook",
            "color",
            "nav"
          ],
          do: refute(page.text =~ gone, "#{gone} should be gone")

      assert_received {:hit, "/robots.txt", [ua]}
      assert ua =~ "PhoenixKitAI/"
    end

    test "robots.txt: a disallowed path is not requested, and the rules are cached per host" do
      robots = """
      User-agent: *
      Disallow: /private
      Allow: /private/open$
      """

      stub(&text(&1, robots), &html(&1, "<p>#{&1.request_path}</p>"))

      assert {:error, {:disallowed_by_robots, "https://example.test/private/x"}} =
               Fetch.fetch("https://example.test/private/x", opts())

      assert {:ok, %{text: "/private/open"}} =
               Fetch.fetch("https://example.test/private/open", opts())

      assert {:ok, _} = Fetch.fetch("https://example.test/public", opts())

      hits = collect_hits()
      assert Enum.count(hits, &(&1 == "/robots.txt")) == 1
      refute "/private/x" in hits
      assert Fetch.allowed?("https://example.test/private/y", opts()) == false
    end

    test "robots.txt that cannot be read disallows, unless told otherwise; robots: false skips it" do
      stub(&text(&1, "oops", 503), &html(&1, "<p>ok</p>"))

      assert {:error, {:disallowed_by_robots, _}} = Fetch.fetch("https://down.test/a", opts())

      HostState.clear()

      assert {:ok, %{text: "ok"}} =
               Fetch.fetch("https://down.test/a", opts(robots_unreachable: :allow))

      HostState.clear()
      assert {:ok, _} = Fetch.fetch("https://down.test/b", opts(robots: false))
      refute "/robots.txt" in (collect_hits() |> Enum.drop(2))
    end

    test "retries a 503 and a 429 with backoff, then succeeds" do
      counter = :counters.new(1, [])

      stub(&text(&1, "", 404), fn conn ->
        :counters.add(counter, 1, 1)

        case :counters.get(counter, 1) do
          1 -> text(conn, "busy", 503)
          2 -> conn |> Plug.Conn.put_resp_header("retry-after", "0") |> text("slow down", 429)
          _ -> html(conn, "<p>third time</p>")
        end
      end)

      assert {:ok, %{text: "third time", attempts: 3}} =
               Fetch.fetch("https://flaky.test/p", opts(max_attempts: 3))
    end

    test "gives up after max_attempts and says why" do
      stub(&text(&1, "", 404), &text(&1, "busy", 503))

      assert {:error, {:http_status, 503}} =
               Fetch.fetch("https://flaky.test/p", opts(max_attempts: 2))

      stub(&text(&1, "", 404), &Req.Test.transport_error(&1, :econnrefused))

      assert {:error, {:fetch_failed, :econnrefused}} =
               Fetch.fetch("https://flaky.test/p", opts(max_attempts: 2))
    end

    test "requests to one host start at least rate_limit_ms apart" do
      stub(&text(&1, "", 404), &html(&1, "<p>x</p>"))
      started = System.monotonic_time(:millisecond)

      for n <- 1..3, do: {:ok, _} = Fetch.fetch("https://slow.test/#{n}", opts(rate_limit_ms: 60))

      # robots.txt + 3 pages = 4 slots, 3 gaps of 60 ms.
      assert System.monotonic_time(:millisecond) - started >= 180
    end

    test "Crawl-delay raises the pace" do
      stub(&text(&1, "User-agent: *\nCrawl-delay: 0.1\n"), &html(&1, "<p>x</p>"))
      {:ok, _} = Fetch.fetch("https://delay.test/1", opts())
      started = System.monotonic_time(:millisecond)
      {:ok, _} = Fetch.fetch("https://delay.test/2", opts())
      {:ok, _} = Fetch.fetch("https://delay.test/3", opts())
      assert System.monotonic_time(:millisecond) - started >= 100
    end

    test "follows redirects (checking each hop) up to max_redirects" do
      stub(&text(&1, "", 404), fn conn ->
        case conn.request_path do
          "/old" -> conn |> Plug.Conn.put_resp_header("location", "/new") |> text("", 301)
          "/loop" -> conn |> Plug.Conn.put_resp_header("location", "/loop") |> text("", 302)
          _ -> html(conn, "<p>new</p>")
        end
      end)

      assert {:ok, %{text: "new", final_url: "https://r.test/new", url: "https://r.test/old"}} =
               Fetch.fetch("https://r.test/old", opts())

      assert {:error, :too_many_redirects} =
               Fetch.fetch("https://r.test/loop", opts(max_redirects: 2))
    end

    test "custom headers stay on the original origin across page and robots requests" do
      check = fn conn ->
        expected = if conn.host == "first.test", do: ["local"], else: []
        assert Plug.Conn.get_req_header(conn, "x-origin") == expected
        conn
      end

      stub(fn conn -> conn |> check.() |> text("", 404) end, fn conn ->
        conn = check.(conn)

        case conn.request_path do
          "/start" ->
            conn |> Plug.Conn.put_resp_header("location", "/next") |> text("", 302)

          "/next" ->
            conn
            |> Plug.Conn.put_resp_header("location", "https://other.test/end")
            |> text("", 302)

          "/end" ->
            html(conn, "<p>done</p>")
        end
      end)

      assert {:ok, %{text: "done"}} =
               Fetch.fetch("https://first.test/start", opts(headers: [{"x-origin", "local"}]))
    end

    test "an internal host is refused unless allowed; only http(s)" do
      assert {:error, {:unsafe_url, _}} =
               Fetch.fetch("http://127.0.0.1/x", opts(allow_internal: false))

      assert {:error, {:unsafe_url, _}} = Fetch.fetch("ftp://example.test/x", opts())
      assert {:error, {:unsafe_url, _}} = Fetch.fetch("not a url", opts())
    end

    test "a body over max_bytes is refused; text/plain is kept; other types are not text" do
      stub(&text(&1, "", 404), fn conn ->
        case conn.request_path do
          "/big" ->
            html(conn, String.duplicate("a", 2_000))

          "/plain" ->
            text(conn, "  just text \n")

          _ ->
            conn
            |> Plug.Conn.put_resp_content_type("image/png")
            |> Plug.Conn.send_resp(200, "png")
        end
      end)

      assert {:error, {:too_large, 1_000}} =
               Fetch.fetch("https://t.test/big", opts(max_bytes: 1_000))

      assert {:ok, %{text: "just text", content_type: "text/plain"}} =
               Fetch.fetch("https://t.test/plain", opts())

      assert {:error, {:unsupported_content_type, "image/png"}} =
               Fetch.fetch("https://t.test/img", opts())
    end

    test "keep_html: true keeps the page" do
      stub(&text(&1, "", 404), &html(&1, "<p>x</p>"))
      assert {:ok, %{html: "<p>x</p>"}} = Fetch.fetch("https://k.test/", opts(keep_html: true))
    end
  end

  describe "Robots" do
    test "the longest matching rule wins, Allow on a tie; wildcards and $" do
      rules =
        Robots.parse(
          """
          # comment
          User-agent: *
          Disallow: /shop
          Allow: /shop/public
          Disallow: /*.pdf$
          Disallow:
          """,
          "PhoenixKitAI"
        )

      refute Robots.allowed?(rules, "/shop/cart")
      assert Robots.allowed?(rules, "/shop/public/item")
      refute Robots.allowed?(rules, "/files/a.pdf")
      assert Robots.allowed?(rules, "/files/a.pdf?x=1")
      assert Robots.allowed?(rules, "/")
    end

    test "our own group wins over *, and groups naming us are merged" do
      rules =
        Robots.parse(
          """
          User-agent: *
          Disallow: /

          User-agent: OtherBot
          User-agent: phoenixkitai
          Disallow: /admin

          User-agent: PhoenixKitAI
          Crawl-delay: 2
          """,
          "PhoenixKitAI"
        )

      assert Robots.allowed?(rules, "/halls")
      refute Robots.allowed?(rules, "/admin/x")
      assert rules.crawl_delay == 2.0
    end
  end

  describe "fetch/2: robots.txt reading, encodings, attempts" do
    defp routes(table) do
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test, {:hit, conn.request_path, Plug.Conn.get_req_header(conn, "user-agent")})
        Map.get(table, conn.request_path, &text(&1, "", 404)).(conn)
      end)
    end

    defp moved(conn, to), do: conn |> Plug.Conn.put_resp_header("location", to) |> text("", 302)

    test "robots.txt behind a chain of redirects is read once, not checked against itself" do
      routes(%{
        "/robots.txt" => &moved(&1, "/rules"),
        "/rules" => &moved(&1, "/rules-v2"),
        "/rules-v2" => &text(&1, "User-agent: *\nDisallow: /private\n"),
        "/open" => &html(&1, "<p>open</p>")
      })

      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("https://chain.test/private", opts())

      assert {:ok, %{text: "open"}} = Fetch.fetch("https://chain.test/open", opts())
      assert Enum.count(collect_hits(), &(&1 == "/robots.txt")) == 1
    end

    test "a robots.txt over 512 000 bytes: its first 512 000 bytes count" do
      big = "User-agent: *\nDisallow: /private\n" <> String.duplicate("# padding\n", 60_000)

      routes(%{"/robots.txt" => &text(&1, big), "/open" => &html(&1, "<p>open</p>")})

      assert {:ok, %{text: "open"}} = Fetch.fetch("https://big.test/open", opts())

      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("https://big.test/private", opts())
    end

    test "a cut robots.txt loses its cut line, not the rule's meaning" do
      head = "User-agent: *\nDisallow: /private\n"
      rule = "Allow: /private/public\n"
      # Byte 512 000 falls inside the Allow line, just after `/private`.
      pad = 512_000 - byte_size(head) - byte_size("Allow: /private")
      padding = String.duplicate("#", pad - 1) <> "\n"
      body = head <> padding <> rule <> "Disallow: /tail\n"

      routes(%{"/robots.txt" => &text(&1, body), "/private" => &html(&1, "<p>p</p>")})

      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("https://cut.test/private", opts())
    end

    test "a robots.txt of exactly 512 000 bytes is read whole" do
      head = "User-agent: *\n"
      last = "Disallow: /x #"
      body = head <> last <> String.duplicate("a", 512_000 - byte_size(head) - byte_size(last))
      assert byte_size(body) == 512_000

      routes(%{"/robots.txt" => &text(&1, body), "/x" => &html(&1, "<p>x</p>")})
      assert {:error, {:disallowed_by_robots, _}} = Fetch.fetch("https://exact.test/x", opts())
    end

    test "the robots cache is per product token; an unreadable file per call's policy" do
      routes(%{
        "/robots.txt" => &text(&1, "User-agent: BotA\nDisallow: /\n"),
        "/page" => &html(&1, "<p>page</p>")
      })

      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("https://agents.test/page", opts(user_agent: "BotA/1.0"))

      assert {:ok, _} = Fetch.fetch("https://agents.test/page", opts(user_agent: "BotB/1.0"))

      routes(%{"/robots.txt" => &text(&1, "down", 503), "/page" => &html(&1, "<p>page</p>")})

      assert {:error, {:disallowed_by_robots, _}} = Fetch.fetch("https://down2.test/page", opts())

      # Cached as unreadable, not as the first caller's verdict.
      assert {:ok, _} =
               Fetch.fetch("https://down2.test/page", opts(robots_unreachable: :allow))
    end

    test "an IPv6 literal keeps its brackets in the robots.txt URL" do
      test = self()

      routes(%{
        "/robots.txt" => fn conn ->
          send(test, {:robots_at, conn.host, conn.port})
          text(conn, "User-agent: *\nDisallow: /private\n")
        end,
        "/x" => &html(&1, "<p>x</p>")
      })

      assert {:ok, %{text: "x"}} = Fetch.fetch("http://[::1]:8080/x", opts())
      assert_received {:robots_at, host, 8080} when host in ["::1", "[::1]"]

      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("http://[::1]:8080/private", opts())
    end

    test "a name that does not resolve is refused like an internal one" do
      assert {:error, {:unsafe_url, _}} =
               Fetch.fetch("https://no-such-host.invalid/x", opts(allow_internal: false))
    end

    test "a body sent compressed although none was asked for is refused" do
      routes(%{
        "/gz" => fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> html(:zlib.gzip("<p>zipped</p>"))
        end
      })

      assert {:error, {:unsupported_content_encoding, "gzip"}} =
               Fetch.fetch("https://gz.test/gz", opts(robots: false))

      routes(%{
        "/two" => fn conn ->
          conn
          |> Plug.Conn.prepend_resp_headers([
            {"content-encoding", "identity"},
            {"content-encoding", "gzip"}
          ])
          |> html(:zlib.gzip("<p>zipped</p>"))
        end
      })

      assert {:error, {:unsupported_content_encoding, "gzip"}} =
               Fetch.fetch("https://gz.test/two", opts(robots: false))
    end

    test "attempts counts every request for the page, redirects included" do
      counter = :counters.new(1, [])

      routes(%{
        "/start" => fn conn ->
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) == 1,
            do: text(conn, "busy", 503),
            else: moved(conn, "/end")
        end,
        "/end" => &html(&1, "<p>end</p>")
      })

      assert {:ok, %{text: "end", attempts: 3}} =
               Fetch.fetch("https://count.test/start", opts(robots: false))
    end
  end

  describe "the pinned connection (no Req stub)" do
    # A one-shot HTTP server on 127.0.0.1: answers each connection with
    # `reply.(request)` (nil: never answers) and sends the request to the test.
    defp serve(reply) do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listen)
      test = self()

      server = spawn_link(fn -> accept_loop(listen, reply, test) end)

      on_exit(fn -> Process.exit(server, :kill) end)
      port
    end

    defp accept_loop(listen, reply, test) do
      with {:ok, socket} <- :gen_tcp.accept(listen, 5_000) do
        answer(socket, reply, test)
        accept_loop(listen, reply, test)
      end
    end

    defp answer(socket, reply, test) do
      request = read_request(socket, "")
      send(test, {:request, request})

      case reply.(request) do
        nil -> Process.sleep(1_000)
        response -> :gen_tcp.send(socket, response)
      end

      :gen_tcp.close(socket)
    end

    defp read_request(socket, acc) do
      if String.contains?(acc, "\r\n\r\n") do
        acc
      else
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} -> read_request(socket, acc <> data)
          {:error, _} -> acc
        end
      end
    end

    defp http(status, body, type \\ "text/html") do
      "HTTP/1.1 #{status} X\r\ncontent-type: #{type}\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
        body
    end

    defp pinned(extra \\ []),
      do:
        Keyword.merge(
          [allow_internal: true, robots: false, rate_limit_ms: 0, base_delay_ms: 0],
          extra
        )

    test "connects to the address it resolved, with the name as Host" do
      port = serve(fn _ -> http(200, "<p>pinned</p>") end)

      assert {:ok, %{text: "pinned", status: 200}} =
               Fetch.fetch("http://localhost:#{port}/page", pinned())

      assert_received {:request, request}
      assert request =~ "GET /page HTTP/1.1"
      assert request =~ ~r/\r\nhost: localhost(:#{port})?\r\n/i
    end

    test "an IPv6 literal goes to Host in brackets; deadline_at: nil falls back to deadline:" do
      {:ok, listen} =
        :gen_tcp.listen(0, [
          :binary,
          :inet6,
          active: false,
          reuseaddr: true,
          ip: {0, 0, 0, 0, 0, 0, 0, 1}
        ])

      {:ok, port} = :inet.port(listen)
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        send(test, {:request, read_request(socket, "")})
        :gen_tcp.send(socket, http(200, "<p>six</p>"))
        :gen_tcp.close(socket)
      end)

      assert {:ok, %{text: "six"}} =
               Fetch.fetch("http://[::1]:#{port}/", pinned(deadline_at: nil))

      assert_received {:request, request}
      assert request =~ ~r/\r\nhost: \[::1\]:#{port}\r\n/i
    end

    test "a Req option plug: nil does not route around the pinned connection" do
      port = serve(fn _ -> http(200, "<p>pinned anyway</p>") end)

      assert {:ok, %{text: "pinned anyway"}} =
               Fetch.fetch("http://127.0.0.1:#{port}/", pinned(req_options: [plug: nil]))
    end

    test "an interim :done before the final status is not the end of the response" do
      state = %{status: nil, headers: [], body: [], bytes: 0, done?: false}
      ref = make_ref()

      assert {:cont, %{status: 200}} =
               Pinned.handle(
                 [{:status, ref, 103}, {:headers, ref, []}, {:done, ref}, {:status, ref, 200}],
                 ref,
                 state,
                 max_bytes: 10
               )
    end

    test "resolution refuses an internal address unless allowed" do
      assert {:refused, :blocked_host} = Pinned.resolve("localhost", false)
      assert {:refused, :blocked_host} = Pinned.resolve("127.0.0.1", false)
      assert {:ok, {127, 0, 0, 1}} = Pinned.resolve("127.0.0.1", true)
    end

    test "the body is bounded while it streams" do
      port = serve(fn _ -> http(200, String.duplicate("x", 10_000), "text/plain") end)

      assert {:error, {:too_large, 1_000}} =
               Fetch.fetch("http://127.0.0.1:#{port}/big", pinned(max_bytes: 1_000))
    end

    test "a deadline during robots.txt is not cached as an unreadable file" do
      calls = :counters.new(1, [])

      port =
        serve(fn request ->
          :counters.add(calls, 1, 1)

          cond do
            :counters.get(calls, 1) == 1 -> nil
            request =~ "GET /robots.txt" -> http(200, "User-agent: *\nDisallow:\n", "text/plain")
            true -> http(200, "<p>ok</p>")
          end
        end)

      url = "http://127.0.0.1:#{port}/a"
      assert {:error, :deadline} = Fetch.fetch(url, pinned(robots: true, deadline: 300))
      # Cached as unreadable, the default policy would now refuse it.
      assert {:ok, %{text: "ok"}} = Fetch.fetch(url, pinned(robots: true))
    end

    test "deadline: a server that never answers ends the call by then" do
      port = serve(fn _ -> nil end)

      {microseconds, result} =
        :timer.tc(fn ->
          Fetch.fetch("http://127.0.0.1:#{port}/slow", pinned(deadline: 300, max_attempts: 5))
        end)

      assert result == {:error, :deadline}
      assert microseconds < 3_000_000
    end
  end

  describe "deadline: and the defaults" do
    test "a wait for the host's next slot past the deadline is {:error, :deadline}" do
      stub(&text(&1, "", 404), &html(&1, "<p>ok</p>"))

      assert {:ok, _} = Fetch.fetch("https://pace.test/a", opts(rate_limit_ms: 5_000))

      {microseconds, result} =
        :timer.tc(fn ->
          Fetch.fetch("https://pace.test/b", opts(rate_limit_ms: 5_000, deadline: 500))
        end)

      assert result == {:error, :deadline}
      assert microseconds < 1_000_000
    end

    test "an expired deadline ends the call before host resolution" do
      opts = opts(allow_internal: false, deadline_at: System.monotonic_time(:millisecond) - 1)
      assert {:error, :deadline} = Fetch.fetch("https://localhost/page", opts)
    end

    test "max_bytes defaults to 2 MB and deadline to 60 s" do
      assert Fetch.options([])[:max_bytes] == 2_000_000
      assert Fetch.options([])[:deadline] == 60_000
    end
  end

  describe "HostState" do
    test "a reservation past its deadline leaves the next slot available" do
      assert HostState.reserve("queue.test", 60_000) == 0
      deadline = System.monotonic_time(:millisecond) + 100
      assert HostState.reserve("queue.test", 60_000, deadline) == :deadline
      assert HostState.reserve("queue.test", 0) <= 60_000
    end

    test "prune/0 deletes expired rules and past slots, keeps the live ones" do
      HostState.put_robots({"https://old.test", "x"}, Robots.allow_all(), 0)
      HostState.put_robots({"https://live.test", "x"}, Robots.allow_all(), 60_000)
      assert HostState.reserve("old.test", 0) == 0
      assert HostState.reserve("busy.test", 60_000) == 0

      assert HostState.prune() == 2
      assert HostState.robots({"https://live.test", "x"}) == Robots.allow_all()
      # busy.test's next slot is still a minute away.
      assert HostState.reserve("busy.test", 0) > 0
    end
  end

  describe "Robots per RFC 9309" do
    test "a group applies only when its user-agent is our product token" do
      body = """
      User-agent: Kit
      Disallow: /

      User-agent: *
      Disallow: /private
      """

      # `Kit` is part of `PhoenixKitAI`, not its token.
      rules = Robots.parse(body, "PhoenixKitAI")
      assert Robots.allowed?(rules, "/halls")
      refute Robots.allowed?(rules, "/private")

      # A user-agent line's value is read as a token: `PhoenixKitAI/1.0` names us.
      versioned =
        Robots.parse("User-agent: PhoenixKitAI/1.0 (+x)\nDisallow: /a\n", "PhoenixKitAI")

      refute Robots.allowed?(versioned, "/a")
    end

    test "a Crawl-delay between User-agent lines does not split their group" do
      rules =
        Robots.parse(
          "User-agent: Other\nCrawl-delay: 1\nUser-agent: PhoenixKitAI\nDisallow: /private\n",
          "PhoenixKitAI"
        )

      refute Robots.allowed?(rules, "/private")

      assert Robots.parse(
               "User-agent: Other\nCrawl-delay: 1\nUser-agent: X\nDisallow: /p\n",
               "Other"
             )
             |> Robots.allowed?("/p") == false
    end

    test "lines other than the group's own (Sitemap) neither end a group nor count" do
      rules =
        Robots.parse(
          """
          User-agent: PhoenixKitAI
          Sitemap: https://example.test/sitemap.xml
          User-agent: OtherBot
          Disallow: /private
          """,
          "PhoenixKitAI"
        )

      refute Robots.allowed?(rules, "/private")
    end

    test "paths and rules compare percent-encoded; the longest rule in octets wins" do
      rules = Robots.parse("User-agent: *\nDisallow: /private\nDisallow: /café\n", "PhoenixKitAI")
      refute Robots.allowed?(rules, "/%70rivate")
      refute Robots.allowed?(rules, "/caf%C3%A9")
      refute Robots.allowed?(rules, "/caf%c3%a9/menu")
      assert Robots.allowed?(rules, "/cafe")

      # `/é` is three octets encoded, longer than `/*`.
      octets = Robots.parse("User-agent: *\nDisallow: /é\nAllow: /*\n", "PhoenixKitAI")
      refute Robots.allowed?(octets, "/%C3%A9")
    end

    test "/robots.txt is always allowed; a hostile wildcard rule matches in time" do
      assert Robots.allowed?(Robots.deny_all(), "/robots.txt")

      pattern = "/" <> String.duplicate("*a", 30) <> "*b"
      rules = Robots.parse("User-agent: *\nDisallow: #{pattern}\n", "PhoenixKitAI")
      path = "/" <> String.duplicate("a", 3_000)

      {microseconds, verdicts} =
        :timer.tc(fn -> {Robots.allowed?(rules, path), Robots.allowed?(rules, path <> "b")} end)

      assert verdicts == {true, false}
      assert microseconds < 2_000_000
    end
  end

  describe "Extract" do
    test "without main content marks, link rows and boilerplate classes are dropped" do
      html = """
      <body>
        <div id="menu"><a href="/1">One</a> <a href="/2">Two</a></div>
        <div class="article-body">
          <p>The text of the article, long enough to be the content of the page by any measure.</p>
          <p><a href="/a">Home</a> | <a href="/b">About</a> | <a href="/c">Contact</a></p>
          <p>Read <a href="/more">more about halls</a> in the guide that explains everything there is to know.</p>
        </div>
      </body>
      """

      %{text: text, main_content?: false} = Extract.extract(html)
      assert text =~ "The text of the article"
      assert text =~ "Read more about halls in the guide"
      refute text =~ "One"
      refute text =~ "Contact"
    end

    test "a hostile page is read in linear time (no regex retried from every opening tag)" do
      # Most of these took tens of seconds at these sizes with lazy
      # `<x>.*?</x>` regexes and a whole-tag regex; each is milliseconds now.
      hostile = [
        "<p>kept</p>" <> String.duplicate("<script>x", 20_000),
        "<p>kept</p>" <> String.duplicate("<!-->", 40_000),
        String.duplicate("<head>", 20_000) <> "<p>kept</p>",
        String.duplicate("<title>", 20_000) <> "<p>kept</p>",
        "<p>kept</p><a" <> String.duplicate(" ", 200_000) <> "!>",
        "<p>kept</p><a " <> String.duplicate("a", 200_000) <> "=\">",
        # Openers with no `>` at all, and one `>` after all of them.
        # 5 MiB with no `>` anywhere: minutes before the stray-`<` pass.
        "kept " <> String.duplicate("<script ", 655_360),
        "<p>kept</p>" <> String.duplicate("<html ", 100_000) <> ">"
      ]

      for html <- hostile do
        {microseconds, %{text: text}} = :timer.tc(fn -> Extract.extract(html) end)
        assert text =~ "kept"
        # Each took from 40 s to minutes before; seconds now, even on a
        # loaded box.
        assert microseconds < 20_000_000, "took #{div(microseconds, 1000)} ms"
      end
    end

    test "a < inside an attribute or in text is not taken for a stray one" do
      html = ~s(<body><div class="nav x<y">Menu row</div><p>a < b</p><p>Content kept</p></body>)
      %{text: text} = Extract.extract(html)
      refute text =~ "Menu"
      refute text =~ "nav"
      assert text =~ "Content kept"
    end

    test "comments, CDATA and raw-text elements are dropped, whatever their case" do
      html = """
      <body><!-- <p>comment</p> --><p>one</p><SCRIPT type="x">two</Script >
      <![CDATA[ three ]]><p>four</p><style>five</style><p>six</p><textarea>seven
      """

      assert Extract.extract(html).text == "one\n\nfour\n\nsix"
      assert Extract.extract("<head><title>T &amp; U</title></head><p>x</p>").title == "T & U"
    end

    test "main content marked by role=\"main\" ends at its own closing tag" do
      html = """
      <body>
        <div role="main"><div><p>The main text, long enough to be most of the page by far.</p></div></div>
        <p>Outside the main content.</p>
      </body>
      """

      assert %{text: text, main_content?: true} = Extract.extract(html)
      assert text =~ "The main text"
      refute text =~ "Outside"

      # An element left open inside it ends with it, as in a browser…
      unclosed =
        ~s(<body><div role="main"><article><p>Inside the article, the long main text.</p></div><p>Outside</p></body>)

      refute Extract.extract(unclosed).text =~ "Outside"

      # …while a same-name element nested in an open one only counts down.
      nested =
        ~s(<body><div role="main"><article><div>The first part of the text</div><p>The rest of the main text</p></article></div><p>Out</p></body>)

      # A closing tag closes what is open inside it too.
      misnested =
        ~s(<body><div role="main"><article><div>The inside, the main text of it all.</article></div><p>Outside</p></body>)

      refute Extract.extract(misnested).text =~ "Outside"

      assert %{text: text} = Extract.extract(nested)
      assert text =~ "The rest of the main text"
      refute text =~ "Out\n" or String.ends_with?(text, "Out")
    end

    test "entities, Latin-1 bytes and unclosed scripts" do
      assert Extract.decode_entities("&lt;b&gt; &#x41;&#66; &unknown; &#0;") ==
               "<b> AB &unknown; &#0;"

      %{text: text} = Extract.extract("<p>caf\xE9</p><script>never closed")
      assert text == "café"
    end
  end

  describe "review fixes: robots matching" do
    test "a hostile robots.txt is matched in linear time per rule" do
      pairs = String.duplicate("*a", 2_000)

      robots =
        "User-agent: *\n" <>
          Enum.map_join(1..60, "", fn _ -> "Disallow: /#{pairs}*b\n" end) <>
          Enum.map_join(1..60, "", fn _ -> "Disallow: /#{pairs}$\n" end)

      rules = Robots.parse(robots, "PhoenixKitAI")
      assert length(rules.rules) == 120
      path = "/" <> String.duplicate("a", 8_000)

      {microseconds, verdicts} =
        :timer.tc(fn ->
          {Robots.allowed?(rules, path), Robots.allowed?(rules, path <> "b"),
           Robots.allowed?(rules, "/" <> String.duplicate("a", 1_999))}
        end)

      # All a's: the `$` rules match (the path ends in an `a`); with a `b`
      # the `*b` rules do; 1 999 a's are too few for 2 000 pieces.
      assert verdicts == {false, false, true}
      assert microseconds < 500_000
    end

    test "matching decides what trying every place of every * decides" do
      :rand.seed(:exsss, {9, 3, 09})

      for _ <- 1..3_000 do
        pattern = "/" <> random_string(~w(a b *), 6) <> Enum.random(["", "$"])
        path = "/" <> random_string(~w(a b), 10)

        reference =
          pattern
          |> String.replace_suffix("$", "")
          |> String.graphemes()
          |> Enum.map_join(fn
            "*" -> ".*"
            char -> Regex.escape(char)
          end)
          |> then(&("\\A" <> &1 <> if(String.ends_with?(pattern, "$"), do: "\\z", else: "")))
          |> Regex.compile!()

        rules = Robots.parse("User-agent: *\nDisallow: #{pattern}\n", "PhoenixKitAI")

        assert Robots.allowed?(rules, path) == not Regex.match?(reference, path),
               "#{pattern} against #{path}"
      end
    end

    test "the longest rule still wins, Allow on a tie, with wildcards on both sides" do
      rules =
        Robots.parse(
          "User-agent: *\nDisallow: /*.pdf$\nAllow: /pub/*\nDisallow: /pub/*.pdf$\nAllow: /pub/*free.pdf$\n",
          "PhoenixKitAI"
        )

      refute Robots.allowed?(rules, "/doc.pdf")
      assert Robots.allowed?(rules, "/pub/doc.html")
      refute Robots.allowed?(rules, "/pub/doc.pdf")
      assert Robots.allowed?(rules, "/pub/x-free.pdf")

      tie = Robots.parse("User-agent: *\nDisallow: /a*c\nAllow: /a*c\n", "PhoenixKitAI")
      assert Robots.allowed?(tie, "/abc")
    end
  end

  describe "review fixes: extraction" do
    test "a void element never starts a drop: <br class=\"nav\"> is a line break" do
      %{text: text} = Extract.extract(~s(<p>Intro<br class="nav">rest of the page</p>))
      assert text == "Intro\n\nrest of the page"
    end

    test "a dropped element without its end tag ends where a browser ends it" do
      %{text: text} =
        Extract.extract(
          ~s(<body><p class="comment-count">3 comments<p>Main text of the article.<p>More text.</body>)
        )

      assert text == "Main text of the article.\n\nMore text."

      %{text: text} =
        Extract.extract(
          ~s(<body><ul><li class="share">Share<li>Other</ul><p>Main text of the article.</p></body>)
        )

      assert text == "- Other\n\nMain text of the article."

      # Closed by its parent's end tag.
      %{text: text} =
        Extract.extract(
          ~s(<body><div><ul><li class="share">Share</ul><p>Main text of the article.</p></div></body>)
        )

      assert text == "Main text of the article."

      # A nested list inside the dropped item is part of it.
      %{text: text} =
        Extract.extract(
          ~s(<body><ul><li class="share"><ul><li>Facebook<li>X</ul></li><li>Kept item</li></ul></body>)
        )

      assert text == "- Kept item"

      # A <div> after a dropped <p> ends it; an element with a required end
      # tag still ends only at its own.
      %{text: text} =
        Extract.extract(
          ~s(<body><p class="share">Share<div>Main text.</div><div class="nav">Menu</span> still menu</div><p>After.</p></body>)
        )

      assert text == "Main text.\n\nAfter."
    end

    test "a heading that is a link is the title, not a row of links" do
      %{text: text} =
        Extract.extract(
          ~s(<article><h1><a href="/p">The title of the post</a></h1><p>The body of the post, long enough to count.</p></article>)
        )

      assert text == "# The title of the post\n\nThe body of the post, long enough to count."
    end

    test "&#X41; is decoded like &#x41;" do
      assert Extract.decode_entities("&#X41;&#x42;&#X1F600;") == "AB😀"
    end
  end

  describe "review fixes: URLs, lookups and the connection" do
    test "a host that is not UTF-8 is refused, also behind a redirect" do
      assert {:error, {:unsafe_url, _}} =
               Fetch.fetch("http://\xff/x", opts(allow_internal: false))

      assert {:error, {:unsafe_url, _}} = Fetch.fetch("http://\xff/x", opts())

      stub(&text(&1, "", 404), fn conn ->
        conn |> Plug.Conn.put_resp_header("location", "http://\xff/x") |> text("", 302)
      end)

      assert {:error, {:unsafe_url, _}} = Fetch.fetch("https://bad-hop.test/start", opts())
    end

    test "a public hop redirecting inside is refused, for the page and for robots.txt" do
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test, {:hit, conn.host, conn.request_path})

        case {conn.host, conn.request_path} do
          {"93.184.216.34", "/robots.txt"} -> text(conn, "", 404)
          {"93.184.216.34", "/start"} -> moved_to(conn, "http://127.0.0.1/admin")
          {"93.184.216.35", "/robots.txt"} -> moved_to(conn, "http://10.0.0.1/robots.txt")
          {"93.184.216.35", _} -> html(conn, "<p>page</p>")
          _ -> html(conn, "<p>internal</p>")
        end
      end)

      strict = opts(allow_internal: false)

      assert {:error, {:unsafe_url, "http://127.0.0.1/admin"}} =
               Fetch.fetch("https://93.184.216.34/start", strict)

      # A robots.txt that sends us inside is not read there: it is
      # unreadable, which disallows (RFC 9309 §2.3.1.3) — the page is not
      # requested and nothing internal is.
      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("https://93.184.216.35/page", strict)

      HostState.clear()

      assert {:ok, %{text: "page"}} =
               Fetch.fetch(
                 "https://93.184.216.35/page",
                 opts(allow_internal: false, robots_unreachable: :allow)
               )

      hosts = collect_host_hits()
      refute Enum.any?(hosts, fn {host, _path} -> host in ["127.0.0.1", "10.0.0.1"] end)
      refute {"93.184.216.35", "/page"} in Enum.take(hosts, 3)
    end

    test "a host lookup runs unlinked and a timeout is a lookup failure, not a refusal" do
      assert {:refused, :nxdomain} = Pinned.lookup("no-such-host.invalid", 5_000)
      assert {:refused, :nxdomain} = Pinned.lookup("\xff", 5_000)
      assert {:ok, [{127, 0, 0, 1}]} = Pinned.lookup("127.0.0.1", 5_000)
      assert {:error, :timeout} = Pinned.lookup("a-name-not-answered-at-once.test", 0)
      assert {:error, :timeout} = Pinned.resolve("a-name-not-answered-at-once.test", false, 0)
      assert {:refused, :nxdomain} = Pinned.resolve("no-such-host.invalid", false)
    end

    test "a raise while sending the request closes the connection" do
      port = serve(fn _ -> http(200, "<p>never</p>") end)

      assert {:error, %{__exception__: true}} =
               Pinned.get(
                 "http://127.0.0.1:#{port}/",
                 [{"x-number", 42}],
                 allow_internal: true,
                 timeout: 5_000
               )

      # Closed at once (an open socket would leave the server reading).
      assert_receive {:request, ""}, 2_000
    end

    test "a header Mint refuses to send is not retried" do
      calls = :counters.new(1, [])

      port =
        serve(fn _ ->
          :counters.add(calls, 1, 1)
          http(200, "<p>never</p>")
        end)

      assert {:error, {:fetch_failed, Mint.HTTPError}} =
               Fetch.fetch(
                 "http://127.0.0.1:#{port}/",
                 pinned(headers: [{"x-bad", "a\r\nb"}], max_attempts: 3)
               )

      assert_receive {:request, _}, 2_000
      refute_receive {:request, _}, 200
    end
  end

  describe "review fixes: options, Retry-After and host keys" do
    test "a numeric or boolean option of the wrong kind is its default, with a warning" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          options =
            Fetch.options(
              max_bytes: nil,
              max_attempts: nil,
              rate_limit_ms: nil,
              robots_ttl: nil,
              max_redirects: nil,
              deadline: -1,
              timeout: 0,
              base_delay_ms: 1.5,
              robots: "no",
              allow_internal: nil,
              robots_unreachable: :maybe,
              headers: %{"x" => "y"},
              user_agent: nil
            )

          assert options[:max_bytes] == 2_000_000
          assert options[:max_attempts] == 3
          assert options[:rate_limit_ms] == 1_000
          assert options[:robots_ttl] == 3_600
          assert options[:max_redirects] == 5
          assert options[:deadline] == 60_000
          assert options[:timeout] == 15_000
          assert options[:base_delay_ms] == 500
          assert options[:robots] == true
          assert options[:allow_internal] == false
          assert options[:robots_unreachable] == :deny
          assert options[:headers] == []
          assert options[:user_agent] =~ "PhoenixKitAI/"
        end)

      assert log =~ "option max_bytes"
      assert log =~ "option rate_limit_ms"
      assert log =~ "option headers"
      refute log =~ ~s("x")

      assert Fetch.options(max_redirects: 0, rate_limit_ms: 0)[:max_redirects] == 0

      stub(&text(&1, "", 404), &html(&1, "<p>fine</p>"))

      assert {:ok, %{text: "fine"}} =
               Fetch.fetch(
                 "https://nil-options.test/",
                 opts(rate_limit_ms: nil, robots_ttl: nil, max_redirects: nil, max_bytes: nil)
               )
    end

    test "a Retry-After past max_delay_ms is not waited for, and holds the host" do
      counter = :counters.new(1, [])

      stub(&text(&1, "", 404), fn conn ->
        :counters.add(counter, 1, 1)
        conn |> Plug.Conn.put_resp_header("retry-after", "120") |> text("slow down", 429)
      end)

      {microseconds, result} =
        :timer.tc(fn -> Fetch.fetch("https://busy.test/p", opts(robots: false)) end)

      assert result == {:error, {:http_status, 429}}
      assert :counters.get(counter, 1) == 1
      assert microseconds < 1_000_000

      # The host's next slot is two minutes away: a later call ends at its
      # deadline without asking.
      assert {:error, :deadline} =
               Fetch.fetch("https://busy.test/q", opts(robots: false, deadline: 300))

      assert :counters.get(counter, 1) == 1
    end

    test "a Retry-After past the call's deadline ends the call with the answer" do
      stub(&text(&1, "", 404), fn conn ->
        conn |> Plug.Conn.put_resp_header("retry-after", "2") |> text("down", 503)
      end)

      {microseconds, result} =
        :timer.tc(fn ->
          Fetch.fetch("https://short.test/p", opts(robots: false, deadline: 1_000))
        end)

      assert result == {:error, {:http_status, 503}}
      assert microseconds < 900_000
    end

    test "one host however it is written: case and a trailing dot share pace and robots.txt" do
      stub(&text(&1, "User-agent: *\nDisallow: /private\n"), &html(&1, "<p>x</p>"))

      assert {:ok, _} = Fetch.fetch("https://Case.Test./a", opts())

      assert {:error, {:disallowed_by_robots, _}} =
               Fetch.fetch("https://case.test/private", opts())

      assert Enum.count(collect_hits(), &(&1 == "/robots.txt")) == 1

      assert {:ok, _} =
               Fetch.fetch("https://Pace.Test./a", opts(robots: false, rate_limit_ms: 5_000))

      assert {:error, :deadline} =
               Fetch.fetch(
                 "https://pace.test/b",
                 opts(robots: false, rate_limit_ms: 5_000, deadline: 300)
               )
    end
  end

  describe "review fixes: error texts" do
    test "Fetch's errors read as a page's and never render the URL" do
      url = "https://user:pass@example.test/p?token=secret"

      for reason <- [
            {:unsafe_url, url},
            {:disallowed_by_robots, url},
            {:redirect_without_location, url},
            {:fetch_failed, :econnrefused},
            {:fetch_failed, Mint.HTTPError},
            :too_many_redirects,
            :deadline,
            {:http_status, 429},
            {:too_large, 2_000_000},
            {:unsupported_content_type, "image/png"},
            {:unsupported_content_encoding, "gzip"},
            {:invalid_run_since, "yesterday"}
          ] do
        message = PhoenixKitAI.Errors.message(reason)
        refute message =~ "Unexpected error", inspect(reason)
        refute message =~ "secret"
        refute message =~ "pass"
        refute message =~ "image", inspect(reason)
      end

      assert PhoenixKitAI.Errors.message({:http_status, 429}) =~ "429"

      assert PhoenixKitAI.Errors.message({:invalid_run_since, :x}) ==
               "The run's start time (run_since:) must be a DateTime"

      # The image download keeps its wording.
      assert PhoenixKitAI.Errors.message({:fetch_failed, :too_many_redirects}) ==
               "The image could not be downloaded"
    end
  end

  defp random_string(alphabet, max_length),
    do: Enum.map_join(1..Enum.random(0..max_length)//1, fn _ -> Enum.random(alphabet) end)

  defp moved_to(conn, location),
    do: conn |> Plug.Conn.put_resp_header("location", location) |> text("", 302)

  defp collect_host_hits(acc \\ []) do
    receive do
      {:hit, host, path} when is_binary(host) and is_binary(path) ->
        collect_host_hits([{host, path} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_hits(acc \\ []) do
    receive do
      {:hit, path, _ua} -> collect_hits([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
