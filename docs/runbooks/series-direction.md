# Direct a series on your Mac

Use this workflow when you want the same narrator and recurring characters across volumes. The [personal narration setup](personal-narration.md) covers sign-in, voice access, private backup and importing a recording on iPhone. Run these commands from the project root. The example assumes an English EPUB with an invented term, `nindle`. Substitute the spelling and speaker ID from your guide.

## Inspect the book before recording

```bash
book="$HOME/Downloads/The Paper Ferry, Vol. 1.epub"
voice=scripts/katari-voices
"$voice" guide "$book"
"$voice" prepare "$book"
"$voice" guide "$book" --role narrator
"$voice" estimate "$book" --scope book
```

The first command works offline. It shows the returning cast and expected number of direction requests. Preparation asks for confirmation before sending the title, voice choices and text in sections to OpenAI. It uses the linked ChatGPT plan and Astra by default. Use `--billing api` for separate API billing. A plan failure stops the operation. Before the director sees any book text, Katari checks the roster and plan with ElevenLabs **Voices read** and **User read**. This check also runs when you supply your own roster in `KATARI_VOICES`. No speech is generated.

Katari uses author, language and EPUB series metadata or a volume title. If the match is unclear or two translations need separate casts, pass the same `--series "My English edition"` to every book command in that production. Use `--profile NAME` consistently for a separate local account. The guide stays on this Mac. Only approval promotes the narrator, selected recurring names, performance notes and confirmed series readings. A temporary title or disguise should stay local to a book. Check the names marked **remember** before approval.

Preparation saves each finished section. If a request times out, check provider usage before running `"$voice" reconcile "$book"` and retrying. You can import a private version 1 direction file with `prepare "$book" --seed FILE`. The edition, model, passages, roles and voices must match. An import starts a draft and never replaces an existing guide.

## Replace a retiring voice

