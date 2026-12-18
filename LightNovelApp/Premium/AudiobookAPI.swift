import Foundation

struct AudiobookQuote: Codable, Sendable, Equatable {
    let token: String
    let credits: Int
    let balance: Int
    let total: Int
    let reused: Int
    let shared: Bool
    let available: Bool
    let narrator: String?
    let popular: String?
    let voices: [AudiobookVoice]
    var uploads: [Int]? = nil
    var audioReview: String? = nil

    fileprivate func validate(for selection: AudiobookSelection) throws {
        guard !token.isEmpty, (0...750_000).contains(credits), balance >= 0, total == selection.passages.count,
              reused >= 0, reused <= total,
              audioReview == nil || (audioReview == "astra-v1" && credits > 0),
              narrator.map(AudiobookVoice.validID) ?? true, popular.map(AudiobookVoice.validID) ?? true,
              Set(voices.map(\.voiceId)).count == voices.count,
              voices.allSatisfy({ AudiobookVoice.validID($0.voiceId) && (1...200).contains($0.style.utf16.count) })
        else { throw AudiobookServiceError.invalidResponse }
        if let uploads {
            guard uploads == uploads.sorted(), Set(uploads).count == uploads.count,
                  uploads.allSatisfy({ selection.texts.indices.contains($0) }),
                  credits == 0 ? uploads.isEmpty : uploads.count >= total - reused
            else { throw AudiobookServiceError.invalidResponse }
        } else if reused > 0 && credits > 0 {
            throw AudiobookServiceError.invalidResponse
        }
    }
}

struct AudiobookStatus: Codable, Sendable, Equatable {
    struct Role: Codable, Sendable, Hashable, Identifiable {
        let id: String
        let name: String
        let voice: String
        var voiceKey: String? = nil
        // Other display names already present in the original chapter files.
        var aliases: [String]? = nil

        var hasValidAliases: Bool {
            guard let aliases else { return true }
            return aliases.count <= 8 && aliases.allSatisfy { (1...64).contains($0.utf16.count) }
        }
    }
    let id: String
    let state: String
    let total: Int
    let completed: Int
    let credits: Int
    let used: Int
    let shared: Bool
    let narrator: String?
    let parts: [AudiobookPart]
    let error: String?
    var recommended: Bool
    var catalogUnavailable: Bool? = nil
    var contribution: String? = nil
    var cast: [Role]? = nil
    var stopping: Bool? = nil

    func validate() throws {
        guard !id.isEmpty, ["queued", "running", "ready", "failed", "uncertain", "cancelled"].contains(state),
              (1...30_000).contains(total), (0...total).contains(completed), state != "ready" || completed == total,
              used >= 0, used <= credits, credits <= 750_000, narrator.map(AudiobookVoice.validID) ?? true,
              parts.count <= completed, Set(parts.map(\.id)).count == parts.count else {
            throw AudiobookServiceError.invalidResponse
        }
        if let error, error.range(of: #"\A[a-z][a-z0-9_]{0,63}\z"#, options: .regularExpression) == nil {
            throw AudiobookServiceError.invalidResponse
        }
        if let cast {
            guard cast.count <= 40, Set(cast.map(\.id)).count == cast.count,
                  cast.allSatisfy({ AudiobookVoice.validID($0.id) && $0.hasValidAliases && (1...64).contains($0.name.utf16.count)
                      && (1...200).contains($0.voice.utf16.count)
                      && ($0.voiceKey?.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil || $0.voiceKey == nil) }) else { throw AudiobookServiceError.invalidResponse }
        }
        var next = 0
        for part in parts {
            guard part.first == next, part.starts.count <= completed - next, (try? part.validate()) != nil else {
                throw AudiobookServiceError.invalidResponse
            }
            next += part.starts.count
        }
        guard next == completed else { throw AudiobookServiceError.invalidResponse }
    }
}

struct AudiobookAPI: Sendable {
    let service: any AudiobookTransport

    // The lookup and free reuse paths never encode the selection's raw text or metadata.
    private struct Request: Encodable {
        let work: String
        let language: String
        let model: String
        let narrator: String?
        let passages: [AudiobookSelection.Fingerprint]
        let chapters: [Int]
        var token: String?
        var request: String?
        var approved: Bool?
        var archiveConsent: String?
        var audioReview: String?
        var maxCredits: Int?
        var title: String?
        var texts: [String]?

