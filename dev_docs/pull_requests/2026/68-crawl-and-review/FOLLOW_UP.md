# Resolution of PR #68 findings

- Fetch drops custom headers when the redirect changes origin, before fetching the destination's robots policy. The regression test checks both origins' robots and page requests, including a same-origin redirect.
- HostState checks the absolute deadline before advancing its queue. Fetch also limits its initial DNS lookup to the remaining time. Tests cover a rejected reservation and a deadline that expires before lookup.
- Reviews verifies the actor inside the decision transaction and holds a key-share lock so a concurrent deletion cannot invalidate the foreign key. The regression test checks that an invalid ID leaves the review pending.
- ContentHashes uses deterministic term encoding for complete field values and distinguishes nested maps from text. Tests cover lists with a common prefix and fields that differ in type.
- ContentHashes checks UTF-8, NUL and byte limits for keys and hashes during comparison and recording. Translation enqueue validates the exact pin before creating a job. Tests cover invalid database text and multibyte pins.

## Claude review (2026-11-29)

See [the review](CLAUDE_REVIEW.md).

- **Fixed (Fetch):** the robots.txt matcher is linear per rule. Extract no longer drops the rest of a page after
  `<br class>` or an optional end tag, and keeps linked headings. A host of invalid UTF-8 is refused, and the
  lookup runs unlinked. Page-neutral error texts never show the URL. Options are validated. A long Retry-After
  ends the call and holds the host. Hosts are case-folded. A lookup timeout is retried. The socket is closed on a
  raise. `&#X…;` is decoded. Tests cover redirects inward.
- **Fixed (Reviews):** an answer that wrote nothing no longer aborts a caller's transaction. NUL characters are
  dropped. An edited payload reaches the handler string-keyed. Pending reviews are listed oldest first, and the
  page reloads at most every 500 ms.
- **Fixed (hashes, pins):** maps are hashed over the module's own encoding, not `term_to_binary`. `now:` without
  microseconds is accepted. `languages:` reads pins by exact keys. A language holding `:` is refused.
- **Fixed (run ceilings):** a failed journal read lets the call through, logged. `run_since:` is validated and
  counted from its second. A batch's own run starts at the batch. `verify:` inherits the ceiling.
- **Documented:** the V7 deploy order and locks (the release's CHANGELOG must repeat it), `subject_key` and review
  payloads as personal data, and how subject and user caps interact.
- **Open, for the maintainer:** gating the Reviews payload preview on `ai.view_usage`, or a retention period for
  decided reviews. A `text_pattern_ops` index for "every pin of a resource" (needs a manifest regeneration).
- **Not changed:** `delete_translation_pins/3` (trigger: the first host deleting translated resources). The race
  test runs on the sandbox's one connection.
