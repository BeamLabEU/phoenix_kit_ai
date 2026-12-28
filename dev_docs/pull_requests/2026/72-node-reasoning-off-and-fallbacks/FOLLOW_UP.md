# PR #72 follow-up

Triaged 2026-12-28, while the PR was open.

- Fixed on `main` in the commit that adds this file: the repeated paid request after unexpected
  reasoning on a connection that names no upstream provider.
- Open, for the PR or right after its merge: the "Reasoning off" help text, which should name the
  connections the setting works on.
- Open, recorded in `CLAUDE_REVIEW.md`: the empty `fallbacks` of a text-only Judge or Classify, a
  fallback model listed twice, and the race in `usage_retention_test.exs:656`.
