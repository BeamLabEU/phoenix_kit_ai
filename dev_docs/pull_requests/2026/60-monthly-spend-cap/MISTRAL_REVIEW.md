# PR #60: Add a site-wide monthly spend cap (ai_monthly_cap) — Mistral review

Merge `b6071be`. Reviewed against current main (`a283eb5` + this sweep's fixes);
the first pass was a read-only subagent read of current main, every candidate
finding verified here against the producing and consuming code. Prior docs
(`CLAUDE_REVIEW.md`, `FOLLOW_UP.md`) were read first; their items are not
re-reported.

## Findings and resolutions

**FIXED — a set-but-unparsable cap was silently no cap for every scope but
`:global_month`** (`budget.ex` `limits/0` called `log_unparsable/2` only for
the monthly scope; `money_limit/2` read a garbage `ai_daily_cap` as `0` with
no log). Introduced by this PR's own review-fix round (`a9a59d9` added the
warning for the new scope only). Now `money_limit/3` warns for every money
scope exactly when the value fails open (unparsable and no legacy key behind
it); the `:unmigrated` case still refuses without a misleading warning.
Test: `budget_cache_test.exs` "a daily cap that is set but not a number is
said so".

**FIXED — the month-scan lease was released before the new sum was stored**
(`cache_write/4` deleted `:month_scanning` and only then inserted the sum; a
caller arriving in between found the old expired entry, took the lease and
scanned the month a second time). The lease is now released last. Bounded and
self-correcting before (the `scanned_at` guard keeps the newest sum); no
deterministic test for the race window — the reorder is the fix.

**FIXED — the admission lock and the cap disagreed on who a call is**
(`lock_key/2` keyed on a format-valid `user_uuid:` even when it names no
user, while `who/2` counts that call under its `subject_key:`; two call
shapes of one visitor took different `:global.trans` locks and could both
pass the subject cap). `lock_key/2` now derives from `who/1`, so lock, cap
and reservations always agree. Also found independently in the #68 and #70
reviews. Test: `budget_cache_test.exs` "the admission lock keys on the
identity the cap counts".

**RECORDED, not fixed — the CHANGELOG misdocuments the near-cap cache.**
The 0.28.0 entry says the month's sum is "read on every check from the warn
percent up"; the code uses a fixed 90%-of-cap line with a 2 s TTL
(`@month_zone_percent`, `@month_zone_ttl_ms`), which the guide states
correctly. Left untouched here: CHANGELOG edits belong to the release commit.

**RECORDED, not fixed — a negative cap reads as `0` (no cap) silently.**
Same fail-open class as the unparsable case; warning on it would need new
message wording and a translation pass.

## Checked and clean

Money/Decimal handling (integer/float refusal, NaN/Infinity, `Money.sum`);
the month window and site-zone reading (bad zone reads as UTC, cannot raise);
cache TTL zones, lease takeover, failure backoff, last-good-sum, stale-sum
notice throttle; one clock for the check and the refusal event; every
consumer of `:global_month` (errors, guard events, vision batch, translation
worker, reservations, retention floor); PII in the new log lines (phash, never
the value); gettext backend ordering; the prior review's items verified fixed.
