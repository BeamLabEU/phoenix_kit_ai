# PR #70 follow-up

Triaged 2026-12-22.

- Claude's review findings were fixed in `ac8917b` ("Fix review findings from
  PR #70: reservation leaks, live-call billing, unpriced checks"); this file
  did not exist at the time, which read as "not triaged".
- The Mistral sweep (2026-12-22) found and fixed a further set — see
  `MISTRAL_REVIEW.md` for the full list with severities and tests. Headlines:
  LabLive now re-checks the open conversation on a scope change; an
  unparsable `:realtime_price_per_minute` no longer raises inside the billing
  loop; `Video.split` temp files can no longer collide across nodes;
  `add_reply` no longer wipes live-call billing from `result.cost`; in
  `request_log_mode: :async` the reservation is ended by the writer, not at
  enqueue; `Judging.response_cost` reads `attempts_cost`.
- Recorded, not fixed (in `MISTRAL_REVIEW.md`): `LiveTalk.load_item/2`'s
  ownerless-item admission vs `Lab.may_see?/2`; `read_storage_file`'s
  `to_string(reason)`; the missing end-to-end test for the `Judging`
  `attempts_cost` fix and for the LabLive scope callback (needs a
  `/core-scope` lab route).
