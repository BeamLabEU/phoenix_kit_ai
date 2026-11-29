# PR #68 — subject_key, a per-run ceiling, content hashes, translation pins, a pinned Fetch and a review envelope (V7)

**Author:** mdon · **Reviewer:** Claude (Opus 5.5) · **Date:** 2026-11-29 ·
**Verdict:** approve; findings fixed in the follow-up, a few recorded

Merged into `main` as 081d25e, after [Codex's review](CODEX_REVIEW.md) and its fixes. This review ran after
those fixes and does not repeat them.

The PR adds six pieces and migration V7:

- `subject_key:` and `unknown_user_as_subject`: visitors who are not users, attributed and capped.
- `run_budget:`: a job's own spending ceiling (`PhoenixKitAI.Runs`).
- `PhoenixKitAI.ContentHashes`: "has this page changed since the last crawl".
- Translation pins: each translation remembers the source it was made from.
- `PhoenixKitAI.Fetch`: robots.txt, pace and retries, a connection pinned to the checked address, and clean text.
- `PhoenixKitAI.Reviews` with AI → Reviews: an AI result waits for a person's confirm or reject, decided once.

The review was split four ways: Fetch; Reviews, hashes and pins; caps, ceilings and the migration; and PR #67.
Every finding was traced on the code path, and the hostile-input claims were measured with probe scripts.

## Checked and fine

- **Fetch SSRF.** Every connection goes through `Fetch.Pinned`: the first request, each redirect hop and
  robots.txt. It resolves the host itself and connects to an address `PublicAddress` accepted (loopback,
  link-local, CGNAT, mapped/compatible/NAT64/6to4/Teredo, ULA, multicast). Only a `Req.Test` `plug:` takes the
  Req path. TLS keeps `verify_peer` with SNI and hostname checks against the name, not the IP. No compression is
  asked for or decoded, so there is no gzip bomb, and `max_bytes` bounds the stream.
- **The deadline.** It covers DNS, connect and TLS, each receive, backoff, slot waits and redirects. The socket
  is closed on every return path.
- **Reviews decide once.** One conditional `UPDATE … WHERE status = 'pending'` runs with the handler in the same
  transaction. A raise, throw, exit or `{:error, _}` rolls it back. The broadcast and Activity come after the
  commit and carry the uuid, the kind and the subject, never the payload.
- **Reviews permissions.** `ai.review` is re-checked on every event, and `phoenix_kit_scope_changed/1` is there.
  No query runs in `mount/3`. All the msgids are translated.
- **V7.** Every statement is guarded and re-runnable. The prompt key is deduplicated for each state (both names
  present, only `fk_…`, or neither). The reviews key to the journal is `ON DELETE SET NULL` with a partial index,
  as `Retention.check_foreign_keys/1` requires. `expected_schema.ex` matches what the chain builds.
- **`subject_key` reaches every row and `Budget`.** That covers success, error, refusal and cache-hit rows, and
  async logging. It is normalised the same way for the row and the cap, so whitespace or an overlong key cannot
  dodge it. The spend query uses the partial index; its predicate matches.
- **ContentHashes upsert.** `changed_at` moves only on a different hash, by a database-side `CASE`, so also under
  a concurrent writer.

## Findings

### Fetch

#### BUG - MEDIUM — a hostile robots.txt burns CPU past any deadline (fixed)

`Robots` matched wildcards in pattern × path steps and rebuilt a list at every `*`. Measured: 120 rules of
`Disallow: /*a*a…` against a 2 000-octet path took 3.7 s, and against 8 000 octets 25.9 s. That was one
`allowed?/2` call, run on every fetch and every redirect hop, with both rules and path chosen by the site.

**Fix:** each rule is matched leftmost-first on its literal pieces with `:binary.match/3`, so the work is linear
per rule, with `$` as a suffix check. Tests:

- the hostile file finishes in under 500 ms;
- 3 000 random patterns agree with a regex reference;
- the longest match still wins, and Allow still wins a tie.

#### BUG - MEDIUM — Extract dropped the rest of the page (fixed)

A boilerplate drop (class or id naming nav, comment, share…) ended only at its element's own closing tag.

- `<br class="nav">` (br was exempt from the void skip) dropped everything after it.
- An optional end tag counted depth upwards forever. `<p class="comment-count">…<p>Main` and
  `<li class="share">…<li>…</ul><p>Main` each produced an empty page.

**Fix:**

- A void element never starts a drop.
- A dropped `p` / `li` / `dt` / `dd` / `tr` / `td` / `th` / `option` ends where a browser ends it: at a tag that
  implies its end, or at its parent's close. A `</ul>` also ends an unclosed `li`'s kind.

#### BUG - MEDIUM — a host of invalid UTF-8 raised (fixed)

`Fetch.fetch("http://\xff/x")`, or a redirect to such a host, raised `UnicodeConversionError` from
`HTTP.host_class/2`. With `allow_internal: true` the lookup ran in a linked `Task.async`, so a raise became an
exit signal to the caller.

**Fix:** such a host is `{:unsafe_url, _}`. The lookup runs unlinked with a timeout (`Pinned.lookup/2`).

#### IMPROVEMENT - MEDIUM — Fetch errors rendered the URL, and said "image" (fixed)

`{:disallowed_by_robots, url}`, `:deadline`, `{:http_status, n}` and the rest fell through to
`"Unexpected error: #{inspect(reason)}"`. That put a full URL in a user-facing string: its query string and
userinfo, and for a redirect hop a target the remote server chose.

**Fix:** each error has a page-neutral text that never shows the URL. `{:unsafe_url, _}`, which images and Fetch
share, reads "That URL cannot be fetched from here". `{:invalid_run_since, _}` was added at the same time.

#### IMPROVEMENT - MEDIUM — options were not validated (fixed)

- `max_bytes: nil` removed the body bound, since a number is less than any atom.
- `max_attempts: nil` retried until the deadline.
- `rate_limit_ms: nil` raised `FunctionClauseError`.
- `robots_ttl: nil` and `max_redirects: nil` raised `ArithmeticError`.

**Fix:** every option is validated in `Fetch.options/1`. A bad value falls back to its default, with a warning
that names the option, never its value.

#### IMPROVEMENT - MEDIUM — an over-long Retry-After was cut short and retried (fixed)

**Fix:** a wait longer than `max_delay_ms` or the remaining deadline is not retried, and the 429/503 is the
result. A named wait also holds the host's next slot on this node (`HostState.hold/2`, at most an hour), so the
crawler does not knock again meanwhile. Later calls to that host end in `:deadline`, which is documented.

#### IMPROVEMENT - MEDIUM — a heading that is a link was dropped as a row of links (fixed)

Headings are now exempt from `link_row?/1`, as `:pre` already was.

#### NITPICKs (fixed)

- The per-host pace and the robots cache are keyed on the host lower-cased, with no trailing dot.
- A DNS lookup that timed out read as `{:unsafe_url, _}` and was never retried. It is now a transport error and
  is retried. The URL check lets an unanswered lookup through, because the pinned connection resolves and checks
  the host again.
- A raise in `Mint.HTTP.request/5` (a bad header value) left the socket open. The connection is now closed, and a
  client error is not retried.
- `&#X41;` (upper-case `X`) was not decoded.
- Tests added: a public hop redirecting to `127.0.0.1`, which is refused, and a robots.txt redirecting inward,
  which counts as unreadable, so the page is disallowed. A misnamed `deadline_at: nil` test was renamed.

### Reviews, hashes, pins

#### IMPROVEMENT - MEDIUM — `decide/3` aborted a caller's surrounding transaction on a harmless answer (fixed)

Every failure, including `{:already_decided, _}` and `:not_found`, was `repo().rollback/1`. Ecto's nested
transactions are one transaction, so a host that wraps `Reviews.confirm/2` in its own `Repo.transaction` and
treats "already decided" as a skip lost all its other writes. The moduledoc said the opposite. The sandbox's
savepoints hid it from the tests.

**Fix:** an answer that wrote nothing is returned as the transaction's value and unwrapped. Only a failure after
the update (the payload edit, the handler) rolls back, and the moduledoc says so. A test runs both cases inside
`TestRepo.transaction`.

#### IMPROVEMENT - MEDIUM — `ContentHashes` hashed maps over `term_to_binary` (fixed)

OTP does not promise stable bytes for `term_to_binary/2` across releases, even `:deterministic`; atom encoding
changed in OTP 26. A map's material contains atoms for `nil`, nested maps and non-strings. After an OTP upgrade,
a crawler would have re-processed every source.

**Fix:** a length-prefixed, type-tagged encoding of the module's own covers strings, nil, booleans, numbers, atoms,
lists, tuples, maps, and structs by `String.Chars` or their fields. One hash literal is pinned by a test.

The module is unreleased, so no stored hash changes meaning. Translation pins hash `%{field => text}` through the
same function, so they are covered too.

#### IMPROVEMENT - MEDIUM — NUL characters raised on review insert (fixed)

PostgreSQL refuses NUL in text and jsonb, and an AI answer can carry one. **Fix:** `Review.create_changeset/1`
and the decision note drop NULs and replace invalid UTF-8, recursively through `payload` and `metadata`.

#### IMPROVEMENT - MEDIUM — pin lookups scanned the type's pins (fixed with an option)

`pins/3` matched `source_key LIKE 'uuid:%'`. Under a non-C collation the unique index answers only `namespace`,
so `stale_languages/4` read every pin of the resource type: 800k rows for 100k pages in 8 languages, per call.

**Fix:** a `languages:` option reads the exact keys. Without it the call keeps the prefix match, documented as
the scan it is.

A `text_pattern_ops` index would cover the no-option case too, but it means a schema change and regenerating the
module manifest with core's generator. That is left for when a caller needs "every language" in a loop.

#### IMPROVEMENT - MEDIUM — the Reviews page (fixed)

- Each `{:review_created | :review_decided, _}` broadcast ran three queries, so a batch of 5 000 created reviews
  meant 15 000 queries on every open page. Reloads are now gathered for 500 ms.
- Pending reviews were listed newest first, capped at 50 with no paging, so under a steady stream the oldest
  never showed. They are now listed oldest first (`Reviews.list(order: :oldest_first)`), with "Showing the oldest
  … of …" translated.

#### IMPROVEMENT - MEDIUM — review payloads are kept forever and seen by every `ai` holder (documented)

This is by design ("seeing the list stays on the base key"). But a payload can echo user text, sits under no
content gate and no period, and the same text in the journal needs `ai.view_usage`. AGENTS.md's personal-data
list now names it. Gating the preview, or a retention period for decided reviews, is the maintainer's call.

#### NITPICKs (fixed unless noted)

- `ContentHashes.record(…, now:)` raised on a `DateTime` without microseconds. It is now padded.
- An edited payload reached the handler with the caller's keys (atoms). It now arrives string-keyed, as stored.
- A pin language holding `:` collided with another scope's key. It is now `{:error, :invalid_lang}`.
- **Recorded:** there is no `delete_translation_pins/3`, so a host deleting a resource rebuilds the key format to
  remove its pins. The trigger is the first host that deletes translated resources.
- **Recorded:** "of two decisions racing" runs on the sandbox's one connection, so it exercises the conditional
  `UPDATE`, not lock contention. The code is still correct under READ COMMITTED.

### subject_key, run_budget, V7

#### BUG - MEDIUM — `run_budget:` raised into the caller when the journal failed (fixed)

`Budget` and `TaskLimits` rescue a failed read and catch `:exit`. `Runs.spent/2` did neither, so a pool timeout
made `ask/3` with `run_budget:` raise.

**Fix:** a failed read is logged with its class only, and the check lets the call through, as the caps do.
`ceiling/3` returns `{:error, :journal_unavailable}`.

#### IMPROVEMENT - MEDIUM — every ceiling check scanned the tag's whole history (fixed)

The run tag has no index. `vision_batch/3`'s own `batch-<uuid>` run cannot have older rows, yet each item scanned
the journal.

**Fix:** a batch's own run passes `run_since:` as the batch's start, and the docs recommend `run_since:`.

#### IMPROVEMENT - MEDIUM — V7 deploy order and its locks (documented)

`Request` now has `subject_key`, so new code on a V6 database loses every usage row and fails every journal
read. V7's index on the journal is a plain `CREATE INDEX` under a SHARE lock, and the prompt key's drop or rename
takes a brief `ACCESS EXCLUSIVE` lock. AGENTS.md now says to migrate first and measure. **The release's
CHANGELOG entry must say it too.**

#### IMPROVEMENT - MEDIUM — `subject_key` is likely personal data (documented)

The column goes only with the row, and a budget event's ref goes only with the event. AGENTS.md's personal-data
list names both and recommends an opaque or hashed id.

#### NITPICKs (fixed unless noted)

- `run_since:` inside a second missed that second's rows (`inserted_at` is second-precision). It is now truncated
  to its second, as is `costs/2`'s `since:`.
- A `run_since:` that is not a `DateTime` was ignored silently, so a reused tag was refused at once. It is now
  `{:error, {:invalid_run_since, :not_a_datetime}}`, with no row.
- `process_image(verify:)`'s check now inherits `run_budget:` / `run_since:`.
- `Budget`'s comment on lookups was wrong with `unknown_user_as_subject` on. It is corrected.
- A user's spend under a subject counts toward the subject's cap, but the user's calls are not held to it.
  AGENTS.md now states this.
- A misleading test title was renamed (the second call overshoots, the third is refused).

## Positive observations

- The pieces compose instead of overlapping:
  - `ContentHashes` keys on content, where the request cache keys on the request.
  - Pins reuse `ContentHashes`.
  - `run_budget:` reuses the refusal-row machinery.
  - `Reviews` keeps its handler in the decision's transaction.
- Fetch's pinned connection (Mint, no pool, the checked address) closes the DNS-rebinding gap that AGENTS.md
  records for the image fetcher. It is the right shape for that TODO too.
- The tests are extensive (900 lines for Fetch alone), and the Codex round already caught the cross-origin header
  leak.

## Summary

| Area | Assessment |
|---|---|
| Code quality | Good; small pure helpers, documented edges |
| Architecture | Fits; Fetch stays a fetcher, the host owns the crawl |
| Security | SSRF pinning sound; CPU and Unicode edges in Fetch fixed; no URL in user-facing errors now |
| Performance | Robots matcher made linear; Reviews page debounced; pin lookup has an exact-key path |
| Test coverage | Strong; extended for every fix |
| Migration safety | V7 guarded and re-runnable; deploy order now documented, needs the CHANGELOG line |
| Consistency | Error vocabulary and gettext complete |

**Verdict:** approve. The fixes are in the follow-up commits.
