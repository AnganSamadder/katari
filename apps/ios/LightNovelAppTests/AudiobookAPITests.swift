import Foundation
import Testing
@testable import LightNovelApp

struct AudiobookAPITests {
    @Test func missingReceiptFieldCannotDiscardAnUnconfirmedOrder() async throws {
        let malformed = AudiobookAPI(service: Fixture { _,_ in Data("{}".utf8) })
        await #expect(throws: AudiobookServiceError.invalidResponse) {
            try await malformed.receipt(request: "id", token: "token")
        }
        let missing = AudiobookAPI(service: Fixture { _,_ in Data(#"{"status":null}"#.utf8) })
        #expect(try await missing.receipt(request: "id", token: "token") == nil)
    }

    private struct Fixture: AudiobookTransport {
        let respond: @Sendable (String, Data) throws -> Data
        func request(_ route: String, body: Data) async throws -> Data { try respond(route, body) }
    }

    private func book() -> Edition {
        let texts = ["Outside", "  Café.\n", "Cafe\u{301} 🎧", "終。", "After"]
        let passages = texts.enumerated().map { index, text in
            let chapter = index < 3 ? 0 : 1
            let anchor = BookAnchor(editionID: "private-id", href: "\(chapter)", spineIndex: chapter,
                                    selector: "#p\(index)", offset: 0, length: 1, quote: "display text")
            return Passage(anchor: anchor, spokenText: text)
        }
        return Edition(id: "private-id", title: "\tCAFE\u{301}\n Night  ", author: "A   WRITER", language: "EN_us",
                       chapters: [], passages: passages, artwork: [])
    }

    private func quote(credits: Int = 0, total: Int = 3) -> AudiobookQuote {
        AudiobookQuote(token: String(repeating: "a", count: 64), credits: credits, balance: 750_000, total: total,
                       reused: credits == 0 ? total : 0, shared: false, available: true, narrator: nil, popular: nil, voices: [])
    }

    private func job(_ state: String = "queued", completed: Int = 0, parts: [AudiobookPart] = [],
                     credits: Int = 0, used: Int = 0) -> AudiobookStatus {
        AudiobookStatus(id: "job", state: state, total: 3, completed: completed, credits: credits, used: used, shared: false,
                        narrator: nil, parts: parts, error: nil, recommended: false)
    }

    @Test func quoteAndFreeStartSendOnlyFingerprintsAndExplicitOrderFields() async throws {
        let selection = try AudiobookSelection(edition: book(), range: 1..<4, narrator: "voice-1")
        let offer = quote(), queued = job(), request = UUID().uuidString
        let api = AudiobookAPI(service: Fixture { route, body in
            let actual = try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
            var expected: [String: Any] = [
                "work": "262a44205309504eb8a1040e8c5376ebbea61a3d8efceb0dda4af0dc1751bbce",
                "model": "gpt-6.3-astra", "language": "en", "narrator": "voice-1", "chapters": [0, 2],
                "passages": [
                    ["hash": "74c0d6a529b18634e9104849a25e62b95d708447da29b323d503fba9292c8d5e", "count": 8],
                    ["hash": "5b2689b743b148e7770db4a36cf4d195385e7e1a0fb80c031595fc520a16a9c2", "count": 7],
                    ["hash": "26823f4b94e2bb068291084930c5faba5a06ffab91c58984c1afdf52da628f58", "count": 2]
                ] as [[String: Any]]
            ]
            if route == "quote" {
                #expect(actual == (expected as NSDictionary))
                return try JSONEncoder().encode(offer)
            }
            #expect(route == "start")
            expected["approved"] = true
            expected["maxCredits"] = 0
            expected["request"] = request
            expected["token"] = offer.token
            #expect(actual == (expected as NSDictionary))
            return try JSONEncoder().encode(queued)
        })
        let received = try await api.quote(selection)
        let result = try await api.start(selection, quote: received, request: request)
        #expect(result == queued)

        var other = book()
        other.title = "Café Night"
        other.author = "a writer"
        other.id = "another-edition"
        other.passages[2].spokenText = "Café 🎧"
        let revised = try AudiobookSelection(edition: other, range: 1..<4)
        #expect(revised.work == selection.work)
        #expect(revised.passages[1].hash != selection.passages[1].hash)
    }

    @Test func paidStartUsesTheApprovedSnapshotAndTruncatesTitleAtACharacterBoundary() async throws {
        var edition = book()
        let prefix = String(repeating: "a", count: 511)
        edition.title = prefix + "🎧!"
        let selection = try AudiobookSelection(edition: edition, range: 1..<4, model: "gpt-6.2-sol")
        edition.passages[1].spokenText = "Changed after approval"
        let offer = quote(credits: 17), queued = job(credits: 17)
        let api = AudiobookAPI(service: Fixture { route, body in
            #expect(route == "start")
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(fields["title"] as? String == prefix)
            #expect(fields["texts"] as? [String] == ["  Café.\n", "Cafe\u{301} 🎧", "終。"])
            #expect(fields["model"] as? String == "gpt-6.2-sol")
            #expect(fields["narrator"] == nil)
            #expect(fields["maxCredits"] as? Int == 17)
            #expect(fields["approved"] as? Bool == true)
            #expect(fields["archiveConsent"] as? String == "private-archive-v1")
            #expect(fields["audioReview"] == nil)
            return try JSONEncoder().encode(queued)
        })
        _ = try await api.start(selection, quote: offer, request: UUID().uuidString)
    }

    @Test func onlyAnApprovedPaidStartSendsTheOfferedAudioReviewVersion() async throws {
        let selection = try AudiobookSelection(edition: book(), range: 1..<4)
        var offer = quote(credits: 17)
        offer.audioReview = "astra-v1"
        let encoded = try JSONEncoder().encode(offer), queued = job(credits: 17)
        let api = AudiobookAPI(service: Fixture { route, body in
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            if route == "quote" {
                #expect(fields["audioReview"] == nil)
                return encoded
            }
            #expect(route == "start")
            #expect(fields["audioReview"] as? String == "astra-v1")
            return try JSONEncoder().encode(queued)
        })
        let received = try await api.quote(selection)
        #expect(received == offer)
        _ = try await api.start(selection, quote: received, request: UUID().uuidString)
    }

    @Test func unknownOrFreeAudioReviewCannotTriggerAnUpload() async throws {
        let selection = try AudiobookSelection(edition: book(), range: 1..<4)
        for (credits, mode) in [(17, "unknown"), (0, "astra-v1")] {
            var offer = quote(credits: credits)
            offer.audioReview = mode
            let encoded = try JSONEncoder().encode(offer)
            let api = AudiobookAPI(service: Fixture { route, _ in
                #expect(route == "quote")
                return encoded
            })
            await #expect(throws: AudiobookServiceError.invalidResponse) { try await api.quote(selection) }
            await #expect(throws: AudiobookServiceError.invalidResponse) {
                try await api.start(selection, quote: offer, request: UUID().uuidString)
            }
        }
    }

    @Test func repairUploadsOnlyRequestedPassagesFromTheApprovedRange() async throws {
        let selection = try AudiobookSelection(edition: book(), range: 1..<4)
        let offer = AudiobookQuote(token: "repair", credits: 7, balance: 20, total: 3, reused: 2,
                                   shared: true, available: true, narrator: nil, popular: nil, voices: [], uploads: [1])
        let queued = job(credits: 7)
        let api = AudiobookAPI(service: Fixture { route, body in
            #expect(route == "start")
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(fields["texts"] as? [String] == ["Cafe\u{301} 🎧"])
            #expect((fields["passages"] as? [Any])?.count == 3)
            return try JSONEncoder().encode(queued)
        })
        _ = try await api.start(selection, quote: offer, request: UUID().uuidString)
        for invalid: [Int]? in [nil, [], [1, 1], [2, 1], [-1], [3]] {
            var bad = offer
            bad.uploads = invalid
            await #expect(throws: AudiobookServiceError.invalidResponse) {
                try await api.start(selection, quote: bad, request: UUID().uuidString)
            }
        }
    }

