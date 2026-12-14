# Private narration archive

Katari keeps a private copy of new AI narration in Convex. The Mac and iPhone still generate with the reader’s provider account and play from local files. Readers approve the backup before recording. Anyone with administrative access to the deployment can read the audio. Give that access only to people who need it.

| Source | What Katari saves | Where readers manage it |
| --- | --- | --- |
| Managed service | Each completed part of an order, including reused parts and partial orders. Existing orders already live in Convex. | Audiobook → Delete recording |
| Mac companion | The approved selection, including clips reused in a new recording. | [Mac backup commands](personal-narration.md#manage-your-backups) |
| iPhone personal key | Each newly generated clip of an approved chapter, even when offline downloads are off. | Settings → Premium voice → Private backups |

An estimate, a replay, an offline re-export, a previously imported recording and on-device speech do not start uploads. To include earlier personal recordings, explicitly approve **Back up saved clips** for the chapter on iPhone or run `scripts/katari-voices archive-saved BOOK.epub` for that edition on the Mac. Clearing a download or removing a book from the Shelf leaves its backup intact.

To recover iPhone audio, open the same EPUB and chapter with the original voice and model selected. Choose **Restore my backed-up clips** in **Premium voice**. The phone sends the fingerprints of missing requests to Katari and checks the returned audio, passage hashes and timings before playback. If an older version split the chapter differently, the phone uses the edition fingerprint, passage range, model and voice to look up earlier requests on that account. It uses an alternate split only when it can verify the entire chapter. You can save a recovered chapter for offline listening with the usual storage approval.

On the Mac, use `archive-restore UUID` with the original local recording index. Neither recovery path contacts the AI providers.

The first time an iPhone build connects to a service, Katari moves a local library containing only verified Mac imports into the new service’s empty storage location on the phone. This does not upload the imports. If the destination already exists or the index is damaged, Katari leaves the earlier library untouched. Keep the original `.katariaudio` files for reimport.

## Configure a development deployment

Install dependencies with `npm ci --prefix Backend`. From `Backend`, use the Convex CLI to select a dedicated development deployment. Check the team, project and deployment in the selection output before writing. For an existing deployment, replace the placeholders below.

```sh
npx convex deployment select TEAM:PROJECT:dev/NAME
npx convex dev --once --typecheck enable
npx convex env set KATARI_ARCHIVE_DAILY_BYTES 536870912
```

The example allows 512 MiB of new local uploads per UTC day across all accounts. A separate limit allows 10,000 new clips per day. These limits do not control cumulative storage, downloads or AI provider charges. Monitor usage in the dashboard. An unset or invalid allowance blocks new local uploads. Existing backups remain readable and deletable. Managed narration uses [separate provider settings and limits](audiobooks.md#enable-a-bounded-pilot).

Use the HTTP actions origin in the ignored `Config/Local.xcconfig` for Release and the Mac launcher.

```xcconfig
KATARI_AUDIOBOOK_URL = https:/$()/YOUR-DEPLOYMENT.convex.site
```

Keep deployment credentials on the operator’s machine. The URL is public. A reader creates a random 256-bit account key specific to that origin. The server derives the owner from the key on each request. The iPhone stores the key in the synchronizable Keychain. Each Mac profile has its own owner-only file. A profile name, Apple ID or matching EPUB cannot link those identities. Losing a key loses reader access. A new deployment or profile does not inherit the old upload queue.

## Inspect recordings as the operator

Use your authenticated Convex CLI session. From the repository root, list recordings and choose a recording ID. Export the whole recording or inspect it to choose a single part. Use a private directory outside the checkout.

```sh
scripts/katari-archive.mjs list
scripts/katari-archive.mjs list iphone
scripts/katari-archive.mjs export RECORDING_ID "$HOME/Private/Book"
scripts/katari-archive.mjs inspect RECORDING_ID
scripts/katari-archive.mjs save PART_ID "$HOME/Private/clip.mp3"
```

Export creates an owner-only folder with numbered clips and `manifest.json`. The manifest includes filenames, start times in seconds and passage positions. An incomplete local recording keeps gaps in the numbering. The command checks the stored hashes and stops if the recording changes during export. Allow enough disk space for a full copy. Treat any partial files left after an interruption as private.

For one clip, use `.wav` for Mac or managed audio and `.mp3` for iPhone. The command refuses to overwrite a file. List returns up to 32 recordings per source and inspect returns 16 parts. For more, append the returned cursor to the same source or recording ID. The commands use internal Convex functions. No reader endpoint accepts an operator flag, arbitrary owner or storage ID.

## Storage and recovery

Managed orders use `books`, `parts` and reference-counted `assets`. New orders include an ordered selection fingerprint. The origin of a part distinguishes new speech, a pause, a slice and direct reuse. The service keeps a title only when the client supplies the new private archive approval. Older clients can still recover their orders. Temporary scripts are cleared when work finishes or stops.

Local uploads use `recordings` and `recordingParts`. They contain the audio, title, language, model, voice IDs, edition and passage fingerprints, positions and timings. These can identify a book. The clip request excludes provider keys, EPUB files and passage text. A creation ID and clip index identify one immutable upload under its owner. Retrying the same bytes and metadata incurs no extra storage charge against the daily allowance. A conflicting retry fails.

New local recording checks the service before spending. If a connection drops after recording starts, keep the device files. The iPhone retries when active and offers **Retry backups and refresh**. The Mac reports pending IDs and supports `archive-retry`. Resolve a disabled deployment or wait for the next UTC day if the allowance is exhausted. No client can recover a provider response that never arrived or a pending file lost before upload. Check provider usage before retrying an interrupted generation.

During iPhone generation, **Stop generation** lets a submitted request finish and saves its clip. Katari skips subsequent requests and does not start playback. Withdrawing cloud text permission or sending the app to the background interrupts the request immediately. The provider may still charge for an interrupted request.

On iPhone, **Private backups** also lists recordings awaiting their first upload. Cancelling a pending backup stops retries on that phone and queues its deletion even if the phone is offline. If a copy already reached Convex, it remains there until the service confirms removal. Open the app when connected to finish pending deletions.

Once the service accepts a deletion, the reader loses access immediately. Convex clears the stored files in batches and retains the owner digest and creation ID in `removedRecordings` to reject late uploads. A managed file stays while another order references it. A deletion cannot recall an exported file.

## Transfers stay blocked

`catalogTransfersEnabled()` returns false in the service. The app hides new offers. Existing rights flags, offers, grants and entitlements cannot authorize matching, publication or playback across accounts. Revocation and withdrawal remain available. The local archive is separate from managed matching and the credit ledger.

A private backup gives no consent for publication. Before introducing transfers, require a new release with separate, explicit consent, verified rights covering the text and recording, permitted recipients, expiry and revocation. Validate local timing and voice metadata before relying on it. Bind any new grant to a specific recording and exact passage hashes. Keep the original private and check access again at delivery. Never promote old backups or reactivate stale grants in bulk.
