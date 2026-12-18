# Make a private audiobook on your Mac

Use an eligible ChatGPT plan or your own OpenAI API billing for casting and direction. ElevenLabs supplies the voices and bills separately. The Mac saves a recording you can import into Katari on iPhone. You pay the providers directly. New recordings include a [private backup in Convex](private-archive.md). The Mac can estimate and re-export saved audio offline.

For recurring characters, invented vocabulary and short listening comparisons, use the [series direction workflow](series-direction.md) after setup. Prepare the first volume before recording so later books can reuse the same cast.

## Start offline

On a Mac with Node.js 24, npm and Xcode, open the project in Xcode once and resolve its Swift packages. The Mac importer builds from the same EPUB code as the iPhone app and uses its pinned Readium ZIPFoundation revision. In Terminal, run these commands from the repository root. Replace the example path with your own unencrypted, reflowable EPUB.

```bash
npm ci
book="$HOME/Downloads/Example.epub"
scripts/katari-voices estimate "$book"
scripts/katari-voices estimate "$book" --scope book
```

An estimate reads the book locally. The default preview looks for prose and dialogue in the same chapter. Use `--scope chapter --from 40` for the chapter containing passage 40 or `--scope preview --from 40` to start there. Passage numbers start at one. Add `--json` for counts without excerpts.

