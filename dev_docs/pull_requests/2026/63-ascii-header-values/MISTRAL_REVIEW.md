# PR #63: Percent-encode a non-ASCII X-Title / HTTP-Referer; Anthropic lifecycle[] — Mistral review

Merge `e90867b`. Small PR; reviewed in full against current main.

## Findings

None.

## Checked

- `maybe_add_header/3` (the percent-encoding path) gates only
  `HTTP-Referer`, `X-Title` and `X-Include-Usage`; `Authorization` is built
  directly and bypasses it, so a key can never be percent-encoded.
- The pure-ASCII branch keeps visible ASCII + spaces raw; any other byte
  sends the whole value through `URI.encode/2` with `%` itself encoded, so
  `URI.decode/1` round-trips (pinned by the PR's tests, Cyrillic included).
- The Anthropic `lifecycle[]` filter: one tuple per stage, duplicate keys
  survive `URI.encode_query/1`, and the 400 fallback re-asks without the
  filter; the tests assert the parsed query shape.
- Surrounding-whitespace trim and the whitespace-only value (no header)
  behave as documented.
