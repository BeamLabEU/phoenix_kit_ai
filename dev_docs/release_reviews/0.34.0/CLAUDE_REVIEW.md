# Release review: 0.34.0

Reviewed 2026-12-28 by Claude: everything since `v0.33.0` (`v0.33.0..9cb8cd5`),
before the release. The fixes are in the release commit, not in commits of
their own. Nothing was published.

Read in the code and covered by tests with stubbed providers. **Not done:** no
browser, no real provider and no real microphone were used, so the JavaScript
changes (13, 14) were run against a stand-in page only.

## Fixed

### BUG - MEDIUM

1. **A chat could move to another provider by itself.** The header's picker had
   no option for an endpoint that was switched off or deleted, so the browser
   submitted the first one with the next keystroke (`web/lab.ex`
   `source_select/1`). It now keeps the value as "No longer available".
2. **"Make it yellow" lost the picture** once a reply in words came between
   (`experiments.ex` `last_pictures/2` read only the last reply).
3. **An Owner saw an empty panel for another person's live call**
   (`web/live_talk.ex` `load_item/1`).
4. **A cough shifted every later clip of a live call to the wrong message.**
   Speech without words now arrives as `{:heard, ""}` and its recording is dropped.
5. **A dropped live call went on without its instructions, and was billed.** The
   client library reconnects to a new session; the call now ends
   (`realtime/talk.ex`).
6. **A chat's title could be erased or put back** by typing in another box
   (`web/lab_chat.ex`).
7. **A file alone was sent with an empty text part**, which Anthropic refuses.
8. **"Cost not counted" on speech endpoints whose cost is known**
   (`cost_counted?/1`).
9. **Speech-only endpoints were offered for chat and vision tasks**
   (`tasks.ex` `fitness/2`).
10. **A model without a priced call had 30 days of the journal read on every
    call**, under the per-person lock (`reservations.ex`).
11. **Fallbacks and retries lost the first answer or error**: a retired fallback
    ended the chat node's step for good, and a failed vision retry replaced the
    empty answer the fallback models are for.
12. **Criteria with Cyrillic or Chinese names collided** on an empty key, and a
    name that is no text raised (`judging.ex`).

### BUG - LOW

13. The live call's microphone stayed on after the page lost its connection.
14. The "read aloud" button forgot it was speaking when a reply arrived.
15. The person's audio could reach a crash report when the socket was gone.
16. A speech stream that broke halfway was kept as a complete clip.
17. One deleted attachment ended a chat for good.
18. An interrupted chat message showed no reason.
19. An embedding answer without a vector was an empty success; a blank prompt was
    sent and paid for; a storage outage ended an automation step for good.
20. Vision on Bedrock's Converse API sent the same refused request twice.
21. OpenAI's voices were offered for, and sent to, an ElevenLabs reader.
22. Usage's live refresh read every loaded page again without a limit (now 25).
23. Upload errors were not shown in the chat and were raw atoms in One-shot.
24. A live call could not be deleted from its page.

## Left as they are

- **NITPICK** Messages the Lab stores ("Doesn't take audio", "No answer") are
  English in every language, and its durations bypass `PhoenixKitAI.Numbers`.
- **NITPICK** AI → Reviews reads whole payloads on each reload.
- Not known: whether OpenRouter's `ignore` accepts a provider's display name,
  which is what `retry_on:` sends.

## For the maintainer to decide

1. Any holder of `ai` can call any model straight through a connection from the
   Lab, without `ai.manage_endpoints` (from PR #70).
2. The Lab's history is kept even with `capture_request_content` off, and no
   retention period covers it (from PR #70). The changelog says so in bold.
3. `jason` was declared optional in 6270f79 and is gone since 89fcfed ("Lib
   upgrades"). `Endpoint` and `Prompt` derive `Jason.Encoder` when it is loaded
   at compile time, and today it is, through `req`. The declaration is what
   guarantees that order should `req` drop it. Was removing it meant?
4. Finding 9 is a behaviour change: a task that has needs *and* should speak
   cannot pick an ElevenLabs endpoint. No task in this repo does.
