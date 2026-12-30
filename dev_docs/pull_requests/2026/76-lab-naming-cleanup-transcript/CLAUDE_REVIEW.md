# Claude Review — PR #76

- **Reviewer:** Claude Opus 5.6
- **PR:** Guide fixes: Lab naming, Lab clean-up and delete with files (@mdon)
- **Date:** 2026-12-30
- **Reviewed at:** `7ac5c71` (open when reviewed), on `main` at `42cdd9a`

## Notes

- The whole `lib/`, test and AGENTS.md diff was read with the code around it, and core's Storage
  functions it calls (`trash_file/1`, `revive_duplicate/1`, `rename_library/3`). Of the translations,
  the Estonian and Russian strings were read; the others only through the catalogue test.
- "Fixed" means in the commit "Fix what the review of PR #76 found", on top of the PR's head. It is not
  part of the PR and has to land with or after it.
- Not tried: a real provider, and the pages in a browser.
- With the fixes: 3275 tests and 7 doctests, 0 failures (7 excluded by tag), run in four partitions, and
  `mix precommit` passes. The PR's own suite was not run without them.

## Overall assessment

**APPROVE with the fixes below.** Risk: **medium**: this is the first code in the Lab that deletes many
items at once and removes files. Ownership, starred items and shared files are handled; the problems are
in what counts as old, and in which files are found or still in use.

## High

### BUG - HIGH — Clean up deletes a chat still in use — fixed

`Experiments.delete_older/3` looked only at `inserted_at`. A chat begun 31 days ago and continued today
was deleted by "Older than 30 days", with its files if asked, and so could a message being answered or a
live call in progress. An item now also has to be unchanged (`updated_at`) for that long; every message
and every spoken turn moves it. The age and the star are conditions of the `DELETE` itself, so an item
starred or continued between the read and the delete stays.

A side effect: renaming or starring an old item also counts as a change, and keeps it.

### BUG - HIGH — Files sent again after "Delete with its files" are lost at the next purge — fixed

After a run is deleted the composer keeps its attachments (only `experiment` is cleared). Sending again
made a new run on files that were in the trash: it worked, until the trash was purged and took them from
under it. Another window holding the same file did the same. `run/2` and `send_turn/3` now take such
files out of the trash (`Files.revive/1`), as an upload of trashed bytes already did.

## Medium

### BUG - MEDIUM — "Delete with its files" on a live call left its recordings — fixed

`delete/2` collected the files from the struct the page passed. `Web.LabLive` holds the item as it was
when the call began, with no messages, so none of the call's clips was found and the page said
"Deleted." `delete/2` now reads the item again.

### BUG - MEDIUM — One failed file threw away the transcripts already paid for — fixed

A transcript stopped at the first error and returned only that: with ten files, a failure on the last
lost nine billed answers, and their cost was missing from the run. A failed file now shows its reason in
its place, and the others keep their text and cost. The run is an error only when every file failed.

### BUG - MEDIUM — Several long recordings shared one five-minute limit — fixed

The files are sent one after another, but the model's task was killed after 5 minutes in all, which also
lost everything. A transcript now has 5 minutes per audio file, 25 at most (`finish_abandoned/1` closes
runs after 30).

### BUG - MEDIUM — Clean up on the Live page left the deleted conversation open — fixed

The call panel stayed mounted on a deleted item; `record_said/2` and `put_turn_audio/3` then read `nil`.
The page now leaves for a new conversation.

### IMPROVEMENT - MEDIUM — Two full scans of the history for each file — fixed

`used?/1` ran two `strpos(column::text, …)` scans per file, in the LiveView process: a clean-up of 200
files meant 400 scans. All files are now looked up in one query over the `file_uuid` values.

### IMPROVEMENT - MEDIUM — The original of a marked-up image was never removed — fixed

A marked copy names its original in `marked_from`, which was not collected, so the original stayed with
nothing pointing at it. It now goes with the item, unless another item uses or names it.

## Low

### NITPICK — `hears/2` offered a speech-to-text model known not to take audio — fixed

It asked the transport first, so a `whisper` declared "no audio" was offered and then skipped. A known
"no" now wins, in the endpoint picker and in the model lists.

### NITPICK — A Transcript test failed now and then — fixed

"each model writes down every audio file" counted every row of the usage journal, and a call an earlier
test left running can log one more (seen here: 5 instead of 4). It now counts its own run's rows.

### NITPICK — Names — fixed

AGENTS.md and three comments still said "AI Playground library". In Estonian the new strings called a run
"käik" where the rest of the Lab says "käivitus".

### NITPICK — Not changed

- A picture or clip still being made when its item is deleted is stored afterwards and stays in the
  library. Rare, and it can be deleted in Media.
- If "AI Lab" is already the name of another library, the rename is tried again on every use of the
  library. It costs one failed `UPDATE`.
- The clean-up runs in the LiveView process. With one query for the files it is quick enough for a
  person's own history.

## Positive observations

- Nothing is deleted without a click and a confirmation, and files go to the trash, not away.
- `Files.trash/1` checks the library, so a file of another library can't be removed through the Lab.
- The task key and the library slug are unchanged, so limits, blocks and usage rows still match.
- Rights are checked again on each delete, and Clean up only ever takes the person's own items.
- A transcript with no audio file is refused before anything is sent.

## Verdict

Ready to merge together with the fixes.
