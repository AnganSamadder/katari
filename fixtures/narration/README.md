# The Paper Ferry · 紙の渡し舟

A short original audition scene for Katari. These files contain text and a reference cast. No recordings or paid requests are included.

| Language | First read | Same scene with a bell sentence added |
| --- | --- | --- |
| English | [Original](PaperFerry-en.epub) | [Revised](PaperFerry-en-revised.epub) |
| Japanese | [Original](PaperFerry-ja.epub) | [Revised](PaperFerry-ja-revised.epub) |

## Listen for the moment the voice moves

Mira calls to a ferry across the water. Another person says the same word beside her. The listener should hear that change before the narration identifies the ferryman.

- **Narrator** reads at an unhurried conversational pace. Keep the crossing strange without announcing the twist. Read the text printed on the ticket.
- **Mira** starts loud enough to reach the far bank. Her next question is for someone standing right beside her. Bring the volume down.
- **Ferryman** interrupts gently. Give him a calm, dry delivery close to the listener. His final line should sound like an act of kindness.

Keep the last exchange connected through the narrator’s interruption. No added whispers, music, literal bell sound, or character names. The revised sentence describes a bell and needs only the narrator.

## Run a blind comparison

Use the same text and loudness for three readings in each language. Compare the current Katari baseline, a single expressive narrator, and the directed cast. Randomize the order and hide the casting notes. Use listeners fluent in each language.

1. After one listen without text, ask who said the second “Wait!” or 「待って！」, who read the stamp, and which version they would keep on for an hour.
2. Repeat with Follow enabled. Check that the reader stays on the right sentence through the speaker changes. The Japanese word 提灯 should sound like ちょうちん while the original characters remain visible.
3. Add the revised EPUB using the same cast. Only the new sentence after paragraph four should need text coverage. Log any extra material needed for a natural transition. Listen for a cut, unexpected silence, change in room tone, or different voice.
4. Seek to the final exchange, change speed and return after relaunch. Confirm the new sentence has shifted later timestamps correctly. Repeat offline with the chapter downloaded.

Record the preferred version, speaker mistakes, missing or repeated words, pronunciation errors, audible joins, largest highlight drift and actual provider cost. Keep the best performance for a longer fatigue test. A quality winner still needs to pass the text and timing checks.

[Expected roles](expected-roles.json) gives the hand-labeled answer by paragraph ID, with exact display and spoken strings. The revised version inserts the `bell` paragraph after `p4`. Keep this key out of the director’s input when evaluating automatic attribution. It deliberately omits provider voice IDs so the pilot can audition licensed candidates that are actually available.

On a Mac with the iOS packages resolved, run `KATARI_TEST_MAC_IMPORT=1 npm run ci` from the repository root to include the Swift importer. The test edits temporary copies of the English fixture to check series continuity and filename privacy without contacting a provider.
