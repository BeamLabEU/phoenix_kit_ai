# PR #67: Add a Content-Security-Policy lint test and docs — Mistral review

Merge `30880ed` (merged with the lint already tightened: the nonce allowance
matches core's `PhoenixKitWeb.CSP.nonce/1`, which current AGENTS.md
prescribes; the `PhoenixKitAI.Web.CSP` helper the first draft referenced does
not exist and is not referenced anymore).

## Findings

**NITPICK, recorded not fixed** — the inline-handler lint scans line by line,
so an attribute split across lines (e.g. `onclick=` at a line end) could evade
`@handler`. In practice `mix format` keeps HEEx attributes on one line, and a
lint is not expected to be a parser; noted here so the limitation is on
record.

## Checked

- Tag-opening scan blanks docs, HEEx comments and Elixir comments before
  matching, and skips quoted attribute values as a unit, so words inside them
  cannot authorize a tag (the test pins the evasion shapes).
- The nonce allowance accepts exactly `{PhoenixKitWeb.CSP.nonce(...)}` (or the
  unqualified `CSP.nonce(`) and refuses a nonce on a `<script>`; the
  in-`~H` test keeps `nonce={…}` out of plain strings.
- The handler regex covers the browser's event list with spaces around `=`
  and refuses `phx-click`/`only=`; `javascript:` URLs are caught in
  `href`/`src`/`action`/`formaction`.
- The bundle scan pairs every `createElement('style')` with a nearby
  `adoptStyle`, refuses string-built tags and `eval`/`new Function`, and pins
  the scanned bundles to `js_sources/0` and to the only JS the module ships.
