# PR #69 — Endpoint and prompt edit pages

GPT / Codex reviewed the 0.33.0 candidate at `57499fb` against `v0.32.0`
on 2026-12-12, including the follow-up that raised the core floor.

PhoenixKit 3.12.0 supplies `PhoenixKitWeb.PageHeading.assign_edit/3`.
Both edit forms use it when loading a record and after a same-record patch.
The issues below were present in the surrounding code. The new navigation
tests exposed them while checking the title changes.

## BUG - HIGH — A query parameter could select a record on a create page

Both forms used the merged path and query parameters to decide what to
load. At `/new?id=<existing UUID>`, the form loaded that record and a save
would update it. Both forms now read the ID only for the `:edit` action.
Tests open each new form with an existing ID and check the title and data.

## BUG - MEDIUM — The previous endpoint's picker survived navigation

A patch could show the new name above the old model card, catalogue, or
voice controls. Two endpoints can share a connection and model type but
use different base URLs. The picker now resets on a record change, and
the asynchronous fetch key includes the endpoint ID. Tests cover a loaded
catalogue, switching from speech to a new endpoint, and late responses
and crashes on a shared connection.

## BUG - MEDIUM — The prompt preview disagreed with the saved variables

Validation only scanned the message body. The preview also survived an
edit-to-new patch and could miss changes after a failed save. Each form
assignment now reads the variables extracted by the changeset from both
fields. Extraction runs before required-field validation drops a cleared
body from the changes, which would otherwise restore its old placeholders.

## Other release checks

- **BUG - HIGH** — A prompt save exception could write submitted text to
  the log. The rescue now records only the exception class and location.
  A test exercises the failing save and checks the captured log.
- **BUG - MEDIUM** — Unbound placeholders created permanent atoms during
  rendering and default lookup. Both paths now look up existing atom keys.
  Regression tests also cover a boolean `false` default.
- **IMPROVEMENT - MEDIUM** — A Playground test mounts the real core
  recorders for both dictation and transcription. The README now lists
  the core requirement and migration step for Hex users.
- **BUG - HIGH** — Realtime session logs included the payload of unexpected
  messages and failed sends. They now use `MessageShape.describe/1`. Voice
  tests also stub the catalogue request and wait for the session to close
  before Mox removes its expectations. Previously the session could crash
  during cleanup even though the test passed.

## Verification

The final PostgreSQL run passed 2,903 tests and 7 doctests with no
unexpected Mox calls. Both `mix precommit` and the production compile
with warnings treated as errors passed against PhoenixKit 3.12.0.
The package remains at 0.33.0 with migration V7.
