# Decisions on the open questions of PR #71 (2026-12-24)

Put to the external panel (kimi K3.1 Pro on the brief, codex on the diff) and decided
on the arguments.

## 1. Stored video frames are never deleted

**Decided: no scheduled deletion; the library is listed in Media for Owner/Admin.**
An age-based purge is unsafe: Storage deduplicates by hash per uploader and library and
answers `{:ok, existing_file, :duplicate}`, so a run today can be handed a frame row
stored months ago (same bytes) and a purge would delete it under a running step; the
run records point at the uuids too. So `AutomationMedia.library/0` creates the library
with `media_listing: :admins` (not managed) and lists an existing one the next time it
is used (unless a listing was already chosen). An Owner or Admin now sees what it holds
in Media and deletes what is no longer wanted there through core's guarded deletion.
Reading the files back by uuid and their privacy are unchanged. A retention policy
remains possible later; it needs a "last used" mark the dedupe updates.

## 2. Describe and the video nodes read any Storage file uuid

**Decided: keep, and say so where permissions are granted.** A check needs an actor and
a run has none: a triggered run is started by nobody, the version's creator is not who
chose the item, and `automation.operate` can rewrite a step's input and retry, so a
creator-based `Libraries.can?/3` check would both block legitimate shared workflows and
miss the operator. No cheap sound restriction exists (kimi agreed); a real one needs a
run-time authorization model. The Automation permission descriptions now say that
`edit` and `operate` can send any stored file to an AI provider, and this repo's
AGENTS.md and the node comment state the rule.
