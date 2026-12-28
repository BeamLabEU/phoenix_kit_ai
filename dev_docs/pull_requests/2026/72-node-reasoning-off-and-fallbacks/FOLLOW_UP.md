# PR #72 follow-up

Triaged 2026-12-28.

- Fixed on `main` in the commit that adds this file: the repeated paid request after unexpected
  reasoning on a connection that names no upstream provider.
- Fixed right after the merge: the "Reasoning off" help text names the connections the setting works
  on.
- Fixed for 0.35.0 (`dev_docs/release_reviews/0.35.0/CLAUDE_REVIEW.md`): the setting is translated for
  DeepSeek and Z.ai, a text-only Judge or Classify lists its failed models, a fallback model listed
  twice is tried once, and the race in `usage_retention_test.exs`.
- Open: OpenAI, Mistral and xAI, which take "off" on some models only.
