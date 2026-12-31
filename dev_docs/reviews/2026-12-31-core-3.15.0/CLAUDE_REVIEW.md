# Recently merged PRs against core 3.15.0

- Reviewer: Claude Opus 5.6
- Date: 2026-12-31
- Covers: `main` at 6c2419c, so the PRs merged since the Lab (#70 to #78)

## Notes

Every core module this repo names was compared between 3.14.1 and 3.15.0. Twelve had changed; those were
read against the code here that calls them. This was a check of how the module fits the new core, not a
second review of each PR.

Tested on `main` with Hex core 3.15.0: 7 doctests, 3316 tests, 0 failures (7 excluded: no ffmpeg here),
`mix precommit` clean. No provider was called.

## Result

**Nothing merged recently breaks on 3.15.0, and no code had to change.** The floor is now 3.15.0.

## What was checked

- **Storage** (Lab files #70, #76; automation media #71, #73). Storing and restoring a file was rewritten
  in core. The answers keep their shape; the two new errors (a file deleted or edited while it is
  uploaded) are plain texts, which both callers already accept.
- **Media picker** (Lab). It now takes any file and checks the type itself. The Lab asks for no type, so
  nothing changes.
- **Activity log**. Inside a transaction that was rolled back it now answers `{:error, :rollback}`
  instead of closing the connection. No caller here depends on the answer.
- **Notifications** (the guard's warnings). `create_many/2` and `upsert_inapp/3` are called as before.
- **Numbers, dates, file sizes.** New functions beside the old ones; #80 moves this module to them.
- **Translated fields, checkbox, relative times.** Additions only.

## Lock

`mix deps.update phoenix_kit leaf` also moved `bcrypt_elixir` from 3.3.2 to 4.0.0, which 3.15.0 accepts.
It is a major version, but core states that existing passwords keep working, and this lock is used only
for this repo's own tests.

## Could follow, not done

- `<.time_ago live>` keeps "5 min ago" current on an open page. The AI pages use the plain one.