The [ElevenAPI estimate](https://elevenlabs.io/pricing/api) counts spoken Unicode scalars, models optional delivery cues and shows a separate scenario for adjacent context. Voice multipliers, retries and taxes can change the bill. The optional API estimate uses the real request templates, a sample cast and sample responses. It approximates tokens with `o200k_base` and assumes 256, 768 or 1,536 reasoning tokens per scene with four times as many for casting. Set any spending caps with the providers.

## Choose how to pay for direction

**ChatGPT** is the default. Run `scripts/katari-voices login`, choose your account in the browser and grant plan usage. Run `scripts/katari-voices models` to see which supported models that account lists. Katari defaults to GPT-6.3 Astra. Pass `--model gpt-6.2-sol` to choose Sol explicitly. A missing model or plan limit stops the request. Katari never switches accounts or billing methods on its own.

Plan use shares [ChatGPT limits](https://help.openai.com/en/articles/20001542-using-your-chatgpt-plan-in-other-apps-and-sites). Check [Settings → Usage](https://chatgpt.com/settings/usage) and disable extra credit spending to stay within the allowance. This is a [local personal integration](https://developers.openai.com/siwc/token-sharing-open-source). Review [OpenAI’s separate eligibility process](https://openai.com/form/sign-in-with-chatgpt-interest/) before offering plan use through a paid or hosted product.

**OpenAI API** is an explicit alternative. Choose `--billing api` on each estimate, check or render. The API uses [separate billing](https://platform.openai.com/settings/organization/billing/overview). Your [project key](https://platform.openai.com/api-keys) needs Models read and Responses write for a recording. Check model availability with `scripts/katari-voices models --billing api`. Enter keys only at the hidden prompt. The tool also recognizes `OPENAI_API_KEY` in API mode and `ELEVENLABS_API_KEY` for voice checks and recording. Keep personal keys out of source control, shell history and the iPhone app.

## Check voices without recording

1. In ElevenLabs, open **MCP and API → [API Keys](https://elevenlabs.io/app/developers/api-keys) → Create Key**. Turn on **Restrict Key**, set a short expiry such as 15 minutes and select **Voices → Read**. Leave **User**, **Text to Speech** and all other permissions off.
2. Run `scripts/katari-voices voices --skip-quota` to list the English candidate count, or `scripts/katari-voices check "$book" --skip-quota` to check the selected model and voices for the book. Paste the key at the hidden prompt. Neither command sends book text. Check your plan and remaining balance under [Subscription → ElevenAPI → Billing](https://elevenlabs.io/app/subscription/api). Omitting `--skip-quota` also checks the subscription through the API and needs User read permission. If the dashboard only offers **User → Access**, keep it off for this check.
3. For new casts, Katari looks for published [Infinity voice IDs](https://elevenlabs.io/docs/help-center/product/voices/my-voices/what-are-default-voices) in My Voices. Add the exact voices you want to try. Checks with `--skip-quota` report metadata only. The Mac checks the plan before synthesis and rejects legacy voices or a scheduled removal. For a saved cast, [draft a separate replacement](series-direction.md#replace-a-retiring-voice) to preserve the original. To set an approved roster, use the same `KATARI_VOICES` format as the [managed service](audiobooks.md). A single voice cannot give each character a distinct sound. A listing alone cannot establish that a voice supports [timed dialogue](https://elevenlabs.io/docs/api-reference/text-to-dialogue/convert-with-timestamps), your language or your plan. [Voice Library voices](https://elevenlabs.io/docs/overview/capabilities/voices) require a paid plan for API use. [Prepaid top-ups](https://elevenlabs.io/docs/overview/administration/pay-as-you-go) add funds only.

**Stop here for a no-spend check.** Before recording, confirm rights to process the selected text and use the voices, including the [ElevenAPI terms](https://elevenlabs.io/elevenapi-terms) and [use policy](https://elevenlabs.io/use-policy). Keep recordings private. A reader’s possession of an EPUB does not by itself establish distribution rights. Katari blocks transfers to other readers.

## Record and listen

Check which service will store the backup. Set `KATARI_AUDIOBOOK_URL` to the HTTPS origin of the [configured archive](private-archive.md#configure-a-development-deployment). If the environment variable is absent, the launcher looks in `apps/ios/Config/Local.xcconfig` and then in the older `Config/Local.xcconfig`. An empty app setting disables the fallback. Run `scripts/katari-voices archive-list` to check the connection without using either provider.

Once ready to use credits, create a separate restricted ElevenLabs key for **Voices → Read**, **Text to Speech** and the User permission needed to read the subscription. Review the scope before granting it if the dashboard groups User permissions under **Access**. Recording always checks the balance. Set a small key limit and check the workspace’s payment settings. For a one-time top-up, check **Edit → Disable auto top-up** before confirming. Start with a preview.

```bash
scripts/katari-voices render "$book" --output "$HOME/Downloads/Preview.katariaudio"
```

Review the range, model, billing source and estimate. Press Return to cancel. Typing the exact approval phrase allows provider usage and private backup of the selection, including reused clips and partial work. Katari’s operator can access that backup. OpenAI receives the book title and selected excerpts for casting, then scenes with their context and voice choices. ElevenLabs receives spoken passages with delivery cues and nearby context. Each recording uses the EPUB’s spoken text, including ruby readings. The model assigns speakers without replacing that text.

Save the file privately in Files. On iPhone, open the **same EPUB**, then **Premium voice → Import recording**. Katari checks the edition, passage hashes, audio and timing before saving the recording for offline use. Keep the original in Files if you might remove the book or clear downloads.

## Add chapters to an existing recording

In **Import recording**, select one or more chapter files. Katari plays consecutive files with matching voices as one audiobook, even if you imported them out of order. A complete chapter takes priority over shorter previews it covers. Expand **Imported files** to see which ones play or remove an individual copy from this device. A gap, a partial overlap, or a conflicting voice can leave separate recordings.

Drag the slider to preview the text, then lift your finger to seek. Tap **Chapter** between the times to switch to **Passage** or **Book**. For a partial book, **Recording** covers all the available audio in that recording. The choice stays in effect until you change it.

To record only the next chapter, estimate with `--scope chapter --from N`. Use its first passage number for `N`. Review the range before you render. Importing a file on iPhone does not add it to the online service or a new Mac’s recording history. The iPhone warns before approving a paid selection that overlaps an imported file.

To make one portable file on the Mac from chapters you already have, run the following command. It works offline and uses no provider credits.

```bash
scripts/katari-voices combine "$book" Chapter1.katariaudio Chapter2.katariaudio --output Volume.katariaudio
```

Add more input files before `--output` as needed. Use the same EPUB, director model and cast. Katari copies whole audio parts with their original timing, skips covered excerpts and keeps the input files. It stops if filling a gap or resolving an overlap would require cutting a scene. Give the output a new filename. Keep the combined audio under 3 GB.

## Check new audio automatically

Start with a preview. Add `--review-audio` to have three Astra listeners check each new scene. The [ChatGPT sign-in preview](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations) supports text direction but excludes audio inputs. Listening needs a separate OpenAI API key even with ChatGPT direction. Keep the key private and enter it at the hidden prompt or use `OPENAI_API_KEY`.

```bash
scripts/katari-voices estimate "$book" --review-audio --retake-characters 600
scripts/katari-voices check "$book" --review-audio --retake-characters 600
scripts/katari-voices render "$book" --review-audio --retake-characters 600 \
  --output "$HOME/Downloads/Checked preview.katariaudio"
```

Estimate works offline. Check queries model access, voices and balance. Only the last command asks for recording approval. A check can confirm that the model is listed. It cannot establish that a paid audio request will succeed.

For a fresh book, the director proposes readings for names and invented terms. Katari tries the printed words first. Two listeners must agree on the same word and speaker before a pronunciation retake. All three must accept the result and at least two must prefer it. The estimate includes previously accepted spellings and the new listener instructions. If the speaker is still unknown, the maximum allows for the longest saved reading of each term. A pronunciation retake shares the same allowance as an acting correction.

For a [prepared series draft](series-direction.md#try-a-draft-with-automatic-listening), the same flag offers a checked recording without approving the series. A confirmation ending in `DRAFT` authorizes just this recording and its backup. Include the same `--series` name on each command for a named production.

The extra ElevenLabs allowance defaults to zero. The example permits up to 600 additional input characters across the run. It covers retakes, their delivery cues and neighboring text, and any longer spellings the listeners select for later scenes. For example, if a retry takes 120 characters and the new pronunciation adds two characters in ten later lines, Katari reserves 140 characters before ordering the retry. When later speakers are unknown, it allows for every matching occurrence. It stops if the allowance is too small or a later request would exceed the speech limit.

No scene gets more than one retake. The allowance does not limit API listening fees. Keep provider spending limits separate. A new character may also get a local pitch or pace adjustment. The second comparison uses three additional listening requests even for a local change. A retake keeps every word. An approved series also keeps its voices, cues, pronunciations and pauses.

The [Astra estimate](https://developers.openai.com/api/docs/models/gpt-6.3-astra) counts the listening instructions, response schema and scene description. It models 768 output tokens per listener, including reasoning, and up to 2,048 in the request. It assumes 900 spoken characters a minute or 320 for Japanese, Chinese and Korean, and [1,200 billable input tokens per audio minute](https://developers.openai.com/api/docs/guides/audio-understanding). It uses $8 per million input tokens and $40 per million output tokens. Actual speech rate, example clips, extra comparisons, reasoning length, cache pricing and plan rates can change the bill.

If the listeners cannot agree, the Mac keeps the take out of exports and backups. After checking usage, run `scripts/katari-voices reconcile "$book"` with the same profile and series. Choose `CHECKED` to keep the held take, then run the same reviewed selection again. The same short voice examples accompany a resumed check. If both takes were already recorded, only the comparison runs again. If the retake response was lost, `CHECKED` can recheck the original but cannot submit the retake again. Choose `DISCARD` only if you want to release the hold and allow a fresh recording on the next approval. Reconciliation itself never spends credits.

## Manage your backups

Run these commands under the same Mac profile and archive origin you used for recording. Append `--profile NAME` if you used a named profile. Replace `UUID` with the identifier from the list or a pending upload message.

```bash
scripts/katari-voices archive-list
scripts/katari-voices archive-saved "$book"
scripts/katari-voices archive-retry
scripts/katari-voices archive-restore UUID
scripts/katari-voices archive-delete UUID
```

For earlier recordings, `archive-saved` offers to back up all unqueued takes from the selected EPUB edition. It shows the clip count and destination before asking for approval. Older indexes do not identify the original director model, so the archive labels it `unknown`.

A failed upload leaves a pending entry on this Mac. Even offline, `archive-list` prints pending IDs before reporting that it cannot reach the server. Retry sends saved clips without calling the AI providers. If a file or recording index is damaged, Katari reports it and continues with the other clips.

Use `archive-delete` while connected to remove a backup and cancel its pending uploads. Katari checks the original service and profile first. It keeps the local library and exports. Deleting local files does not remove a backup.

If an audio file is missing, `archive-restore` checks the backup against the local index and recovers the missing clips. Keep the profile key and recording index. Restore skips damaged local files and gaps in the backup, then reports how many it skipped. Once the files are back, re-export the selection as usual.

## Resume or change editions

- After a preview, repeat the estimate with `--scope book`. A second render with a new output name and the same scope reuses verified audio. Identical passages reuse a take only when the speaker context and measured cuts still fit. A revised EPUB needs its own export. Katari can find strong text matches across title or author changes within one profile and language.
- If a provider request ends ambiguously, check both usage dashboards. Run `scripts/katari-voices reconcile "$book"` after checking. This clears the local hold without submitting anything. Re-estimate before resuming. Re-exporting a fully saved selection requires no provider access.
- Use `--profile NAME` consistently to separate local accounts and recordings. Run `scripts/katari-voices status` to check sign-in or `scripts/katari-voices logout` to disconnect the selected profile. Sign-out leaves the audio library intact.
- The Mac stores account grants, voice assignments, hashes, timing and audio in owner-only files under `~/Library/Application Support/Katari Narration`. Protect this folder and its backups. Exports contain audio, character names and aliases, voice labels and fingerprints, passage hashes and timing. They contain no provider credentials or copy of the EPUB. A complete recording can use substantial disk space. The iPhone accepts up to 3 GB of saved audio by default. Choose chapters for a longer book.