ElevenLabs [retires its Default voices on December 31, 2026](https://elevenlabs.io/docs/help-center/product/voices/my-voices/what-are-default-voices). Its Infinity voices have an indefinite notice period. A suggested replacement can sound different. Katari matches provider IDs, keeps old recordings playable and blocks new synthesis with known retiring IDs.

To audition a new cast for an existing guide, use a fresh production name. These commands work offline.

```bash
production="Ferry English Infinity"
"$voice" recast "$book" --series "$production"
"$voice" guide "$book" --series "$production" --role narrator
"$voice" audition "$book" --series "$production" --role narrator --characters 500 --json
```

If the original production was named, add `--from-series "Original name"` to `recast`. Use `--series "$production"` on **every** later command for the new cast, including `prepare` on sequels. The original guide, recordings and approvals stay in place. Even if a sequel changed the series, `recast` copies the saved performance of this approved volume without refreshing it. Recasting stops if the draft exists, a role lacks an exact published mapping or the change would collapse two distinct voices into one.

The draft keeps speaker IDs, portrayals, cues and printed words. A changed voice loses its old tuning and selected take. Its pronunciation fixes become listening candidates. Unchanged speakers keep their settings. Review the new cast in context, especially adjoining replies and names said under pressure.

## Check names, invented words and delivery

```bash
"$voice" guide "$book" --term nindle
"$voice" research "$book" --term nindle --limit 1
"$voice" audition "$book" --term nindle --role narrator --characters 240 --json
"$voice" audition "$book" --term nindle --role narrator --characters 240 --check-only
"$voice" audition "$book" --term nindle --role narrator --characters 240
```

- **Guide** lists exact forms, speakers, counts, short test passages, uncertain speakers and possible misspellings. `--json` includes the full private notes, sources and suggested replacement IDs. Keep its output private. Reading annotations in the EPUB remain the starting point.
- **Research** is optional. It sends the title, language and selected terms to OpenAI web search after confirmation. Choose 1–20 terms per run. Search and model usage may apply. A saved URL must have appeared in the search results. Check the evidence yourself. Research saves suggestions only.
- **Audition** with `--json` is an offline quote. With `--check-only` it checks voice metadata and quota without sending book text. Add `--skip-quota` to check only voice metadata. Neither check proves that synthesis will succeed. Without these flags, Katari asks for a typed confirmation before contacting the speech endpoint. The cap covers 1–5,000 new input characters across the comparison, including cues. Voice rates and currency charges can vary. Check your provider spending controls.
- For an exchange, omit the speaker and term. Use `--role ID --voice NEW_ID` to try a replacement on quiet and expressive lines when available. Use `--role ID --delivery skeptical` to compare delivery alone. Add `--passage N` to select an exact passage. For multiple meanings in one line, use the guide's `--role`, `--passage` and `--occurrence` with `--term`. The guide and `--occurrence` count from one across the original passage, including all speakers.

Use the passage numbers in your guide. The following examples quote the cost of one connected scene and two separate readings of one character.

```bash
"$voice" audition "$book" --passage 22 --through 24 --characters 800 --json
"$voice" audition "$book" --role aya --passage 23 --contrast 41 --characters 800 --json
```

A connected exchange can include up to 32 consecutive passages in one chapter, ten voices and 2,000 tagged characters. It must stay on one side of a silent break. For a contrast, choose a quiet line and a change of mind by the same speaker. Add `--voice NEW_ID` to compare both voices on those same words or `--delivery curious` to test a different performance.

If the guide lists a second unconfirmed spelling, add `--alternative` to a term audition. Both comparisons use the same baseline and reuse verified local samples. Try a full name in a sentence and check other forms of each invented word. A source-language spelling can help without settling how the translation should sound.

Listen to the local WAVs once for the exact words, including short articles, first syllables and endings. Aligned timestamps can still hide an added word. Listen again for stress, pace, signs of fatigue and whether you can tell who replies without seeing a name. Keep the previous take if there is no clear improvement.

```bash
"$voice" pick "$book" --take B --apply once
"$voice" guide "$book" --term nindle
```

Choose the label you actually heard. For a pronunciation comparison, choose `once` (the selected passage or numbered occurrence), `book` or `series`. A pronunciation picked for a speaker stays with that voice. In a manual edit, `occurrence` counts uses in the original passage, or just that speaker’s uses if you specify `roleId`. Omit `--apply` when choosing a delivery or a replacement voice. Katari verifies the chosen line against the proposed change before saving.

If the old voice is retiring or already unavailable, add `--replacement-only` to `audition --role ID --voice NEW_ID`. Katari isolates that speaker’s words from the passage and labels the proposed take A. Listen before using `pick --take A`. [Voice Library access through the API](https://elevenlabs.io/docs/overview/capabilities/voices) requires an eligible paid plan. Check availability with `--check-only` before buying additional credits.

### Optional listening review

```bash
"$voice" review "$book" --billing api --limit 1
```

This reviews the most recently selected comparison or saved scene. The limit counts scenes. Each new scene requires three separate Astra API requests. Katari lists the request count and asks before sending audio, the passage, neighboring text and performance notes. This operation requires API billing. It cannot use plan sign-in. For one scene, `--reference FILE` includes a private mono 24 kHz, 16-bit PCM WAV up to 100 seconds long. Only share material you have permission to send.

Review compares level-matched copies, reverses the candidate order for one listener and checks audible wording, pronunciation, clarity, timing, identity and acting separately. All three listeners must pass every criterion and at least two must prefer the candidate. A fault, uncertain rating or rejection blocks that take. This audition command never changes a choice or generates a retake.

Use a quiet aside, a change of mind and a reply to a second character. A lively solo can still be hard to identify next to a similar voice. Preserve the printed line and the chosen name reading across comparisons. For a [check during recording](personal-narration.md#check-new-audio-automatically), Katari can compare a returning speaker with short examples from the same run. An approved series keeps its exact voice assignments, tuning and pronunciation rules.

## Make a correction

Put edits in a private JSON file owned by your Mac account. For example, this changes a series word and keeps the second occurrence of a homograph unchanged in one passage.

```json
{
  "rules": [
    {"form":"nindle","spoken":"NIN-dull","scope":"series","basis":"reader","mode":"say"},
    {"form":"wind","spoken":"wind","scope":"once","at":23,"occurrence":2,"basis":"reader","mode":"keep"}
  ]
}
```

```bash
edits="$HOME/Downloads/reading-edits.json"
chmod 600 "$edits"
"$voice" revise "$book" --edits "$edits"
"$voice" estimate "$book" --scope book
```

Add `roleId` to narrow a rule to one speaker, and `voiceId` for a workaround specific to that voice. A correction changes the speech input only. The original text and reader positions stay intact. Estimates include neighboring passages when a clean cut is impossible. Changes to phrasing notes alone leave the saved performance intact. Change a delivery cue or audition a different take to hear a change. For advanced edits, see the [edit fields](../../apps/backend/personal/edit.ts) and [guide schema](../../apps/backend/personal/series.ts). A dictionary entry pins both the ElevenLabs dictionary ID and its version. Use one only when it applies to every speaker in that production.

## Try a draft with automatic listening

After preparation, you can have Katari check a recording without approving a permanent series cast. Use the same `--series` name if you chose one during preparation.

```bash
"$voice" estimate "$book" --review-audio --retake-characters 600
"$voice" render "$book" --review-audio --retake-characters 600 \
  --output "$HOME/Downloads/Checked ferry.katariaudio"
```

The estimate runs offline. The recording confirmation ends in `DRAFT` and covers [separately billed listening and private backup](personal-narration.md). The example allows 600 extra speech input characters across the preview for retakes, cues, context and longer spellings in later scenes. The default is zero. Katari stops before recording if the selected draft has uncertain speakers, conflicting identities or an outdated cast.

Katari keeps explicit readings and uses the printed form for ambiguous terms, including recast checks. It flags those occurrences for the listeners. Only an eligible book-wide suggestion can become a numbered retry option. A dictionary disables automatic respelling. A successful pronunciation or delivery correction stays with this draft. Rendering never marks a cast as heard by you or promotes a reading to later volumes.

Repeat the same checked selection to export saved audio without another provider call. Revising or approving the draft changes which recordings match. Check a new estimate before you record again.

## Approve and test a short selection

```bash
"$voice" approve "$book"
"$voice" estimate "$book" --scope preview --from 23
"$voice" render "$book" --scope preview --from 23 --output "$HOME/Downloads/Ferry.katariaudio"
"$voice" listen "$book" --passage 23
```

Approval saves a revision locally. For new Infinity roles without a selected sample, read the listed names and listen before typing the displayed `HEARD … APPROVE …` phrase. That confirmation records your judgment. It cannot verify listening on your behalf. Rendering requires a separate confirmation for provider use and [private backup](private-archive.md) at the configured `KATARI_AUDIOBOOK_URL`. The operator can access that backup. A fully saved selection can be exported offline. **Listen** reopens the matching saved WAV, including any inseparable neighbors, and selects it for optional review. It makes no provider requests. On iPhone open the same EPUB and choose **Premium voice → From Mac → Import recording**.

For the next volume, run `guide` and `prepare` again. Older approved books keep their original decisions. Use `refresh` explicitly to bring newer series choices to an older edition. It preserves unrelated draft readings and shows conflicting choices before applying the approved series version. Review the new draft and estimate before approving. Keep the original exports while comparing versions.

If two people have the same role ID and different recurring names, refresh keeps the local voice and flags the conflict. Approval waits for you to resolve it. Use `revise` with the complete `regulars` list. Omit the local character from that list to keep the voice in this book alone. If both roles really are the same person, include their shared name. Katari checks the approved voice and readings for a newly linked role and shows replacements for confirmation. Explicit changes in the same edit take priority.