    @Test func selectionAndEncodedOrderStayWithinServiceLimits() async throws {
        var edition = book()
        for invalid in [-1..<1, 1..<1, 2..<6] {
            #expect(throws: AudiobookServiceError.service("invalid_input")) {
                try AudiobookSelection(edition: edition, range: invalid)
            }
        }
        let tooLarge = AudiobookServiceError.service("too_large")
        edition.passages[0].spokenText = String(repeating: "🎧", count: 1_601)
        #expect(throws: tooLarge) { try AudiobookSelection(edition: edition, range: 0..<1) }
        edition.passages = Array(repeating: book().passages[0], count: 30_001)
        #expect(throws: tooLarge) { try AudiobookSelection(edition: edition, range: edition.passages.indices) }
        var passage = book().passages[0]
        passage.spokenText = "x" + String(repeating: "\u{1}", count: 1_599)
        edition.passages = Array(repeating: passage, count: 469)
        #expect(throws: tooLarge) { try AudiobookSelection(edition: edition, range: edition.passages.indices) }

        // JSON escaping can exceed the wire limit even when the scalar count is valid.
        let selection = try AudiobookSelection(edition: edition, range: 0..<460)
        let api = AudiobookAPI(service: Fixture { _, _ in
            Issue.record("Invalid order reached the transport")
            throw AudiobookServiceError.unavailable
        })
        await #expect(throws: tooLarge) {
            try await api.start(selection, quote: quote(credits: 736_000, total: 460), request: UUID().uuidString)
        }
        await #expect(throws: AudiobookServiceError.invalidResponse) {
            try await api.start(selection, quote: quote(), request: UUID().uuidString)
        }
    }

    @Test func castNamesRemainDistinctFromDirectorNotesAndRoleIDsAreUnique() throws {
        var status = job()
        let narrator = AudiobookStatus.Role(id: "narrator", name: "Narrator", voice: "Measured")
        status.cast = [narrator, .init(id: "mira", name: "ミラ", voice: "Bright")]
        try status.validate()
        let decoded = try JSONDecoder().decode(AudiobookStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded.cast?.last?.name == "ミラ")
        status.cast = [narrator, narrator]
        #expect(throws: AudiobookServiceError.invalidResponse) { try status.validate() }
    }

    @Test func statusRequiresContiguousValidatedPartsAndTheRequestedJob() async throws {
        func part(_ id: String, first: Int, starts: [Int] = [0]) -> AudiobookPart {
            AudiobookPart(id: id, sha256: String(repeating: "a", count: 64), frames: 100, first: first, starts: starts)
        }
        let first = part("one", first: 0)
        let rest = part("two", first: 1, starts: [0, 42])
        try job("running", completed: 1, parts: [first]).validate()
        try job("ready", completed: 3, parts: [first, rest]).validate()
        for invalid in [
            job("unknown"), job("ready"), job("running", completed: 1), job("failed", credits: 1, used: 2),
            job("running", completed: 1, parts: [part("one", first: 1)]),
            job("running", completed: 2, parts: [first, part("one", first: 1)]),
            job("ready", completed: 3, parts: [rest, first]),
            job("running", completed: 2, parts: [part("one", first: 0, starts: [0, 100])])
        ] {
            let api = AudiobookAPI(service: Fixture { _, _ in try JSONEncoder().encode(invalid) })
            await #expect(throws: AudiobookServiceError.invalidResponse) { try await api.status("job") }
        }
        let valid = job()
        let api = AudiobookAPI(service: Fixture { _, _ in try JSONEncoder().encode(valid) })
        await #expect(throws: AudiobookServiceError.invalidResponse) { try await api.cancel("different") }
    }

    @Test func jobActionsSendOnlyTheirIdentifiersAndVote() async throws {
        let cancelled = job("cancelled")
        let api = AudiobookAPI(service: Fixture { route, body in
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
            if route == "vote" {
                #expect(fields == (["id": "job", "recommend": true] as NSDictionary))
            } else {
                #expect(fields == (["id": route == "audio" ? "part" : "job"] as NSDictionary))
            }
            switch route {
            case "cancel": return try JSONEncoder().encode(cancelled)
            case "audio": return Data([1, 2, 3])
            case "delete", "vote": return Data("{}".utf8)
            default: throw AudiobookServiceError.invalidResponse
            }
        })
        #expect(try await api.cancel("job") == cancelled)
        try await api.vote("job", recommend: true)
        try await api.delete("job")
        #expect(try await api.audio("part") == Data([1, 2, 3]))
    }

    @Test func lostContributionResponsesCheckConsentWithoutRepeatingTheOffer() async throws {
        let part = AudiobookPart(id: "part", sha256: String(repeating: "a", count: 64), frames: 100,
                                 first: 0, starts: [0, 20, 75])
        for enabled in [true, false] {
            var current = job("ready", completed: 3, parts: [part])
            current.contribution = enabled ? "pending" : "eligible"
            let response = try JSONEncoder().encode(current)
            let api = AudiobookAPI(service: Fixture { route, data in
                let fields = try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
                if route == "contribute" {
                    #expect(fields == (["id": "job", "enabled": enabled, "consent": "reader-stream-v1"] as NSDictionary))
                    throw AudiobookServiceError.unavailable
                }
                #expect(route == "status")
                #expect(fields == (["id": "job"] as NSDictionary))
                return response
            })
            #expect(try await api.contribute("job", enabled: enabled) == current)
            let unchanged = AudiobookAPI(service: Fixture { route, _ in
                if route == "status" { return response }
                throw AudiobookServiceError.unavailable
            })
            await #expect(throws: AudiobookServiceError.unavailable) {
                try await unchanged.contribute("job", enabled: !enabled)
            }
        }
    }
}
