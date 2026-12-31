# PR #80 review

- Reviewer: Claude Opus 5.6
- PR: "Use core components in place of hand-built ones", by mdon
- Date: 2026-12-31
- Reviewed at: 4e0d080, open when reviewed

## Notes

Read: the whole diff without the catalogues, and the core components it moves to (modal and its hook,
sortable, pagination, `SortParams`, `Number`, `Date`).

"Fixed" means fixed in the commit "Fix what the review of PR #80 found" on the local branch
`review-pr-80`, not on `main`: the PR cannot be merged yet.

Tested together with #79 and the fixes, against the local checkout of core (`bac482e70`, not released):
7 doctests, 3286 tests, 0 failures (7 excluded), credo and dialyzer clean. The two new tests
fail without the fixes. Nothing was tried in a browser: the points on dragging and on Escape come from
reading the client code.

## Overall assessment

**Good direction, but do not merge before the core release that carries phoenix_kit#1161, #1163 and
#1170.** Risk once core is out: medium, as it touches every list and dialog.

## High

### BUG - HIGH — The floor stays at a core that lacks the code — open, waits for core

The PR keeps `>= 3.14.1`. `PhoenixKitWeb.SortParams` and the new `Number.format/2` are not in 3.14.1, so
a host on it would get a module that does not work. Raise the floor in `mix.exs` and AGENTS.md to the
core release that has them, in the same merge.

## Medium

### BUG - MEDIUM — Dragging is dead after a switch to Manual order on LiveView 1.1 — fixed

The table body kept one id while its hook came and went with Manual order. LiveView 1.1 (read in 1.1.34
and 1.1.36) starts no hook that an update adds to an element it keeps; 1.2.10 and later do. Core allows
1.1.34 and up, so on such a host rows could not be dragged until the page was reloaded. The body has
another id with dragging off, as the old markup had.

### BUG - MEDIUM — Escape throws a marked-up image away — fixed

The "Mark up" window is now core's modal, which closes on Escape. Core asks before closing only when a
form has typed input, and the drawing is in the browser, not in a form. The window now passes `unsaved`,
so the first Escape or click outside is refused.

### IMPROVEMENT - MEDIUM — The first and last page are no longer one click away — fixed

Without `ends` core's pager shows only the pages around the current one. The Endpoints and Prompts pagers
now pass it, which also gives the gaps the PR describes.

## Low

### NITPICK — Not changed

- The catalogues conflict with #77 and #78. After those are merged, take either side and run
  `mix gettext.extract && mix gettext.merge priv/gettext`. The only text that goes away is "Drag to
  reorder", which core now has.
- `?page=12abc` is read as page 12, not page 1.
- A small file shows "500 B" where it showed "0 KB": better than before.

## Positive observations

- Three helper modules and their tests are gone, with no copy of core's code left behind.
- Numbers and dates still follow the page's language.

## Verdict

Merge after the core release, with the floor raised, the catalogues merged again and the fixes from
`review-pr-80`.

---

# Second review, core 3.15.0

- Date: 2026-12-31
- PR title now: "Use core's shared pieces: migration reader and components"
- Reviewed at: 7edf66b, open when reviewed. New since 4e0d080: #79 folded in, and a dependency update.

## Notes

Reviewed on `main` after #77 and #78, with the core floor raised to 3.15.0. Released core was compared
with the unreleased checkout the first review used: the modal, the sortable parts and the pager are the
same, the other differences are edge cases this module does not reach.

"Fixed" means on the local branch `review-pr-80`: the PR merged into `main`, with the fixes on top.

Tested against Hex core 3.15.0: 7 doctests, 3327 tests, 0 failures (7 excluded: no ffmpeg here),
`mix precommit` clean.

This time also tried in Chromium, with released core's scripts and the clients of LiveView 1.2.18 and
1.1.36 (the server was 1.2.18 both times), each once with and once without the fixes:

| | Without the fixes | With them |
|---|---|---|
| Drag after switching to Manual order, 1.1.36 | nothing moves | works, order saved |
| The same, 1.2.18 | works | works |
| Escape in "Mark up" | the drawing is gone | the first is refused, the second closes |
| Save in "Mark up" | works | works |
| Escape in the enlarged picture | closes | closes |

## First review's findings

- The floor (HIGH, both #79 and #80): **resolved**. 3.15.0 has `ModuleChain`, `SortParams`, the
  sortable parts and `Number.format/2`, and `main` now asks for it.
- Dragging, Escape, first and last page (MEDIUM): not in the PR's new commits; **fixed** on the branch.
- The catalogues: **fixed** on the branch, generated again. Only "Drag to reorder" goes away.

## New

### IMPROVEMENT - MEDIUM — The version reader's tests never ran — fixed

They were tagged `:needs_unreleased_core` and left out by default. The core is released: the tag and its
exclusion are gone, and the tests run and pass.

### NITPICK — 999,950 tokens read "1,000K" — fixed

Older than the PR, in lines it changes. It is "1.0M" now, as core 3.15.0 does in its own short numbers.

### NITPICK — The PR's own text is out of date

It says the pin stays `>= 3.14.1` and that `bcrypt_elixir` 4 is held back by core. Core 3.15.0 accepts
4.x, and the lock on `main` has 4.0.0. Its lock changes are all covered by the one on `main`.

## Verdict

Ready to merge together with the fixes from `review-pr-80`.
