# PR #72 follow-up

Triaged 2026-12-28.

- Fixed on `main` in the commit that adds this file: the repeated paid request after unexpected
  reasoning on a connection that names no upstream provider.
- Fixed right after the merge: the "Reasoning off" help text names the connections the setting works
  on.
- Open: translating the setting for providers that take another form of it.
- Open, recorded in `CLAUDE_REVIEW.md`: the empty `fallbacks` of a text-only Judge or Classify, a
  fallback model listed twice, and the race in `usage_retention_test.exs:656`.
