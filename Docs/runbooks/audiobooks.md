# Audiobooks in Katari

For a private recording with your ChatGPT plan or personal OpenAI API key, use the [Mac companion](personal-narration.md). This guide covers the managed service.

In **Listen** or the reader, open **Premium voice**. New books start in personal-key mode. Choose **Audiobook** for the managed service or to import a recording from the Mac. Books with a saved audiobook open there directly.

Choose **Preview**, **Chapter** or **Book**, then tap **Check for audio**. The range stays fixed while playback advances. The reader can replay their own matching audio for free. For gaps, the reader sees a maximum price and approves the upload before work begins.

Use **Preview** to audition a cast before ordering the rest. It starts at the current passage and ends within the chapter, at up to 16 passages or about 540 spoken characters. It always includes the first complete passage. **Chapter** covers the whole current chapter. Readers can download their own recordings. The [private archive](private-archive.md) keeps the completed parts of each order, including interrupted orders.

## Try it without spending money

- Run Debug with `--audiobook-qa`. Add `--qa-audiobook-catalog` to simulate a legacy catalog response. The local fixture makes silent, timed WAV files. It cannot assess voice quality. Debug and ReleaseQA never contact the managed service. Release needs a service URL to create a recording. Device speech and playback of saved audio work without one.
- Run the Core plan's `AudiobookScreenTests` in a disposable installation. The tests import the demo, go through Listen and exercise approval, saving a preview, the absence of a sharing option, playback and expiry of simulated legacy access. The Japanese import test also follows a timed recording across a ruby annotation and a passage boundary. They reset the app's test library.
- From `Backend/`, run `npm ci`, `npm run check`, then `npm test`. The tests use isolated Convex state, stub provider responses and test signed-purchase handling without a live store. To run the backend locally, start `CONVEX_AGENT_MODE=anonymous npx convex dev` in a checkout with no linked deployment. Leave generation disabled.
- Use the original [Paper Ferry auditions](../../Fixtures/narration/README.md) for a paid listening test. Each language has an original and a revision. Compare the cast, attribution, ruby readings, joins and Follow position. A silent test or a valid timeline cannot establish how it sounds.

## Check new recordings before playback

Listening is off by default. To run a pilot, set `KATARI_AUDIO_REVIEW=true` with a positive `KATARI_DAILY_SCENES` and confirm the operator's OpenAI API project can use [Astra audio input](https://developers.openai.com/api/docs/guides/audio-understanding). Use the same production controls below. A missing daily limit disables reviewed generation. The daily limit counts both first attempts and retakes. It does not cap dollars or the number of listening requests.

A paid quote shows that OpenAI will receive the new audio and text. The reader approves once. The client returns the offered review version with the price. Refresh the quote if consent is missing or the configuration changes. Saved audio and silent breaks never require listening.

Each new scene goes to three separate Astra requests with different listening priorities. They check words, pronunciations, timing, clarity, speaker identity and acting. Where a recent checked scene in this order has short, isolated turns, the listeners must match up to two of them by ear. An incorrect match, a defect or an uncertain rating blocks that candidate. Two listeners must also prefer it.

The director looks for names and invented terms in context. Katari starts with the printed words and any previously accepted readings. For a pronunciation retake, two listeners must flag the same word for the same speaker and agree on a numbered alternative. They cannot add words or write a new script. A natural first reading also counts as a decision. Katari remembers the result for that role in compatible recordings of the same work. Another character can use a different reading.

Each scene gets at most one correction. It can be a pronunciation retake, a new performance of the same words or a local pitch and pace adjustment for a new character. A second panel hears both takes at matched levels in different orders. Only a clear improvement that passes every check can replace the first take. The operator covers the extra calls. The reader pays once for each completed new passage.

Katari checks the final audio after voice adjustments. It verifies the passage order, safe edit boundaries and audible signal between successive playback positions. The start frames used for this check go to the phone with the audio. A respelling changes neither the reader's EPUB anchors nor the text used to calculate the price. These checks cannot verify a particular phone's audio route or how its reader view scrolls.

A failed comparison stops the order with `quality_hold`. Partial or malformed responses cannot approve audio. A provider interruption may report an unknown outcome. Verify usage before trying again. Previously completed passages remain available. Check a preview and the provider receipts before committing to a long selection.

