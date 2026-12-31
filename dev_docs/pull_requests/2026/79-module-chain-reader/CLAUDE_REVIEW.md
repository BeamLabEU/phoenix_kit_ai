# PR #79 review

- Reviewer: Claude Opus 5.6
- PR: "Read the migration version through core's ModuleChain", by mdon
- Date: 2026-12-31
- Reviewed at: 5cef7a3, open when reviewed

## Notes

Read: the whole diff and core's `PhoenixKit.Migrations.ModuleChain`. Nothing was changed.

Tested together with #80 and the fixes of its review, against the local checkout of core (`bac482e70`,
not released), with `--include needs_unreleased_core`: 7 doctests, 3286 tests, 0 failures (7 excluded).

## Overall assessment

**Good, but do not merge before the core release that carries phoenix_kit#1162.** Risk once core is out:
low.

## High

### BUG - HIGH — Does not work with the core on Hex — open, waits for core

`ModuleChain` is not in `phoenix_kit` 3.14.1, the newest release and the one in `mix.lock`. The PR says
so itself. When the core release is out: raise the floor in `mix.exs` to it, in AGENTS.md too, and drop
the `:needs_unreleased_core` tag with its exclusion in `test_helper.exs`, or the new tests never run.

## What was checked

- The marker is read as before: the same comment on the same table, a missing table or comment is 0.
- One intended difference: a catalogue that cannot be read now raises instead of reading 0, so an update
  stops instead of running the whole chain again.

## Verdict

Correct. Merge after the core release, with the floor raised.