        init(_ selection: AudiobookSelection) {
            work = selection.work
            language = selection.language
            model = selection.model
            narrator = selection.narrator
            passages = selection.passages
            chapters = selection.chapters
        }
    }

    func quote(_ selection: AudiobookSelection) async throws -> AudiobookQuote {
        let quote: AudiobookQuote = try await send("quote", Request(selection))
        try quote.validate(for: selection)
        return quote
    }

    func start(_ selection: AudiobookSelection, quote: AudiobookQuote, request: String) async throws -> AudiobookStatus {
        try quote.validate(for: selection)
        guard quote.available else { throw AudiobookServiceError.unavailable }
        guard UUID(uuidString: request) != nil else { throw AudiobookServiceError.service("invalid_input") }
        var body = Request(selection)
        body.token = quote.token
        body.request = request
        body.approved = true
        body.maxCredits = quote.credits
        if quote.credits > 0 {
            body.archiveConsent = "private-archive-v1"
            body.audioReview = quote.audioReview
            var title = String(selection.title.prefix(512))
            while title.utf16.count > 512 { title.removeLast() }
            body.title = title
            body.texts = quote.uploads?.map { selection.texts[$0] } ?? selection.texts
        }
        let result: AudiobookStatus = try await send("start", body)
        try result.validate()
        guard result.total == quote.total, result.credits <= quote.credits else { throw AudiobookServiceError.invalidResponse }
        return result
    }

    func status(_ id: String) async throws -> AudiobookStatus { try await job("status", id) }
    func cancel(_ id: String) async throws -> AudiobookStatus { try await job("cancel", id) }

    func receipt(request: String, token: String) async throws -> AudiobookStatus? {
        struct Receipt: Decodable {
            let status: AudiobookStatus?
            enum Key: String, CodingKey { case status }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Key.self)
                status = try fields.decode(AudiobookStatus?.self, forKey: .status)
            }
        }
        let response: Receipt = try await send("receipt", ["request": request, "token": token])
        try response.status?.validate()
        return response.status
    }

    private func job(_ route: String, _ id: String) async throws -> AudiobookStatus {
        let result: AudiobookStatus = try await send(route, ["id": id])
        try result.validate()
        guard result.id == id else { throw AudiobookServiceError.invalidResponse }
        return result
    }

    func delete(_ id: String) async throws {
        let result: [String: String] = try await send("delete", ["id": id])
        guard result.isEmpty else { throw AudiobookServiceError.invalidResponse }
    }

    func vote(_ id: String, recommend: Bool) async throws {
        struct Vote: Encodable {
            let id: String
            let recommend: Bool
        }
        let result: [String: String] = try await send("vote", Vote(id: id, recommend: recommend))
        guard result.isEmpty else { throw AudiobookServiceError.invalidResponse }
    }

    func contribute(_ id: String, enabled: Bool) async throws -> AudiobookStatus {
        struct Offer: Encodable {
            let id: String
            let enabled: Bool
            let consent = "reader-stream-v1"
        }
        func confirmed(_ status: AudiobookStatus) -> Bool {
            guard status.id == id, status.state == "ready", !status.shared else { return false }
            return enabled ? status.contribution == "pending" || status.contribution == "published"
                           : status.contribution == "eligible" || status.contribution == nil
        }
        do {
            let result: AudiobookStatus = try await send("contribute", Offer(id: id, enabled: enabled))
            try result.validate()
            guard confirmed(result) else { throw AudiobookServiceError.invalidResponse }
            return result
        } catch {
            // The response can be lost after an offer or withdrawal commits. Never repeat consent.
            guard !Task.isCancelled, let current = try? await status(id), confirmed(current) else { throw error }
            return current
        }
    }

    func audio(_ id: String) async throws -> Data {
        try await request("audio", ["id": id])
    }

    func authorize(_ id: String) async throws {
        let result: [String: String] = try await send("authorize", ["id": id])
        guard result.isEmpty else { throw AudiobookServiceError.invalidResponse }
    }

    private func request<Body: Encodable>(_ route: String, _ body: Body) async throws -> Data {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(body)
        guard data.count <= 4 * 1024 * 1024 else { throw AudiobookServiceError.service("too_large") }
        try Task.checkCancellation()
        return try await service.request(route, body: data)
    }

    private func send<Body: Encodable, Response: Decodable>(_ route: String, _ body: Body) async throws -> Response {
        let response = try await request(route, body)
        guard let value = try? JSONDecoder().decode(Response.self, from: response) else {
            throw AudiobookServiceError.invalidResponse
        }
        return value
    }
}
