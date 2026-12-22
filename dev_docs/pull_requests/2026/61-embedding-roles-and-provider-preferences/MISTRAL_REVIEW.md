# PR #61: Embedding roles, embed_many, translate_query, provider preferences — Mistral review

Merge `8b4dc59`. Reviewed against current main; first pass by a read-only
subagent, every candidate verified here. Prior docs read first; the PR's own
review-round fixes (`db81099` etc.) were re-verified present and are not
re-reported.

## Findings and resolutions

**FIXED — a partial `input_type` override map silently stripped the other
role's table value** (`embedding_conventions.ex` `role_input_type/4`: naming
either `"query"` or `"document"` replaced the whole map lookup, so
`%{"input_type" => %{"document" => ""}}` — meant to switch one entry off, as
the moduledoc and the per-key `role_template/3` read — also removed the
query role's table `input_type`; the module's own measurements put Cohere
without `input_type` at 0.72 → 0.62 precision). Now per-role, like the
templates. Test: `embedding_conventions_test.exs` "an input_type map naming
one role keeps the other role's table value".

**FIXED — `embed_many/3`'s token-budget split was defeated for image inputs**
(`estimated_tokens/1` counted an image as 1 token, so a batch of images sailed
past any `max_batch_tokens` whole and the provider's 400 failed the whole
`embed_many`). Images are now estimated at a conservative fixed 2_000 tokens
(documented as an estimate; it can only split more, never less). Test:
`embedding_options_test.exs` "a token budget splits image inputs too".

**FIXED — `fetch_embedding_models_grouped/2` raised on a malformed
`:embedding_models` config entry** (`String.split(model["id"], "/")` on an
entry without a binary `"id"`, against the function's never-an-error
contract). Config entries without a string `"id"` are now dropped with a
warning at the boundary, and the grouped fetch is total besides. Test:
`embedding_models_live_test.exs` "a config entry without a string id is
dropped with a warning".

**RECORDED, not fixed** (pre-existing, on record already): a charlist in
`provider:` is sent as code points; `embed_many` cost/usage sums on cached
parts keep the first call's usage with cost 0; no single-flight on the live
model list; `translate_query` fails silently by design.

## Checked and clean

Cache-key coverage for roles (`:role`/`:input_type`/`:instruction`/`:normalize`/
`:dimensions` all survive `cacheable/1`; string and atom roles share one
entry); the PR review round's fixes re-verified (base64 length check,
normalize overflow, part index pairing, one-pass template substitution,
translate_query guard, quote pairs, live-list backoff, caller-key part keys,
part raise isolation, `provider:` struct refusal, `mistral-embed`
dimensions); PII in new log lines; new row metadata carries no user text (no
`Retention.content_keys/0` addition owed); gettext backend ordering;
`require_parameters` on non-OpenRouter endpoints pinned as intended.
