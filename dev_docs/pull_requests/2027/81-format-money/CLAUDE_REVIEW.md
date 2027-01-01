# PR #81 review

- Reviewer: Claude Opus 5.6
- PR: "Use core's format_money for costs", by mdon
- Date: 2027-01-01
- Reviewed at: 82c4657, open when reviewed

## Notes

Read: the whole diff, `Number.format_money/3` in core's open PR (BeamLabEU/phoenix_kit#1173, 4efc7c803), and
every other place in `lib/` that writes a dollar sign.

"Fixed on the branch" means the commit "Fix what the review of PR #81 found" on the local branch
`review-pr-81`, not on `main`: the PR cannot be merged yet. "Fixed on main" is the commit "Fix the live call
panel turning English once it connects".

Tested with the fixes, against core at #1173: 7 doctests, 3331 tests, 0 failures (7 excluded), the
`:needs_unreleased_core` ones included; credo clean. Dialyzer ran in the test environment: nothing in `lib/`
beyond the 8 warnings skipped on `main` too, and 15 in `test/support`, which the normal run does not cover.
`main` with its fix, against core 3.15.0: 7 doctests, 3328 tests, 0 failures (7 excluded), `mix precommit`
clean. The four failures in `usage_retention_test.exs` the PR mentions are gone: `main` fixed them in 0.36.0.
Nothing was tried in a browser.

## Overall assessment

**Good change, but do not merge before the core release that carries phoenix_kit#1173.** Risk once core is
out: low, it only changes how costs are written.

## High

### BUG - HIGH — The floor stays at a core that lacks the function — open, waits for core

`mix.exs` still allows `>= 3.15.0`, and 3.15.0, the newest release on Hex, has no `format_money/3`. On it the
Lab, the Usage and Endpoints tabs and the recommendations would raise `UndefinedFunctionError` as soon as
they show a cost. The PR says so itself. In the merge:

- raise the floor in `mix.exs` and AGENTS.md to the release that has the function, and update the lock;
- remove the `:needs_unreleased_core` tag from `request_test.exs` and its lines from `test_helper.exs`. Left
  in, the new tests never run.

## Medium

### BUG - MEDIUM — The live call's cost would stay in English — fixed on main

`LiveTalk` is a nested view (`live_render/3`) with a process of its own, and core's `on_mount` sets the
locale only in the page's process. `locale: :current` there is always the default language. The bug is older
than the PR and wider than the cost: every text of the call panel turned English once it connected.
`LabLive` now passes its locales in the session and `LiveTalk.mount/3` puts them. The new test in
`lab_live_test.exs` fails without the fix.

### BUG - MEDIUM — Some dollar labels were left in the English form — fixed on the branch

The PR leaves `GuardEvents` alone because it writes "log and event text". `format_usd/1` also fills form
fields and must stay plain, but `format_amount/2` is shown to people: the amounts on AI → Tasks, and the
limit notifications, which are already built in the recipient's language. Two more were not mentioned: the
prices per 1M tokens on the endpoint form (`format_price/1`) and the smallest amounts, written as a fixed
`< $0.00001` in the Lab and `<$0.000000000000000001` in the recommendations. So an Estonian page mixed
`1 234,50 $` with `$1234.50`. All of them go through `format_money/3` now, and the counts in
`format_amount/2` through `Number.format/2`.

`Budget`'s `show/1` only writes the log, so it is right to leave it.

## Low

### IMPROVEMENT - MEDIUM — The same label three times — fixed on the branch

`lab_chat.ex`, `live_talk.ex` and `experiments.ex` each had their own copy of the same call, and they
differed: One-shot showed a very small cost as `$0`, the other two as `< $0.00001`. There is one
`Web.Lab.money/1` now, and One-shot shows `< $0.00001` too.

### NITPICK — AGENTS.md said the opposite — fixed on the branch

"Dollar amounts keep their point" was the written rule. It now says what goes through `format_money/3` and
what stays a plain string.

### NITPICK — English does change a little — nothing to fix

The PR says nothing changes in English. Amounts from a thousand up now have a comma: `$1234.50` is
`$1,234.50`. That is better, but it belongs in the CHANGELOG.

## What is good

- The precision steps of `format_cost/1` are kept, down to the 18 places of the column.
- The dependency on core is stated, and the new tests are tagged instead of failing silently.
