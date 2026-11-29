# PR #67 — Content-Security-Policy lint and the module under a nonce policy

**Reviewer:** Claude (Opus 5.5) · **Date:** 2026-11-29 · **Verdict:** approve; no findings above a nitpick

Merged into `main` as 30880ed, together with the follow-up that tightened the lint after
[Codex's review](CODEX_REVIEW.md).

The PR does two things:

- It adds `test/csp_inline_tags_test.exs`, a source lint for what the module ships:
  - the `<script>` / `<style>` openings in `lib/`;
  - inline event handlers and `javascript:` URLs;
  - direct calls to core's `PhoenixKitWeb.CSP`;
  - in the prebuilt bundle, script or style elements it creates and strings it evaluates.
- It documents the module under a host policy that allows inline code by nonce only (the AGENTS.md section
  "Content-Security-Policy").

## Checked and fine

- **No inline styles, no handlers.** `grep` finds no `style="…"` and no `style={…}` in `lib/`, and the lint finds
  no handler. The bundle's one `innerHTML` (`XaiVoiceStream.renderStatus/0`) is static markup. It binds its click
  with `addEventListener`, so a nonce policy does not affect it. The hooks set `style.display` through the CSSOM,
  which `style-src` does not block.
- **Attribute parsing.** The lint skips a quoted attribute value as a unit, so a value containing `src=` cannot
  authorise a tag. The exemptions are tied to the element and the attribute. The positive and negative cases are
  pinned, case-insensitive.
- **The feature-detecting helper rule.** Core 3.10's `PhoenixKitWeb.CSP` exists, and the floor 3.5.0 predates it.
  So a direct call would not compile against the floor, and the rule that only `lib/phoenix_kit_ai/web/csp.ex`
  may name core's module is the right one. Note that core's `nonce/1` takes a kind (`:script` / `:style`).
  The helper the lint expects (`CSP.nonce(assigns)`) is this module's own wrapper and does not exist yet.
- **The bundle checks are scoped.** They run within each declared bundle (a 7-line window). The "scanned bundles
  are what `js_sources/0` declares" and "the only JS shipped" tests keep the list honest.

## NITPICK — `in_heex?/2` can flag a nonce after a closed heredoc (recorded)

`in_heex?/2` takes the nearest `"""` above the line. Below a closed `~H` heredoc, that is the closing line, which
is not `~H"""`, so a correct `nonce={…}` outside any heredoc would be reported. That direction is safe (a false
positive), and no file has a nonce today. Left as is.

## Positive observations

- The lint pins its own patterns ("the handler pattern matches what it is meant to"). A future edit that
  loosens a regex fails a test instead of passing silently.
- The CSP notes list the sources the Playground needs beyond scripts and styles: `img-src data:` / `blob:` and
  `media-src data:`. A host would otherwise find these one broken preview at a time.

## Summary

| Area | Assessment |
|---|---|
| Code quality | Clear, self-testing lint |
| Security | Guards the module's own CSP surface; a host's whole policy still needs a host test (as Codex noted) |
| Test coverage | Positive and negative cases for every rule |
| Consistency | Matches core's lint and the AGENTS.md hook rules |

**Verdict:** approve.
