# PR #66: Read Anthropic's credit-balance 400 as money; keep provider request ids — Mistral review

Merge `9144f1a`. Reviewed against current main; the merge-round fixes were
re-verified present.

## Findings

No new defects. One gap this PR's area shares with #65 was found and fixed in
this sweep (see below).

## Checked

- **Note lifecycle.** The note is set only by the two HTTP doors
  (`Completion.post_once/4`, `Providers.HTTP.request/4`), both of which call
  `ProviderError.clear/0` before each request; it is taken only by the five
  failure-row writers. Every other `Req` exit (`OpenRouterClient.http_get`,
  `fetch_image`, `Fetch`) neither clears nor sets, so it cannot plant a note.
- **The gap found via #65:** a row written for a call that made no HTTP
  request of its own (a local refusal) could inherit a note left by an
  earlier low-level client call in the same process. Fixed at the gate
  (`authorize/5` clears on entry) — see `65-bedrock-converse/MISTRAL_REVIEW.md`.
- **The money-400 regex** `@anthropic_money_400` is anchored at the start of
  the message and matched only on a 400, as the moduledoc promises; a 429
  carrying the same words stays `:rate_limited`, and `unknown_model?` is
  checked after `money?` and excludes billing words besides.
- **`code/2`** now shape-checks integer-derived codes too (`shaped/1`);
  `redact/1` cannot alter a short numeric code.
- **Request ids** match `@request_id_shape` (letters, digits, `_-.:`, ≤ 128)
  across `request-id`, `x-request-id`, `x-amzn-requestid`; retry-after and
  request id ride in `facts` (not content), the words stay behind the gate.
- `put_response/1` not putting an empty note is safe because every door
  clears first.
