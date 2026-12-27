# Design decisions, 2026-12-26 (PR #71)

Open questions from the PR-review round and the general review, settled with
the external panel (codex, agy, grok, vibe, kimi; one brief for four repos).
Decided on the arguments, not the vote; the smallest change that settles each,
the safer one when close.

## B1. Legacy ai.embed / ai.video_frames nodes — `normalize` built, `keep` cross-repo

Automation's editor shows a node's declared default and stores it on the next
edit, so a node saved before `normalize` existed was silently switched to
unit vectors (mixed into an index it fills), and the stored-key check also
ignored a step's own override.

**Decision (c):** `normalize` defaults to off, like `embed/3`, and the node
reads only the effective setting, so a legacy node, the editor and an override
agree. Off is cheap: most models already answer with unit vectors. `keep`
stays "files" for new nodes (inline frames cost megabytes per step); the
legacy-node handling stays, and the editor showing/persisting the effective
legacy value is **cross-repo (phoenix_kit_automation)**, not built here. All
seats agreed.

## B2. Reviews page had no upper bound — built

**Decision (a)+(b):** rows are reduced when read to the summary (a handler's
cut to 2 000 characters) and the payload's cut JSON; the raw payload and
metadata no longer sit in the page's assigns. The list stops at 1 000 rows
and says so ("Showing the first … of …"). Streams/cursor (c) would be a
rewrite. All seats agreed.

## B3. Payload disclosure closed on re-render — built

**Decision (a):** an id and `phx-mounted={JS.ignore_attributes(["open"])}`,
as the recommendations panel does. All seats agreed.

## B4. `budget_left`-only mode missed the step's own calls — built

**Decision (a):** count from the start of the current second, not the next.
A step's retries and fallbacks in that second now count; the price is that a
previous step ending in the same second counts twice, which can stop a run
early but never overspends. codex notes, rightly, that concurrent calls and
async logging can still overshoot: this closes this gap only. All seats agreed.

## B5. Renaming a prompt regenerated its slug — built

**Decision (a):** the slug is made from the name while the prompt has none and
never rewritten (a rename keeps it; a passed `:slug` never wins over the name,
because the form posts the slug it showed for an earlier name). The shared
translation prompt stays found after a rename, and callers by slug keep
working. UUID-first lookup (b) would leave other slug callers exposed. All
seats agreed. A new prompt whose name slugifies to a kept slug gets the slug's
uniqueness error.

## B6. Malformed placeholders were never flagged — built

**Decision (a):** a non-blocking warning under the fields listing every
`{{…}}` that is not a variable name (`Prompt.invalid_variables/1` over both
fields); the prompt still saves (blocking (b) could lock an existing prompt on
its next edit). All seats agreed.

## Panel

codex, agy, grok, vibe and kimi each answered every item (one at a time, each
in its own copy of the four repos). On this repo's items they agreed with the
decisions above; kimi added that the 1 000-row ceiling bounds what the page
keeps, while a load still reads its 500-row chunks whole for a moment.

## Escalated to Max

Nothing from this repo.


## Final round (2026-12-26): items escalated to Max, decided with the panel

Max delegated these to the panel (codex, agy, grok, kimi, vibe). His fixed rule: no deletion is on by default; any automatic delete is opted into.

| # | Question | Decision | Why | Built |
|---|---|---|---|---|
| AU1 | Legacy `ai.video_frames` nodes (saved before `keep` existed) showed the new `files` default in the editor and switched to it on the next edit | A node field may declare `absent:`, the value for an existing node with nothing stored under the key; `Graph.settings/2` (editor, run page, engine, triggers) uses it, `Editing.add_node/4` still writes `default`. phoenix_kit_ai declares `absent: "inline"` on `keep` | All five seats agreed: the runtime already treats a missing `keep` as inline, so the editor contradicted what runs; a silent switch on rename changes what later nodes receive. `keep` is a storage mode, not a deletion. Automation needs nothing from AI (plain-map contract; older Automation ignores the key) | 0a76f5d (`absent: "inline"` on `keep`, spec test); Automation side phoenix_kit_automation 80da467 |

DEL9 (Automation run history deletion made opt-in) is Automation-only; nothing in this repo.
