# PR #64: Put the AI translate button at the end of the language tab row — Mistral review

Merge `b5f9403`. Reviewed against current main.

## Findings

None.

## Checked

- The progress/hint row's new `:if` uses the same `progress_visible?/1` /
  `hint_visible?/1` predicates the components themselves gate on, so the row
  appears exactly when its content would; the finished bar still stays until
  the host clears the status.
- The button keeps its own `button_visible?/1` gate (enabled + a toggle
  event); an enabled config without a toggle event renders an empty
  `shrink-0` wrapper that collapses in the flex row — cosmetic only.
- The outer render condition (AI enabled + multilang + two or more languages)
  is unchanged from the old row, and the else branch renders core's tabs with
  `class={@class}` exactly as before; in the AI branch `class` moves to the
  wrapper as the attr doc now describes.
- No inline scripts or handlers introduced; the arbitrary Tailwind variant
  lives in a `~H` template like every other component class.
