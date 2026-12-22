# PR #69: Name the endpoint and prompt edit pages by their record — Mistral review

Merge `8af598e`. Reviewed against current main.

## Findings

None on current main. One thing worth recording: the PR as merged assigned
the edit titles through this module's own gettext ("Edit %{name}"), which
leaves `pl` and `uk` — languages core ships and this module does not — with
the raw English msgid. The follow-up commit `62946b9` ("one shared
edit-title helper, the patch path under test") moved both forms to core's
`PhoenixKitWeb.PageHeading.assign_edit/2`, which assigns in core's own
catalogue; that is the state reviewed here and it is correct.

## Checked

- Both forms call `PageHeading.assign_edit(name)` where the record loads; the
  trail stops at the list (`page_crumbs: [Endpoints]` / `[Prompts]`), the tab
  reads "Edit <name>", the header shows the name alone, "Untitled" when
  blank (core's helper trims).
- `keep_edit_heading/1` restores the heading on a patch that keeps the
  record (core clears `page_heading` on every `handle_params/3` after the
  first), in both forms; the patch path is under test per the follow-up.
- New-record pages set no heading (`page_title` "New endpoint" etc. only).
- The test layout mirrors core's heading rule (heading shown when set and
  different from the title, full title as screen-reader text).
