# PR #78 review

- Reviewer: Claude Opus 5.6
- PR: "Fix OpenRouter restrictions not sent with pictures and speech", by timujinne
- Date: 2026-12-31
- Reviewed at: 6d381f8, open when reviewed

## Notes

Read: the whole code and test diff, and the Estonian, Russian and German texts. The keys sent to each API
were compared with OpenRouter's published `openapi.json` on the day of the review. No call was made to
OpenRouter.

"Fixed" means fixed in the commit "Fix what the review of PR #78 found", made on top of the PR.

Tested on `main` with #77, #78 and the fixes: 7 doctests, 3316 tests, 0 failures (7 excluded),
`mix precommit` clean. The two new tests fail without the fixes.

## Overall assessment

**Approve with the fixes. Risk: low to medium** (it changes what is sent on every picture, speech and
transcription call of an endpoint that has restrictions, which is the point of it).

## Medium

### BUG - MEDIUM — A call could lift two of the endpoint's restrictions — fixed

OpenRouter's chat preferences also have `tee` (only providers in a trusted execution environment) and
`enforce_distillable_text`. `merge_preference/3` had no clause for them, so a call's `tee: false`
replaced an endpoint's `tee: true`, against the documented rule that a call cannot lift a restriction.
The missing clauses are older than the PR. The form offers neither key, so only an endpoint whose
settings were written by code was affected.

The pictures and transcriptions APIs take neither key. The PR's documentation listed what does not hold
there without these two; it now names them.

### BUG - MEDIUM — `provider_routing:` as a keyword list was dropped without a word — fixed

`provider:` on chat, speech and transcription takes a map or a keyword list. The picture verbs'
`provider_routing:` took a map only: `provider_routing: [zdr: true]` was read as nothing and the picture
went out without the restriction. It now takes both.

## Low

### NITPICK — Not changed

- An endpoint's own `require_parameters: true` now also goes with speech and with pictures made over
  chat. OpenRouter's list of parameters has no `modalities`, `audio` or `image_config`; whether it would
  then find no provider for such a call was not tried. The PR states the change.
- On the images API a call's `provider_options` replaces an endpoint's stored `options` as a whole. It is
  not a restriction, so nothing is lifted.

## Positive observations

- One list per API says which keys it takes, so a new API is one entry.
- No path to OpenRouter was found that still leaves the preferences out.
- The tests read the body that is sent, for each path, rather than the helper's return value.

## Verdict

Ready to merge together with the fixes.
