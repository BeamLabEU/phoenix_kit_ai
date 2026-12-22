# PR #65: Chat with Claude on Amazon Bedrock through the Converse API — Mistral review

Merge `d2ad574`. Reviewed against current main; first pass by a read-only
subagent, every candidate verified here. The merge-round fixes (`24da079`:
gettext msgid extracted, `tool_choice: "none"`) were re-verified present.

## Findings and resolutions

**FIXED — a local refusal's row could carry a provider note left in the
process by an earlier call.** `converse/4` returns `BedrockConverse.request/3`'s
error (`:not_supported` and friends) before any HTTP, so nothing cleared the
process-dictionary note; `with_provider_error/2` takes whatever is there, and
a note left by an earlier low-level `Completion.chat_completion/3` call
(`Completion` is public and writes no row itself) landed on the later row —
wrong `request_id`/status, and under the capture gate the earlier call's
words. `authorize/5` now clears the note at entry, so any row written for a
call carries only that call's note. Test:
`bedrock_converse_test.exs` "a local refusal's row carries no provider note
left in the process" — proven to fail with the fix reverted.

**FIXED — the 400/422 without-`response_format` retry is byte-identical on
the Converse route.** `StructuredOutput.with_fallback/2` retried once with
`nil`, but `BedrockConverse.request/3` never sends `response_format`, so the
retry could not succeed — one wasted provider call on the error path.
`with_fallback/3` takes `retry?:` and the two call sites skip the retry when
`BedrockConverse.converse?/2` holds. Test: "a schema call that answers 400 is
not retried identically on Converse" — proven to fail with the fix reverted.

**RECORDED, not fixed** (on `FOLLOW_UP.md` already): the empty tool result
sent as `{"text": ""}`, the OpenRouter-shaped placeholder, unmapped
`cacheRead/WriteInputTokens`.

## Checked and clean

Routing (`converse?/2`, `bare_model/1`, ARNs, geo prefixes, gpt-oss staying on
the OpenAI path); URL/headers (host-only URL, Bearer key trimmed, no key in
any log line); retries (raw-body classification, no money-429 possible on
Bedrock); error mapping (status never rewritten, 403-key / 400-404-model
regexes, access-404s stay `{:api_error, 404}`); answer translation
(stop-reason map feeds `truncated?/1`/`filtered?/1`, tool-only answers);
money (manual price only — no provider cost, no catalogue, no table source);
cache key (routing deterministic on provider+model); the PII gate; the
endpoint form's manual-model entry (mutually exclusive render sites,
per-instance hook re-resolution).
