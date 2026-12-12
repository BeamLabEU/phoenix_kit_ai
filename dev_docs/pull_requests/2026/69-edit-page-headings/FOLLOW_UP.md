# Resolution of PR #69 findings

## Claude review (2026-12-11)

See [the review](CLAUDE_REVIEW.md).

- **Fixed — the patch path had no test.** `PhoenixKitAI.Test.Hooks` mirrors core's `page_heading` reset (cleared
  on every `handle_params/3` after the first). Each form has a test that a patch keeping the record keeps its
  name in the header, and one that a patch to the new-record form leaves no name behind. The first fails with
  `keep_edit_heading/1` removed.
- **Fixed — the title rule was written twice.** `PhoenixKitAI.Web.PageHeading.assign_edit/2` holds it for both
  forms, trims the name as core's `PageHeading` does, and has its own unit test. The catalogues were
  re-extracted; only source references changed.
- **Fixed, outside the PR — `anthropic_rules_test.exs:200` under core 3.11.0.** The test wrote core's provider
  cache as a bare list; core 3.11 keeps one list per language under a generation. It writes the shape the
  running core keeps. Committed on its own (d871c7d).
- **Not changed — no released core shows the heading yet.** Core 3.11.0 predates BeamLabEU/phoenix_kit#1105, so
  hosts see `AI / Endpoints / Edit <name>` until the next core release. AGENTS.md says so.
- **Not changed — "Untitled" in `et` and `zh`, "Edit <name>" in `ru`.** "Nimetu" and "未命名" fit a record that
  has a name rather than a title; "Изменить <name>" is core's wording for the same msgid.
- **Not changed — no explicit `page_heading: nil` in the new-record branch.** Core's reset clears it, and every
  core that renders the heading has the reset.

Gate: `mix precommit` clean; `mix test` 7 doctests, 2899 tests, 0 failures.

## GPT review of the 0.33.0 candidate (2026-12-12)

The [release review](GPT_REVIEW.md) covers the switch to PhoenixKit
3.12.0 and the fixes for record selection, stale form state, prompt
logging and variable lookup. The candidate now uses core's heading
helper and translations directly. The notes above about older core
versions describe the original merge.
