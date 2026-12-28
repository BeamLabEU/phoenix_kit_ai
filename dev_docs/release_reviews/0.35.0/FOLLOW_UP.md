# Release 0.35.0 follow-up

Triaged 2026-12-28. `CLAUDE_REVIEW.md` fixed its own findings in `b33aedc`. The findings of
`MISTRAL_REVIEW.md`, each checked against the code:

1. **Transcribe help text** (fixed in `2ad51a8`): right about Z.ai, wrong about Anthropic. No Anthropic
   model takes audio (`Capabilities` says `audio_input: :no`), so Transcribe refuses it before the
   setting matters. The text now names OpenRouter, DeepSeek and Z.ai.
2. **Rotation test depending on row order** (fixed in `2ad51a8`): confirmed. `inserted_at` holds whole
   seconds, so rows of one test tie; the answer's own row is the right one to read.
3. **A gateway that is not OpenRouter but names a `provider`** would be asked, and paid, again: right,
   and open. No such gateway is known.
4. **Effort on DeepSeek's own API, and a form note for DeepSeek and Z.ai**: right, older than this
   release, and open. The effort needs a try against the real API first.