## Enable a bounded pilot

Use a separate Convex deployment for each store environment. Configure the backend from `Backend/` using the [Convex deployment workflow](https://docs.convex.dev/production/overview). Put secrets in Convex environment variables. Keep them out of the iOS app, source control and logs.

1. Confirm the agreement covers Katari's use of provider APIs, input material, chosen voices, storage and playback. [ElevenLabs' policy, section 12](https://elevenlabs.io/use-policy) restricts development of competing services. Check this scope against the reader product before sending content. The [dialogue terms](https://elevenlabs.io/docs/overview/capabilities/text-to-dialogue) also address paid usage and input rights.
2. Set `OPENAI_API_KEY`, `ELEVENLABS_API_KEY` and `KATARI_VOICES`. Use a JSON array of up to 64 approved records. Each needs a real `voiceId`, a short distinct `style` describing tone and register, and a `language` such as `en`, `ja` or `*`. Check the voices support [timed dialogue](https://elevenlabs.io/docs/api-reference/text-to-dialogue/convert-with-timestamps) with `eleven_v4` and `pcm_24000`. Prefer [Infinity voices](https://elevenlabs.io/docs/help-center/product/voices/my-voices/what-are-default-voices) after auditioning your exact material. The managed service filters known retiring IDs and stops if a request still contains one. Review availability and license terms when updating the roster. Never silently repoint a published role to another voice.
3. Set `KATARI_DAILY_SCENES` to a small positive integer. The deployment counts attempts to generate a scene per UTC day, including failures. Set provider budget controls separately. One scene may require casting, direction and synthesis. A scene cap cannot guarantee a dollar limit.
4. In the ignored `Config/Local.xcconfig` or the build settings for a **Release** pilot, set the HTTPS origin of the Convex HTTP actions. In xcconfig syntax, use `KATARI_AUDIOBOOK_URL = https:/$()/YOUR-DEPLOYMENT.convex.site`. Supply only the origin, without a path. A URL change selects a separate account and cache.
5. For a pilot leave `APPLE_ENVIRONMENT` unset. Set `TEST_CREDIT_CAP` to the lifetime grant ceiling per account. Copy the account ID from **Audiobook account**. From the intended development deployment run `npx convex run credits:grant '{"owner":"ACCOUNT_ID","key":"paper-ferry-1","amount":1000}'`. The same key and amount are idempotent. Grants are disabled in Production.
6. Set `KATARI_GENERATION_ENABLED=true` when ready to spend. Import an original audition, check the estimate and approve a preview. Check actual provider usage and the balance before extending the pilot. Disable the flag to block new synthesis. In-flight calls may still incur charges.

The managed director uses OpenAI API billing. [GPT-6.3 Astra](https://developers.openai.com/api/docs/models/gpt-6.3-astra) is the default. GPT-6.2 Sol is selectable. The managed service never receives a reader's ChatGPT login or plan credentials.

## What gets recorded

- A lookup sends the selection's language, model, optional narrator, chapter boundaries, a title/author fingerprint and ordered SHA-256 digests with spoken scalar counts. Fingerprints can identify a book. No prose goes to an AI provider for a lookup or a full match.
- Only the reader's own recordings enter matching. Neighboring passage fingerprints can find a revised edition even when metadata changed. Exact spoken text, cast compatibility, attribution context and measured quiet boundaries determine reuse. A changed attribution or a cut through speech can require a longer replacement. The quote includes that work.
- The approved order sends a title and missing spoken text, with at most one adjacent passage on each side for context inside a chapter. The server rechecks the quote and content hashes. It may reserve one credit per new Unicode scalar. Standalone scene dividers become timed pauses and cost zero. Provider pricing, voice multipliers, delivery tags, model tokens and hosting are separate operating costs.
- The director samples across the approved text. It chooses roles, aliases, approved voices and restrained delivery using span IDs. The worker reads the EPUB's spoken strings in order. Uncertain speakers fall back to narration. EPUB ruby feeds spoken text. Model pronunciation notes guide later direction but do not rewrite the source or install a provider dictionary.
- Each completed part contains 24 kHz mono audio and passage start frames. The phone checks file size, SHA-256 and timing bounds. It follows the imported edition's own anchors through seeks and rate changes. Playback prepares one part ahead. A past catalog grant cannot authorize playback. Playback is a sequence of files, with no public audio URL or single-file export.
- Each order supports up to 30,000 passages and 750,000 spoken scalars, up to 1,600 per passage, 3,000 parts and a 4 MiB request. Select a smaller range if an order exceeds the limits. Local downloads have a separate space check.
- While production is active, another device cannot start a second order for the same account, work and language. A lost start response leaves **Check request status**. A missing receipt closes that request in the same transaction, so a delayed submission cannot spend credits after Katari reports that nothing started.
- **Stop generating** prevents the next speech request. If a request is already underway, Katari saves its audio when it arrives and charges only completed passages. **Delete recording** also discards any late response. A stalled claim stops after 12 minutes. If a provider result is unknown, reconcile its usage before ordering missing material again.

## Catalog rights and reader access

Use a distributor or publisher feed that expressly covers the exact text, translation, voices, AI processing, recording, permitted edits and streaming. One feed can cover many titles. [Bookwire and ElevenLabs](https://elevenlabs.io/blog/bookwire) describe a catalog partnership of this kind. Local access to a file cannot establish this scope. In the US, [17 USC §202](https://www.copyright.gov/title17/92chap2.html#202) separates ownership of a copy from copyright. [§106](https://www.copyright.gov/title17/92chap1.html#106) covers reproduction, adaptation, distribution and public performance. A [recording and its underlying work](https://www.copyright.gov/register/sr-choose.html) have separate rights. In [UMG v. MP3.com](https://law.justia.com/cases/federal/district-courts/new-york/nysdce/92fsupp2d349/4104361/332/92-f-supp-2d-349.html), a CD possession or purchase check did not excuse making central copies. That case concerned music. It illustrates the risk of relying on possession alone.

Katari blocks transfers between readers, including previously granted catalog access. Old environment flags cannot turn sharing back on. An existing contributor can still withdraw an offer. Readers can recommend a narrator without sending any audio. The service suggests a popular voice after three votes.

Private cloud orders also need permission for the selected use. See [private archive operations](private-archive.md) for the separation between backups and any future publication review.

## Store and data operations

To sell credits, register consumables and configure App Store Server Notifications V2 at `/v1/audiobooks/notifications`. Set `APPLE_ENVIRONMENT` to `Sandbox` or `Production`, `APPLE_BUNDLE_ID` to the exact bundle ID, `APPLE_ROOT_CERTIFICATES` to comma-separated base64 DER [Apple roots](https://www.apple.com/certificateauthority/), and `APPLE_CREDIT_PRODUCTS` to a JSON object mapping each product ID to its positive integer credit amount. Production also needs the numeric `APPLE_APP_ID`. Keep every issued ID and its original amount in `APPLE_CREDIT_PRODUCTS`. List discontinued IDs in the JSON array `APPLE_RETIRED_CREDIT_PRODUCTS` and remove them from sale in the store. They remain redeemable for delayed approvals and interrupted purchases. Use a fresh product ID for changed pack sizes. Test purchase, interrupted delivery, duplicate delivery, refund and reversal in Sandbox before launch.

Katari remembers a pending purchase across launches on the same device. An approved delivery for that pack made after the purchase began clears it. Earlier duplicates and refunds leave it pending. If Apple declined the request, confirm that outcome in **Audiobook credits** before purchasing again.

The account is a random origin-specific Keychain value. The service stores its digest. Losing the key loses access. Use iCloud Keychain for continuity. A synced account does not sync the local recording list. Checking the same selection can recover eligible audio. Database state includes fingerprints, casting notes, recordings, timings, votes and the credit ledger. Temporary script pages are deleted as work finishes or stops. OpenAI requests use `store: false`. Verify provider retention, backup retention, privacy disclosures and App Store labels before operating the service.

Use **Delete recording** to remove a server job and its local download. Removing a Shelf book or purging downloads only clears local audio. A reused asset stays until its last reference is removed. Removing a recording does not erase financial records or revoke a provider request in progress.
