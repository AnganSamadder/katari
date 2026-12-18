import AVFoundation
import XCTest
@testable import LightNovelApp

enum NarrationFixtureAudio {
    static func wave(samples: Int = 8_000) -> Data {
        var bytes = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(36 + samples * 2))
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(8_000)); append(UInt32(16_000)); append(UInt16(2)); append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(UInt32(samples * 2))
        bytes.append(Data(repeating: 0, count: samples * 2))
        return bytes
    }
}

final class PremiumNarrationClipTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func book(_ lines: [String]) -> Edition {
        let passages = lines.enumerated().map { i, text in
            Passage(anchor: BookAnchor(editionID: "demo", href: "one", spineIndex: 0, selector: "#p\(i)",
                                       offset: 0, length: 1, quote: text), spokenText: text)
        }
        return Edition(id: "demo", title: "Demo", author: "", language: "en",
                       chapters: [BookChapter(href: "one", title: "One", firstPassage: 0)], passages: passages, artwork: [])
    }

    private func response(_ audio: Data, alignment: Any? = nil, normalized: Any? = nil) throws -> Data {
        var object: [String: Any] = ["audio_base64": audio.base64EncodedString()]
        object["alignment"] = alignment
        object["normalized_alignment"] = normalized
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func times(_ pieces: [String], _ starts: [Double], _ ends: [Double]) -> [String: Any] {
        ["characters": pieces, "character_start_times_seconds": starts, "character_end_times_seconds": ends]
    }

    private func writeSavedClip(_ quote: PremiumChapterQuote, index: Int, root: URL,
                                audio: Data, duration: Double = 1, firstPassage: Int? = nil) throws -> URL {
        let folder = root.appending(path: "Downloads/" + quote.requestIDs[index])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let passage = firstPassage ?? quote.chunks[index].passages.lowerBound
        let indices: [[String: Any]] = quote.chunks[index].passages.enumerated().map { offset, _ in
            ["index": passage + offset, "start": Double(offset) * 0.2]
        }
        let meta: [String: Any] = ["bytes": audio.count, "duration": duration, "indices": indices]
        try JSONSerialization.data(withJSONObject: meta).write(to: folder.appending(path: "alignment.json"))
        let url = folder.appending(path: "audio")
        try audio.write(to: url)
        return url
    }

    @MainActor func testOfflineSaveRequiresFreshApprovalPreservesSpendAndEvictsOlderAudio() async throws {
        let root = try directory().resolvingSymlinksInPath(), folder = root.appending(path: "Downloads")
        let ledger = root.appending(path: "authorization.json"), bytes = NarrationFixtureAudio.wave()
        let response = try response(bytes), edition = book(["One"])
        let store = PremiumDownloads(directory: folder, byteLimit: bytes.count)
        let session = PremiumSessionAudio(downloads: store)
        let initial = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        _ = try await PremiumGeneratedChapter.generate(approved: initial, edition: edition, ledger: ledger,
                                                       cache: session, checkAuthorization: {}) { _ in Task { response } }
        let quote = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash,
                                              history: .init(attempts: Set(initial.requestIDs)))
        let off = try await session.storageApproval(for: quote)
        XCTAssertNil(off)
        let spent = await PremiumLocalBudget.read(from: ledger)
        try await store.setRetention(true)
        let before = try Data(contentsOf: ledger)
        let empty = try await store.clips()
        XCTAssertTrue(empty.isEmpty)
        let first = try await session.storageApproval(for: quote)
        let original = try XCTUnwrap(first)
        try await store.setRetention(false)
        try await store.setRetention(true)
        do { try await session.save(original); XCTFail("An old confirmation survived revocation") }
        catch PremiumReservationError.stale {}
        let old = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Old", model: .flash)
        _ = try writeSavedClip(old, index: 0, root: root, audio: bytes)
        let approval = try await session.storageApproval(for: quote)
        let selected = try XCTUnwrap(approval)
        let conflict = folder.appending(path: initial.requestIDs[0])
        let missing = root.appending(path: "absent")
        try FileManager.default.createSymbolicLink(at: conflict, withDestinationURL: missing)
        do { try await session.save(selected); XCTFail("A conflicting saved entry must abort the entire save") }
        catch PremiumReservationError.storage {}
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: conflict.path), missing.path)
        let kept = try await store.clips()
        XCTAssertEqual(kept.map(\.id), old.requestIDs)
        try FileManager.default.removeItem(at: conflict)
        let unrelated = folder.appending(path: "other")
        try Data("untouched".utf8).write(to: unrelated)
        try await session.save(selected)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("untouched".utf8))
        let listed = try await store.clips()
        XCTAssertEqual(listed.map(\.id), initial.requestIDs)
        XCTAssertEqual(listed.first?.chapter, "Chapter 1 · One")
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let fresh = PremiumSessionAudio(downloads: PremiumDownloads(directory: folder))
        let played = try await fresh.replay(quote)
        let active = try XCTUnwrap(played?.clips.first)
        XCTAssertEqual(try Data(contentsOf: active.url), bytes)
        let alreadySaved = try await session.storageApproval(for: quote)
        XCTAssertNil(alreadySaved)
        var changed = bytes
        changed[80] ^= 1 // A single PCM sample changes without changing size or duration.
        try changed.write(to: conflict.appending(path: "audio"))
        let verified = try await store.verifiedSizes(for: quote, excluding: [])
        XCTAssertTrue(verified.isEmpty)
        XCTAssertEqual(try Data(contentsOf: ledger), before)
        try await store.setRetention(false)
        let after = try await store.clips()
        XCTAssertTrue(after.isEmpty)
        let remaining = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(remaining, spent)
        XCTAssertEqual(try Data(contentsOf: active.url), bytes)
    }

    @MainActor func testOfflineApprovalKeepsCompletedRequestsAcrossARejectionAndRestart() async throws {
        let root = try directory().resolvingSymlinksInPath(), ledger = root.appending(path: "authorization.json")
        let store = PremiumDownloads(directory: root.appending(path: "Downloads"))
        let edition = book([String(repeating: "A", count: 1_200), "Two"])
        let session = PremiumSessionAudio(downloads: store), payload = try response(NarrationFixtureAudio.wave())
        let quote = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        let disabled = await session.generationSave(for: quote)
        XCTAssertNil(disabled)
        try await store.setRetention(true)
        let selection = await session.generationSave(for: quote)
        let approval = try XCTUnwrap(selection)
        try await store.setRetention(false)
        try await store.setRetention(true)
        let before = try Data(contentsOf: ledger)
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, cache: session,
                                                         saving: approval, checkAuthorization: {}) { _ in
                XCTFail("A revoked approval dispatched text")
                return Task { payload }
            }
            XCTFail("Reenabling device storage must require a fresh chapter approval")
        } catch PremiumReservationError.stale {}
        XCTAssertEqual(try Data(contentsOf: ledger), before)
        let refreshed = await session.generationSave(for: quote)
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, cache: session,
                                                         saving: try XCTUnwrap(refreshed), checkAuthorization: {}) { chunk in
                Task {
                    if chunk.text == "Two" { throw PremiumDispatchError.quotaLimited }
                    return payload
                }
            }
            XCTFail("Expected second request to be rejected")
        } catch PremiumDispatchError.quotaLimited {}
        let partial = try await store.clips()
        XCTAssertEqual(partial.map(\.id), [quote.requestIDs[0]])
        guard case let .available(remaining, history) = await PremiumLocalBudget.read(from: ledger) else { return XCTFail("Missing ledger") }
        XCTAssertEqual(remaining, PremiumLocalBudget.limit - quote.chunks[0].characters * 40)
        let reopened = PremiumSessionAudio(downloads: store)
        let retry = try await reopened.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: history)
        XCTAssertEqual(retry.missingIndices, [1])
        let next = await reopened.generationSave(for: retry)
        _ = try await PremiumGeneratedChapter.generate(approved: retry, edition: edition, ledger: ledger, cache: reopened,
                                                     saving: try XCTUnwrap(next), checkAuthorization: {}) { chunk in
            XCTAssertEqual(chunk.text, "Two")
            return Task { payload }
        }
        let saved = try await store.clips()
        XCTAssertEqual(Set(saved.map(\.id)), Set(quote.requestIDs))
        let final = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(final, .available(microdollars: remaining - retry.microdollars, history: .init(attempts: Set(quote.requestIDs))))
        let cold = try await PremiumSessionAudio(downloads: store).replay(quote)
        XCTAssertEqual(cold?.clips.count, 2)
    }

    @MainActor func testKnownStorageConflictPreventsChargesAndStillAllowsTemporaryPlayback() async throws {
        let root = try directory().resolvingSymlinksInPath(), ledger = root.appending(path: "authorization.json")
        let folder = root.appending(path: "Downloads"), store = PremiumDownloads(directory: folder)
        try await store.setRetention(true)
        let session = PremiumSessionAudio(downloads: store), edition = book([String(repeating: "A", count: 1_200), "Two"])
        let quote = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        let selection = await session.generationSave(for: quote)
        let saving = try XCTUnwrap(selection), before = try Data(contentsOf: ledger)
        let payload = try response(NarrationFixtureAudio.wave())
        func expectNoDispatch() async throws {
            do {
                _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, cache: session,
                                                             saving: saving, checkAuthorization: {}) { _ in
                    XCTFail("Charged despite a known storage conflict")
                    return Task { payload }
                }
                XCTFail("Expected storage conflict")
            } catch PremiumReservationError.storage {
                XCTAssertEqual(try Data(contentsOf: ledger), before)
            }
        }
        try Data("conflict".utf8).write(to: folder)
        try await expectNoDispatch()
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let conflict = folder.appending(path: quote.requestIDs[1])
        let destination = root.appending(path: "absent")
        try FileManager.default.createSymbolicLink(at: conflict, withDestinationURL: destination)
        try await expectNoDispatch()
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, cache: session,
                                                               checkAuthorization: {}) { _ in Task { payload } }
        XCTAssertEqual(chapter.clips.count, 2)
        let saved = try await store.clips()
        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: conflict.path), destination.path)
        try FileManager.default.removeItem(at: conflict)
        let ready = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        let restored = try await session.storageApproval(for: ready)
        try await session.save(XCTUnwrap(restored))
        let repaired = try await store.clips()
        XCTAssertEqual(Set(repaired.map(\.id)), Set(quote.requestIDs))
    }

    @MainActor func testPlayingSavedAudioChangesWhichDownloadIsEvicted() async throws {
        let root = try directory().resolvingSymlinksInPath(), folder = root.appending(path: "Downloads")
        let ledger = root.appending(path: "authorization.json"), wave = NarrationFixtureAudio.wave()
        let edition = book(["One"]), reply = try response(wave)
        let store = PremiumDownloads(directory: folder, byteLimit: 2 * wave.count)
        let session = PremiumSessionAudio(downloads: store)
        try await store.setRetention(true)

        func prepare(_ voice: String) async throws -> PremiumChapterQuote {
            let initial = try await session.estimate(edition: edition, position: 0, voice: voice, model: .flash, history: .init())
            _ = try await PremiumGeneratedChapter.generate(approved: initial, edition: edition, ledger: ledger,
                                                           cache: session, checkAuthorization: {}) { _ in Task { reply } }
            return try await session.estimate(edition: edition, position: 0, voice: voice, model: .flash, history: .init())
        }
        func save(_ quote: PremiumChapterQuote) async throws {
            let approval = try await session.storageApproval(for: quote)
            try await session.save(XCTUnwrap(approval))
        }

        let first = try await prepare("First")
        try await save(first)
        let second = try await prepare("Second")
        try await save(second)
        let third = try await prepare("Third")
        let record = try Data(contentsOf: ledger)
        let firstID = first.requestIDs[0], secondID = second.requestIDs[0]
        let old = Date(timeIntervalSince1970: 1000), newer = Date(timeIntervalSince1970: 2000)
        func setDate(_ date: Date, for key: String) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: folder.appending(path: key).path)
        }
        try setDate(old, for: firstID)
        try setDate(newer, for: secondID)
        let reopened = PremiumSessionAudio(downloads: store)
        let quote = try await reopened.estimate(edition: edition, position: 0, voice: "First", model: .flash, history: .init())
        let before = try await store.clips()
        XCTAssertEqual(before.map(\.date), [newer, old])
        let sample = try await reopened.sample(quote)
        XCTAssertNotNil(sample)
        let afterSample = try await store.clips()
        XCTAssertEqual(afterSample.map(\.id), [firstID, secondID])

        // The same request also has a valid temporary copy in the generating session.
        try setDate(old, for: firstID)
        let replay = try await session.replay(first)
        XCTAssertNotNil(replay)
        let afterReplay = try await store.clips()
        let lastUse = try XCTUnwrap(afterReplay.first { $0.id == firstID }?.date)
        XCTAssertGreaterThan(lastUse, newer)
        try await save(third)
        let kept = try await store.clips()
        XCTAssertEqual(Set(kept.map(\.id)), [firstID, third.requestIDs[0]])
        XCTAssertEqual(kept.first { $0.id == firstID }?.date, lastUse)
        XCTAssertEqual(try Data(contentsOf: ledger), record)
    }

    func testPlayingPinnedAudioDoesNotPromoteADamagedReplacement() async throws {
        let root = try directory().resolvingSymlinksInPath(), folder = root.appending(path: "Downloads")
        let store = PremiumDownloads(directory: folder)
        try await store.setRetention(true)
        let quote = try await PremiumChapterQuote.estimate(edition: book(["One"]), position: 0, voice: "V", model: .flash)
        let url = try writeSavedClip(quote, index: 0, root: root, audio: NarrationFixtureAudio.wave())
        let pinned = try await store.pinnedClips(for: quote, excluding: [], firstOnly: true)
        XCTAssertEqual(Set(pinned.files.keys), Set(quote.requestIDs))
        let listed = try await store.clips()
        try await store.remove(listed)
        _ = try writeSavedClip(quote, index: 0, root: root, audio: Data([0, 1, 2]))
        let original = Date(timeIntervalSince1970: 1000)
        try FileManager.default.setAttributes([.modificationDate: original], ofItemAtPath: url.deletingLastPathComponent().path)
        try await store.recordPlayback(for: quote, requests: Set(quote.requestIDs), pinned: pinned)
        let after = try await store.clips()
        XCTAssertEqual(after.map(\.date), [original])
    }

    @MainActor func testSavedChapterReopensWithoutSubmissionAndDeletionKeepsActivePlayback() async throws {
        let root = try directory().resolvingSymlinksInPath(), ledger = root.appending(path: "authorization.json")
        let edition = book([String(repeating: "X", count: 1_200), "Two"])
        let original = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let wave = NarrationFixtureAudio.wave()
        for i in original.chunks.indices { _ = try writeSavedClip(original, index: i, root: root, audio: wave) }
        let record = try JSONSerialization.data(withJSONObject: ["retain": true, "consent": false, "spent": 100,
                                                                 "attempts": original.requestIDs, "excerptAttempts": []] as [String: Any])
        try record.write(to: ledger)
        let downloads = PremiumDownloads(directory: root.appending(path: "Downloads"))
        let session = PremiumSessionAudio(downloads: downloads)
        let history = PremiumAttemptHistory(attempts: Set(original.requestIDs))
        let quote = try await session.estimate(edition: edition, position: 1, voice: "V", model: .flash, history: history)
        XCTAssertTrue(quote.missingIndices.isEmpty)
        XCTAssertEqual(quote.microdollars, 0)
        XCTAssertEqual(quote.cachedByteCount, 2 * wave.count)
        let played = try await session.replay(quote)
        let chapter = try XCTUnwrap(played)
        XCTAssertEqual(chapter.clips.flatMap { $0.timings.map(\.passage) }, [0, 1])
        let listed = try await downloads.clips()
        try await downloads.remove(listed)
        for clip in chapter.clips { XCTAssertEqual(try Data(contentsOf: clip.url), wave) }
        let afterDelete = try await session.replay(quote)
        XCTAssertNil(afterDelete)
        XCTAssertEqual(try Data(contentsOf: ledger), record)
    }

    @MainActor func testOfflineReplayIdentifiesVerifiedAnonymousDownloads() async throws {
        let root = try directory().resolvingSymlinksInPath(), folder = root.appending(path: "Downloads")
        let edition = book(["One"])
        let plan = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let audio = NarrationFixtureAudio.wave()
        let url = try writeSavedClip(plan, index: 0, root: root, audio: audio)
        let metadata = url.deletingLastPathComponent().appending(path: "alignment.json")
        let original = try JSONSerialization.data(withJSONObject: [
            "duration": 1, "bytes": audio.count, "indices": [["index": 0, "start": 0]], "extension": ["format": 7]
        ] as [String: Any])
        try original.write(to: metadata)
        let ledger = root.appending(path: "authorization.json")
        let record = Data(#"{"retain":true,"consent":false,"spent":120,"attempts":[]}"#.utf8)
        try record.write(to: ledger)
        let downloads = PremiumDownloads(directory: folder)
        let session = PremiumSessionAudio(downloads: downloads)
        let before = try await downloads.clips()
        XCTAssertEqual(before.first?.book, "Unknown book")
        try Data(#"{"retain":false,"consent":false,"spent":120,"attempts":[]}"#.utf8).write(to: ledger)
        let denied = try await session.replay(plan)
        XCTAssertNil(denied)
        XCTAssertEqual(try Data(contentsOf: metadata), original)
        try record.write(to: ledger)
        try Data(repeating: 0, count: audio.count).write(to: url)
        let damaged = try await session.replay(plan)
        XCTAssertNil(damaged)
        XCTAssertEqual(try Data(contentsOf: metadata), original)
        try audio.write(to: url)
        let quote = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        XCTAssertEqual(quote.microdollars, 0)
        let sample = try await session.sample(quote)
        XCTAssertNotNil(sample)
        XCTAssertEqual(try Data(contentsOf: metadata), original)

        let chapter = try await session.replay(quote)
        XCTAssertEqual(chapter?.clips.count, 1)
        let reopened = PremiumDownloads(directory: folder)
        let listed = try await reopened.clips()
        XCTAssertEqual(listed.first?.book, "Demo")
        XCTAssertEqual(listed.first?.chapter, "Chapter 1 · One")
        let identified = try Data(contentsOf: metadata)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: identified) as? [String: Any])
        XCTAssertEqual((fields["identity"] as? [String: Any])?["editionID"] as? String, edition.id)
        XCTAssertEqual(fields["extension"] as? [String: Int], ["format": 7])
        var renamed = edition
        renamed.title = "Changed shelf title"
        let later = try await session.estimate(edition: renamed, position: 0, voice: "V", model: .flash, history: .init())
        _ = try await session.replay(later)
        XCTAssertEqual(try Data(contentsOf: metadata), identified)
        XCTAssertEqual(try Data(contentsOf: url), audio)
        XCTAssertEqual(try Data(contentsOf: ledger), record)
    }

    func testCorruptSavedCandidateDoesNotRequireTemporarySpaceToReachSessionSample() async throws {
        let root = try directory().resolvingSymlinksInPath()
        let ledger = root.appending(path: "authorization.json")
        try Data(#"{"retain":true,"consent":false,"spent":0,"attempts":[]}"#.utf8).write(to: ledger)
        let edition = book([String(repeating: "X", count: 1_200), "Two"])
        let plan = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        _ = try writeSavedClip(plan, index: 0, root: root, audio: Data([0, 1, 2]))
        let store = PremiumDownloads(directory: root.appending(path: "Downloads"))
        // A regular file cannot contain the playback workspace.
        let pinned = try await store.pinnedClips(for: plan, excluding: [plan.requestIDs[1]], firstOnly: true,
                                                 workspace: PremiumAudioWorkspace(temporaryRoot: ledger))
        XCTAssertTrue(pinned.files.isEmpty)
    }

    @MainActor func testSavedHitsRequireRecordedPermissionAndMatchingPlayableAudio() async throws {
        let root = try directory().resolvingSymlinksInPath(), ledger = root.appending(path: "authorization.json")
        let edition = book(["One"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let wave = NarrationFixtureAudio.wave()
        let url = try writeSavedClip(quote, index: 0, root: root, audio: wave)
        let session = PremiumSessionAudio(downloads: PremiumDownloads(directory: root.appending(path: "Downloads")))
        func expectMiss(_ current: PremiumChapterQuote) async throws {
            let sample = try await session.sample(current)
            XCTAssertNil(sample)
        }
        try await expectMiss(quote)
        for record in [#"{"retain":false,"consent":true,"spent":0,"attempts":[]}"#, #"{"retain":true}"#] {
            try Data(record.utf8).write(to: ledger)
            try await expectMiss(quote)
        }
        try Data(#"{"retain":true,"consent":false,"spent":0,"attempts":[]}"#.utf8).write(to: ledger)
        let valid = try await session.sample(quote)
        XCTAssertNotNil(valid)
        let wrong = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Other", model: .flash)
        try await expectMiss(wrong)
        _ = try writeSavedClip(quote, index: 0, root: root, audio: wave, firstPassage: 1)
        try await expectMiss(quote)
        _ = try writeSavedClip(quote, index: 0, root: root, audio: wave, duration: 9)
        try await expectMiss(quote)
        _ = try writeSavedClip(quote, index: 0, root: root, audio: wave)
        try Data(repeating: 0, count: wave.count).write(to: url)
        try await expectMiss(quote)
    }

    @MainActor func testSavedInteriorExcerptReplaysInOrderAndSamplePinsOnlyFirstHit() async throws {
        let root = try directory().resolvingSymlinksInPath()
        let edition = book(["One", "Two", "三"])
        func key(_ indices: ClosedRange<Int>) -> String {
            PremiumChapterQuote.Chunk(passages: indices, passageTexts: indices.map { edition.passages[$0].spokenText })
                .requestID(editionID: edition.id, language: edition.language, voice: "V", model: .flash)
        }
        let keys = [key(0...0), key(1...2)]
        let history = PremiumAttemptHistory(attempts: Set(keys), excerptAttempts: [keys[1]])
        let plan = try await PremiumChapterQuote.estimate(edition: edition, position: 1, voice: "V", model: .flash, history: history)
        XCTAssertEqual(plan.requestIDs, keys)
        let wave = NarrationFixtureAudio.wave()
        for i in plan.chunks.indices { _ = try writeSavedClip(plan, index: i, root: root, audio: wave) }
        let record = try JSONSerialization.data(withJSONObject: ["retain": true, "consent": false, "spent": 400,
                                                                 "attempts": keys, "excerptAttempts": [keys[1]]] as [String: Any])
        try record.write(to: root.appending(path: "authorization.json"))
        let downloads = PremiumDownloads(directory: root.appending(path: "Downloads"))
        let session = PremiumSessionAudio(downloads: downloads)
        let quote = try await session.estimate(edition: edition, position: 1, voice: "V", model: .flash, history: history)
        XCTAssertEqual(quote.cachedBytesByRequest, Dictionary(uniqueKeysWithValues: keys.map { ($0, wave.count) }))
        XCTAssertFalse(quote.hasRecordedAttempt)
        let old = Date(timeIntervalSince1970: 1000)
        for key in keys {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: root.appending(path: "Downloads/" + key).path)
        }
        let sample = try await session.sample(quote)
        XCTAssertEqual(sample?.requestID, keys[0])
        let afterSample = try await downloads.clips()
        XCTAssertEqual(afterSample.map(\.id), keys)
        XCTAssertEqual(afterSample.last?.date, old)
        let played = try await session.replay(quote)
        XCTAssertEqual(played?.clips.flatMap { $0.timings.map(\.passage) }, [0, 1, 2])
        let afterReplay = try await downloads.clips()
        XCTAssertTrue(afterReplay.allSatisfy { $0.date > old })
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let first = try await downloads.pinnedClips(for: quote, excluding: [], firstOnly: true, workspace: workspace)
        XCTAssertEqual(Set(first.files.keys), [keys[0]])
        let sessionFirst = try await downloads.pinnedClips(for: quote, excluding: [keys[0]], firstOnly: true, workspace: workspace)
        XCTAssertTrue(sessionFirst.files.isEmpty)
        do {
            let overlap = PremiumAttemptHistory(attempts: [keys[1], key(2...2)], excerptAttempts: [keys[1], key(2...2)])
            _ = try await session.estimate(edition: edition, position: 1, voice: "V", model: .flash, history: overlap)
            XCTFail("Overlapping attempted excerpts cannot authorize another request")
        } catch PremiumQuoteError.overlappingAttempts {}
    }

    @MainActor func testUnavailableDownloadStorePreservesOrdinaryQuoteAndAttemptFence() async throws {
        let root = try directory().resolvingSymlinksInPath(), directory = root.appending(path: "Downloads")
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: root)
        try Data(#"{"retain":true,"consent":true,"spent":0,"attempts":[]}"#.utf8).write(to: root.appending(path: "authorization.json"))
        let session = PremiumSessionAudio(downloads: PremiumDownloads(directory: directory)), edition = book(["One"])
        let fresh = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        XCTAssertEqual(fresh.microdollars, 120)
        XCTAssertFalse(fresh.hasRecordedAttempt)
        let fenced = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash,
                                                history: .init(attempts: Set(fresh.requestIDs)))
        XCTAssertTrue(fenced.hasRecordedAttempt)
        XCTAssertEqual(fenced.cachedByteCount, 0)
    }

    @MainActor func testPartialSavedAudioIsPinnedBeforeApprovingOnlyRemainingText() async throws {
        let root = try directory().resolvingSymlinksInPath(), ledger = root.appending(path: "authorization.json")
        let edition = book([String(repeating: "X", count: 1_200), "Two"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let wave = NarrationFixtureAudio.wave(), payload = try response(wave)
        let url = try writeSavedClip(quote, index: 0, root: root, audio: wave)
        let record = try JSONSerialization.data(withJSONObject: ["retain": true, "consent": true, "spent": 48_000,
                                                                 "attempts": [quote.requestIDs[0]], "excerptAttempts": []] as [String: Any])
        try record.write(to: ledger)
        let history = PremiumAttemptHistory(attempts: [quote.requestIDs[0]])
        let session = PremiumSessionAudio(downloads: PremiumDownloads(directory: root.appending(path: "Downloads")))
        let approved = try await session.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: history)
        XCTAssertEqual(approved.missingIndices, [1])
        XCTAssertEqual(approved.microdollars, 120)
        try FileManager.default.removeItem(at: url)
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: approved, edition: edition, ledger: ledger,
                                                          cache: session, checkAuthorization: {}) { _ in
                XCTFail("Missing approved audio must invalidate the quote before dispatch")
                return Task { payload }
            }
            XCTFail("Expected stale approval")
        } catch PremiumReservationError.stale {}
        XCTAssertEqual(try Data(contentsOf: ledger), record)
        _ = try writeSavedClip(quote, index: 0, root: root, audio: NarrationFixtureAudio.wave(samples: 8_001))
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: approved, edition: edition, ledger: ledger,
                                                          cache: session, checkAuthorization: {}) { _ in
                XCTFail("A changed clip size must invalidate the approved estimate")
                return Task { payload }
            }
            XCTFail("Expected stale approval")
        } catch PremiumReservationError.stale {}
        XCTAssertEqual(try Data(contentsOf: ledger), record)
        _ = try writeSavedClip(quote, index: 0, root: root, audio: wave)
        let played = try await PremiumGeneratedChapter.generate(approved: approved, edition: edition, ledger: ledger,
                                                               cache: session, checkAuthorization: {}) { chunk in
            XCTAssertEqual(chunk.text, "Two")
            return Task { payload }
        }
        XCTAssertEqual(played.clips.count, 2)
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: PremiumLocalBudget.limit - 48_120,
                                           history: .init(attempts: Set(quote.requestIDs))))
    }

    func testApprovedChapterProducesPlayableClipsWithExactPassageBoundariesAndReleasesFiles() async throws {
        let root = try directory(), edition = book(["A\n灯", "é", String(repeating: "Z", count: 1_200)])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 1, voice: "V", model: .flash)
        XCTAssertEqual(quote.chunks.map(\.passages), [0...1, 2...2])
        let alignment = times(["A\n", "灯", "\n", "é"], [0, 0.2, 0.4, 0.6], [0.2, 0.4, 0.6, 0.9])
        let audio = NarrationFixtureAudio.wave(), ledger = root.appending(path: "authorization.json")
        let multi = try response(audio, alignment: ["malformed"], normalized: alignment)
        let single = try response(audio)
        var chapter: PremiumGeneratedChapter? = try await PremiumGeneratedChapter.generate(
            approved: quote, edition: edition, ledger: ledger, workspace: PremiumAudioWorkspace(temporaryRoot: root), checkAuthorization: {}
        ) { chunk in Task { chunk.passages.count == 1 ? single : multi } }
        let clips = try XCTUnwrap(chapter?.clips)
        XCTAssertEqual(clips.count, 2)
        XCTAssertEqual(clips[0].timings, [.init(passage: 0, start: 0), .init(passage: 1, start: 0.6)])
        XCTAssertEqual(clips[1].timings, [.init(passage: 2, start: 0)])
        for clip in clips {
            XCTAssertEqual(clip.duration, 1, accuracy: 0.02)
            XCTAssertTrue(try AVAudioPlayer(contentsOf: clip.url).prepareToPlay())
            XCTAssertEqual(try Data(contentsOf: clip.url), audio)
        }
        let location = clips[0].url.deletingLastPathComponent()
        chapter = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
    }

    @MainActor func testSessionReplayValidatesEveryClipAndLeavesAttemptsAndBudgetAlone() async throws {
        let root = try directory(), ledger = root.appending(path: "ledger")
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let edition = book([String(repeating: "X", count: 1_200), "B"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Voice", model: .flash)
        let alternate = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Other", model: .flash)
        let bytes = NarrationFixtureAudio.wave(), payload = try response(bytes)
        let cache = PremiumSessionAudio(byteLimit: bytes.count * 2)
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                                 workspace: workspace, cache: cache, checkAuthorization: {}) { _ in Task { payload } }
        let before = try Data(contentsOf: ledger)
        func estimatedBytes(voice: String) async throws -> Int {
            try await cache.estimate(edition: edition, position: 0, voice: voice, model: .flash, history: .init()).cachedByteCount
        }
        let fullSize = try await estimatedBytes(voice: "Voice")
        let wrongVoiceSize = try await estimatedBytes(voice: "Other")
        XCTAssertEqual(fullSize, bytes.count * 2)
        XCTAssertEqual(wrongVoiceSize, 0)
        let wrongVoice = try await cache.replay(alternate)
        XCTAssertNil(wrongVoice)
        let hit = try await cache.replay(quote)
        XCTAssertEqual(hit?.clips.map(\.url), chapter.clips.map(\.url))
        var edited = bytes
        edited[edited.count - 1] ^= 1
        try edited.write(to: chapter.clips[1].url)
        let validSize = try await estimatedBytes(voice: "Voice")
        XCTAssertEqual(validSize, bytes.count)
        let corrupt = try await cache.replay(quote)
        XCTAssertNil(corrupt)
        let stillValid = try await cache.verifiedClips(for: quote)
        XCTAssertEqual(Set(stillValid.keys), [quote.requestIDs[0]])
        XCTAssertEqual(try Data(contentsOf: ledger), before)
    }

    @MainActor func testEvictingTemporaryAudioKeepsActivePlaybackFilesAndMissingClipsCannotReplay() async throws {
        let root = try directory(), ledger = root.appending(path: "ledger")
        let workspace = PremiumAudioWorkspace(temporaryRoot: root), edition = book(["Short"])
        let bytes = NarrationFixtureAudio.wave(), payload = try response(bytes)
        let cache = PremiumSessionAudio(byteLimit: bytes.count)
        func generate(_ voice: String) async throws -> (PremiumChapterQuote, PremiumGeneratedChapter) {
            let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: voice, model: .flash)
            let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                                     workspace: workspace, cache: cache, checkAuthorization: {}) { _ in Task { payload } }
            return (quote, chapter)
        }
        let (first, playing) = try await generate("First")
        let (second, latest) = try await generate("Second")
        let evicted = try await cache.replay(first)
        XCTAssertNil(evicted)
        XCTAssertTrue(try AVAudioPlayer(contentsOf: playing.clips[0].url).prepareToPlay())
        let retained = try await cache.replay(second)
        XCTAssertEqual(retained?.clips.map(\.url), latest.clips.map(\.url))
        try FileManager.default.removeItem(at: latest.clips[0].url)
        let missing = try await cache.replay(second)
        XCTAssertNil(missing)
    }

    @MainActor func testRetryChargesOnlyMissingAudioAndAssemblesTheWholeChapter() async throws {
        let root = try directory().resolvingSymlinksInPath(), ledger = root.appending(path: "authorization.json")
        let store = PremiumDownloads(directory: root.appending(path: "Downloads"))
        try await store.setRetention(true)
        let workspace = PremiumAudioWorkspace(temporaryRoot: root), cache = PremiumSessionAudio(downloads: store)
        let edition = book([String(repeating: "A", count: 1_200), "Two"])
        let quote = try await cache.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        let payload = try response(NarrationFixtureAudio.wave())
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                          workspace: workspace, cache: cache, checkAuthorization: {}) { chunk in
                Task {
                    if chunk.text == "Two" { throw PremiumDispatchError.quotaLimited }
                    return payload
                }
            }
            XCTFail("Expected the second request to be rejected")
        } catch PremiumDispatchError.quotaLimited {}
        guard case let .available(remaining, history) = await PremiumLocalBudget.read(from: ledger) else { return XCTFail("Missing ledger") }
        XCTAssertEqual(remaining, PremiumLocalBudget.limit - 1_200 * 40)
        let retry = try await cache.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: history)
        XCTAssertFalse(retry.hasRecordedAttempt)
        XCTAssertEqual(retry.missingIndices, [1])
        XCTAssertEqual(retry.characters, 3)
        XCTAssertEqual(retry.microdollars, 120)
        let files = try await cache.verifiedClips(for: retry)
        let first = try XCTUnwrap(files[quote.requestIDs[0]])
        let beforeRetry = try await store.clips()
        XCTAssertTrue(beforeRetry.isEmpty)
        let saving = await cache.generationSave(for: retry)
        let chapter = try await PremiumGeneratedChapter.generate(approved: retry, edition: edition, ledger: ledger,
                                                                 workspace: workspace, cache: cache, saving: try XCTUnwrap(saving), checkAuthorization: {}) { chunk in
            XCTAssertEqual(chunk.text, "Two")
            return Task { payload }
        }
        XCTAssertEqual(chapter.clips.first?.url, first.clip.url)
        XCTAssertEqual(chapter.clips.flatMap { $0.timings.map(\.passage) }, [0, 1])
        let saved = try await store.clips()
        XCTAssertEqual(Set(saved.map(\.id)), Set(quote.requestIDs))
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: remaining - 120, history: .init(attempts: Set(quote.requestIDs))))
    }

    @MainActor func testSecondRejectionKeepsPreviouslyApprovedHitsUnderCachePressure() async throws {
        let root = try directory(), ledger = root.appending(path: "ledger")
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let bytes = NarrationFixtureAudio.wave(), payload = try response(bytes)
        let cache = PremiumSessionAudio(byteLimit: 3 * bytes.count)
        let edition = book([String(repeating: "A", count: 1_200), String(repeating: "B", count: 1_200), "End"])
        func estimate() async throws -> PremiumChapterQuote {
            guard case let .available(_, history) = await PremiumLocalBudget.read(from: ledger) else { throw PremiumReservationError.storage }
            return try await cache.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: history)
        }
        func generateUntilRejected(at index: Int) async throws {
            let quote = try await estimate()
            XCTAssertFalse(quote.hasRecordedAttempt)
            do {
                _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, workspace: workspace,
                                                              cache: cache, checkAuthorization: {}) { chunk in
                    Task {
                        if chunk.passages.lowerBound == index { throw PremiumDispatchError.notAccepted }
                        return payload
                    }
                }
                XCTFail("Expected a rejected request")
            } catch PremiumDispatchError.notAccepted {}
        }
        try await generateUntilRejected(at: 1)
        let other = book([String(repeating: "X", count: 1_200), "Y"])
        let unrelated = try await PremiumChapterQuote.estimate(edition: other, position: 0, voice: "Other", model: .flash)
        _ = try await PremiumGeneratedChapter.generate(approved: unrelated, edition: other, ledger: ledger,
                                                      workspace: workspace, cache: cache, checkAuthorization: {}) { _ in Task { payload } }
        try await generateUntilRejected(at: 2)
        let final = try await estimate()
        XCTAssertFalse(final.hasRecordedAttempt)
        XCTAssertEqual(final.missingIndices, [2])
        XCTAssertEqual(final.microdollars, 120)
        let sample = try await cache.sample(final)
        XCTAssertEqual(sample?.requestID, final.requestIDs.first)
        let incomplete = try await cache.replay(final)
        XCTAssertNil(incomplete)
    }

    @MainActor func testUncertainMissingRequestAndLostApprovedHitBothPreventDispatch() async throws {
        let root = try directory(), ledger = root.appending(path: "ledger")
        let workspace = PremiumAudioWorkspace(temporaryRoot: root), cache = PremiumSessionAudio()
        let edition = book([String(repeating: "A", count: 1_200), "Two"])
        let quote = try await cache.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: .init())
        let payload = try response(NarrationFixtureAudio.wave())
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                          workspace: workspace, cache: cache, checkAuthorization: {}) { chunk in
                Task {
                    if chunk.text == "Two" { throw PremiumTransportError.uncertain }
                    return payload
                }
            }
            XCTFail("Expected unknown provider outcome")
        } catch PremiumTransportError.uncertain {}
        guard case let .available(_, history) = await PremiumLocalBudget.read(from: ledger) else { return XCTFail("Missing ledger") }
        let retry = try await cache.estimate(edition: edition, position: 0, voice: "V", model: .flash, history: history)
        XCTAssertTrue(retry.hasRecordedAttempt)
        let before = try Data(contentsOf: ledger)
        let files = try await cache.verifiedClips(for: retry)
        for expected in [PremiumReservationError.previousAttempt, .stale] {
            if expected == .stale { try FileManager.default.removeItem(at: XCTUnwrap(files[quote.requestIDs[0]]).clip.url) }
            do {
                _ = try await PremiumGeneratedChapter.generate(approved: retry, edition: edition, ledger: ledger,
                                                              workspace: workspace, cache: cache, checkAuthorization: {}) { _ in
                    XCTFail("Dispatched despite a missing hit or an uncertain attempt")
                    return Task { payload }
                }
                XCTFail("Accepted an unsafe retry")
            } catch let error as PremiumReservationError { XCTAssertEqual(error, expected) }
        }
        XCTAssertEqual(try Data(contentsOf: ledger), before)
    }

    func testInvalidAudioStopsLaterRequestsRetainsBothAttemptsAndRemovesTemporaryFiles() async throws {
        let root = try directory(), edition = book([String(repeating: "a", count: 1_200), "Bad", String(repeating: "b", count: 1_200)])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let valid = try response(NarrationFixtureAudio.wave()), invalid = try response(Data([1, 2, 3]))
        let ledger = root.appending(path: "authorization.json")
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, workspace: PremiumAudioWorkspace(temporaryRoot: root),
                                                          checkAuthorization: {}) { chunk in
                XCTAssertLessThan(chunk.passages.lowerBound, 2)
                return Task { chunk.passages.lowerBound == 0 ? valid : invalid }
            }
            XCTFail("Accepted invalid audio")
        } catch PremiumAudioError.malformedResponse {}
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000 - 1_203 * 40, history: .init(attempts: Set(quote.requestIDs.prefix(2)))))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "KatariGeneratedChapters-v1").path).isEmpty)
    }

    func testMultiPassageAlignmentRejectsDifferentBytesMissingBoundariesAndInvalidTimes() async throws {
        let root = try directory(), edition = book(["é", "B"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let tokens = ["é", "\n", "B"]
        let candidates = [
            times(["e\u{301}", "\n", "B"], [0, 0.3, 0.5], [0.3, 0.5, 0.9]),
            times(["é", "\nB"], [0, 0.3], [0.3, 0.9]),
            times(tokens, [0, 0.5, 0.4], [0.3, 0.6, 0.9]),
            times(tokens, [0, 0.3, 0.5], [0.3, 0.5, 1.5]),
            times(tokens, [0, 0.3], [0.3, 0.5, 0.9])
        ]
        for candidate in candidates {
            do {
                _ = try await PremiumNarrationClip.prepare(response(NarrationFixtureAudio.wave(), alignment: candidate), for: quote.chunks[0], in: root)
                XCTFail("Accepted an unverifiable alignment")
            } catch PremiumAudioError.malformedResponse {}
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testRawAlignmentWinsWhenBothCandidatesMatch() async throws {
        let root = try directory(), edition = book(["One", "Two"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let tokens = ["One", "\n", "Two"]
        let raw = times(tokens, [0, 0.2, 0.4], [0.2, 0.4, 0.9])
        let normalized = times(tokens, [0, 0.3, 0.7], [0.3, 0.7, 0.95])
        let clip = try await PremiumNarrationClip.prepare(response(NarrationFixtureAudio.wave(), alignment: raw, normalized: normalized),
                                                          for: quote.chunks[0], in: root)
        XCTAssertEqual(clip.timings, [.init(passage: 0, start: 0), .init(passage: 1, start: 0.4)])
    }

    func testCallerCancellationReachesSecondRequestAndRemovesFirstClip() async throws {
        let root = try directory(), edition = book([String(repeating: "a", count: 1_200), "Two"])
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let ledger = root.appending(path: "authorization.json"), valid = try response(NarrationFixtureAudio.wave())
        let (starts, started) = AsyncStream<Void>.makeStream()
        let caller = Task {
            defer { started.finish() }
            return try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                              workspace: workspace, checkAuthorization: {}) { chunk in
                guard chunk.passages.lowerBound == 1 else { return Task { valid } }
                started.yield(())
                return Task {
                    try await Task.sleep(for: .seconds(5))
                    XCTFail("Provider task missed cancellation")
                    return valid
                }
            }
        }
        var iterator = starts.makeAsyncIterator()
        let didStart: Void? = await iterator.next()
        XCTAssertNotNil(didStart)
        caller.cancel()
        do { _ = try await caller.value; XCTFail("Cancelled chapter returned audio") }
        catch is CancellationError {}
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000 - quote.microdollars,
                                           history: .init(attempts: Set(quote.requestIDs))))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "KatariGeneratedChapters-v1").path).isEmpty)
    }

    func testNextSessionClearsAbandonedAudioOnlyFromItsOwnWorkspace() async throws {
        let root = try directory()
        let unrelated = root.appending(path: "keep")
        try Data([1]).write(to: unrelated)
        let firstSession = PremiumAudioWorkspace(temporaryRoot: root)
        let first = try await firstSession.makeDirectory()
        let another = try await firstSession.makeDirectory()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        let nextSession = PremiumAudioWorkspace(temporaryRoot: root)
        try await nextSession.prepareSession()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: another.path))
        let current = try await nextSession.makeDirectory()
        try await nextSession.prepareSession()
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([1]))
    }

    func testResponseAndAudioSizeLimitsAndInvalidBase64() async throws {
        let root = try directory(), edition = book(["One"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        for bytes in [Data(repeating: 0, count: 12_000_001), try response(Data(repeating: 0, count: 8_000_001)),
                      Data(#"{"audio_base64":"%"}"#.utf8)] {
            do {
                _ = try await PremiumNarrationClip.prepare(bytes, for: quote.chunks[0], in: root)
                XCTFail("Accepted oversized or malformed response")
            } catch PremiumAudioError.malformedResponse {}
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
