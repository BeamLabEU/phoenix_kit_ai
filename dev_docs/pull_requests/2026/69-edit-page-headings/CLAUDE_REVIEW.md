# PR #69 — Name the endpoint and prompt edit pages by their record

**Author:** mdon · **Reviewer:** Claude (Fable 5.2) · **Date:** 2026-12-11 ·
**Verdict:** approve; two improvements fixed in the follow-up, the rest recorded

Reviewed at head 75618a7 (one commit, open at review time), merged locally over `main` at d871c7d. Core's side
was read in the core checkout at its merge of BeamLabEU/phoenix_kit#1105 (92079fb).

The PR moves the two edit pages to core's new header rule:

- The trail stops at the list: `page_crumbs` is `[Endpoints]` / `[Prompts]`, with no record crumb.
- `page_title` is "Edit <name>" (the browser tab) and `page_heading` is the name (the admin header).
- A blank name is "Untitled" in both.
- A live patch that keeps the record puts the heading back, because core clears it.
- Two new msgids (`Edit %{name}`, `Untitled`) are translated in all seven languages.

## Checked and fine

- **Lifecycle.** Nothing is added to `mount/3`. Both titles are assigned where the record is loaded, in
  `handle_params/3` (`endpoint_form.ex:753`, `prompt_form.ex:74`), as core's guide asks. The "New …" title that
  `mount/3` sets is replaced within the same render, dead and connected.
- **Core's reset, read at the source.** `PhoenixKitWeb.Users.Auth.attach_page_heading_reset/1` attaches a
  `:handle_params` hook that passes the first call and clears `page_heading` on each later one, before the
  page's own `handle_params/3`. The restore in the `loaded_id == params["id"]` branch (`endpoint_form.ex:897`,
  `prompt_form.ex:101`) is therefore in the one place that needs it.
- **The restore cannot rename a new-record page.** `keep_edit_heading/1` matches `%{endpoint: %{name: _}}` /
  `%{prompt: %{name: _}}`, and both assigns are `nil` on the new forms, so a patch there falls through.
- **The name cannot go stale.** The record is assigned only at load. A successful save leaves the page
  (`endpoint_form.ex:1688`, `prompt_form.ex:175`), and neither form reloads its record from a broadcast.
- **What the header does with it.** Core's `admin.html.heex` passes `assigns[:page_heading]` to `app_layout`,
  which shows the heading only when it differs from the title, hides it from screen readers and reads
  `page_title` in its place. The test layout's `heading_shown?/1` (`test/support/test_layouts.ex:57`) is the same
  rule.
- **Catalogues.** `Edit` stays in use (four list buttons), so nothing became obsolete. The new entries carry no
  `fuzzy` flag and keep `%{name}`; `gettext_catalogues_test.exs` passes. The wording matches core's own entries
  for the same msgids, apart from the two noted below.
- **No patch reaches these pages today.** No `push_patch` or `patch=` targets either form, so the restore is
  insurance, like the `loaded_id` branch it sits in.

## IMPROVEMENT - MEDIUM — the patch path had no test, and the test stack could not give it one (fixed)

`keep_edit_heading/1` exists only because core clears the heading on a patch. The test router does not run
core's `on_mount`; it runs `PhoenixKitAI.Test.Hooks`, which cleared nothing. So with the restore deleted from
both forms, the suite stayed green: a patch in a test kept the heading by itself.

**Fix.** `Test.Hooks` now mirrors core's reset (`test/support/hooks.ex:64`), as `Test.Layouts` mirrors core's
header. Each form gets two tests: a patch that keeps the record keeps its name in the header, and a patch to the
new-record form leaves no name behind (`endpoint_form_test.exs:116`, `:130`; `prompt_form_test.exs:35`, `:49`).
With `keep_edit_heading/1` taken out of `handle_params/3`, the first of them fails; that was checked.

## IMPROVEMENT - MEDIUM — the title rule was written twice, and not quite as core writes it (fixed)

`assign_edit_titles/2` was the same six lines in both forms, each a private copy of core's
`PhoenixKitWeb.PageHeading.assign_edit/3`. Three copies of one rule drift. One detail already differed: core
trims the name (`display_name/1`), the copies only tested `String.trim(name) != ""` and showed the name
untrimmed.

**Fix.** `PhoenixKitAI.Web.PageHeading` (`assign_edit/2`, `display_name/1`) holds the rule once, trims as core
does, and is unit-tested for a plain name, a padded one, blank and `nil` names, and another language
(`test/phoenix_kit_ai/web/page_heading_test.exs`). Core's own module is not called: it is newer than this
module's core floor (3.5.0), and core's guide says not to feature-detect it. Once the floor has it, the module
is a one-line swap. The msgids moved files, so the catalogues were re-extracted; only source references changed.

## NOTE — no released core shows the heading yet (recorded)

Hex's newest core is 3.11.0 (2026-12-06). #1105 merged on 2026-12-11 and is not in it. Until the next core
release every host shows the fallback: the header reads `AI / Endpoints / Edit <name>`.

The PR text says the header shows "Edit <name>" on an older core "as before". Before, it read
`AI / Endpoints / <name> / Edit`. The new fallback is fine, and is the one core's guide names as acceptable.
Nothing to change; AGENTS.md now says which cores show which header.

## NITPICK — "Untitled" in Estonian and Chinese is not core's word (recorded)

`et` has "Nimetu" where core has "Pealkirjata", and `zh` has "未命名" where core has "无标题". An endpoint and a
prompt have a name, not a title, so the module's words fit better. Left as they are.

In `ru` the tab reads "Изменить <name>" while the module's `Edit` button reads "Редактировать". The first is
core's wording for the same msgid, so the two tabs of one admin agree. Left.

## NITPICK — the new-record branch relies on core to drop the heading (recorded)

Core's own pages assign `page_heading: nil` in their new-record branch. These two do not; core's reset clears
it on a patch from an edit page, and the new tests pin that result. A core that renders the heading always has
the reset (both came in #1105), so the explicit `nil` would guard nothing.

## Outside the PR — a test broken by the core 3.11.0 lock (fixed in d871c7d)

The full suite on `main` had one failure before this PR: `anthropic_rules_test.exs:200` replaced core's cached
provider list by writing a bare list into `:persistent_term`. Core 3.11 keeps `{generation, %{locale => list}}`
there, ignored the bare list and rebuilt its own, so the test's headers never applied. The code under test
(`Providers.get/1` in `OpenRouterClient`) is unaffected. The test now writes whichever shape the running core
keeps.

## Positive observations

- The change follows core's guide to the letter: record crumb gone, both keys set in `handle_params/3`, the
  blank-name fallback, no feature detection.
- The author saw that core clears the heading on a patch and restored it, in a branch that no caller reaches
  today. That is the detail a later `push_patch` would otherwise break silently.
- The test layout was taught core's header rule, so the tests assert what a screen reader hears as well as what
  the bar shows.

## Summary

| Area | Assessment |
|---|---|
| Code quality | Small and correct; one rule duplicated (now shared) |
| Architecture | Follows core's header-trail guide; no core floor change |
| Security | The name is escaped by HEEx in both places; nothing else touched |
| Performance | No new query |
| Test coverage | Load path covered by the PR; patch path and the blank name added in the follow-up |
| Consistency | Matches core's wording; two deliberate differences recorded |

Gate after the follow-up: `mix precommit` clean; `mix test` 7 doctests, 2899 tests, 0 failures.

**Verdict:** approve.
