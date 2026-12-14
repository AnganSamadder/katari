import CryptoKit
import Foundation

struct AudiobookSelection: Sendable, Equatable {
    struct Fingerprint: Codable, Sendable, Equatable {
        let hash: String
        let count: Int
    }

    let range: Range<Int>
    let work: String
    let language: String
    let title: String
    let texts: [String]
    let model: String
    let narrator: String?
    let chapters: [Int]
    let passages: [Fingerprint]

    init(edition: Edition, range: Range<Int>, model: String = "gpt-6.3-astra", narrator: String? = nil) throws {
        let language = edition.language.replacingOccurrences(of: "_", with: "-").lowercased()
        guard range.lowerBound >= 0, range.upperBound <= edition.passages.count, !range.isEmpty,
              language.range(of: #"\A[a-z]{2}(?:-[a-z0-9]{1,8})*\z"#, options: .regularExpression) != nil,
              ["gpt-6.3-astra", "gpt-6.2-sol"].contains(model),
              narrator.map(AudiobookVoice.validID) ?? true else { throw AudiobookServiceError.service("invalid_input") }
        guard range.count <= 30_000 else { throw AudiobookServiceError.service("too_large") }

        var chapters = [Int]()
        var texts = [String]()
        var passages = [Fingerprint]()
        var total = 0
        var nextChapter = range.lowerBound
        for index in range {
            try Task.checkCancellation()
            let text = edition.passages[index].spokenText
            let count = text.unicodeScalars.count
            guard count <= 1_600, total + count <= 750_000 else { throw AudiobookServiceError.service("too_large") }
            guard text.contains(where: { !$0.isWhitespace }) else { throw AudiobookServiceError.service("invalid_input") }
            if index == nextChapter {
                chapters.append(index - range.lowerBound)
                nextChapter = edition.spokenChapterEnd(at: index) ?? range.upperBound
            }
            total += count
            texts.append(text)
            passages.append(Fingerprint(hash: Self.digest(text), count: count))
        }

        // Only work metadata is normalized. Audio reuse requires byte-exact spoken text.
        func normalized(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased().precomposedStringWithCanonicalMapping
        }
        work = Self.digest("katari-work-v1\n\(normalized(edition.title))\n\(normalized(edition.author))")
        self.range = range
        self.language = String(language.prefix(2))
        title = edition.title
        self.texts = texts
        self.model = model
        self.narrator = narrator
        self.chapters = chapters
        self.passages = passages
    }

    private static let hex = Array("0123456789abcdef".utf8)

    private static func digest(_ value: String) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct AudiobookVoice: Codable, Sendable, Equatable {
    let voiceId: String
    let style: String

    fileprivate static func validID(_ value: String) -> Bool {
        value.range(of: #"\A[a-zA-Z0-9_-]{1,80}\z"#, options: .regularExpression) != nil
    }
}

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

    fileprivate func validate(for selection: AudiobookSelection) throws {
        guard !token.isEmpty, (0...750_000).contains(credits), balance >= 0, total == selection.passages.count,
              reused >= 0, reused <= total,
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
    struct Role: Codable, Sendable, Equatable, Identifiable {
        let id: String
        let name: String
        let voice: String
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
                  cast.allSatisfy({ AudiobookVoice.validID($0.id) && (1...64).contains($0.name.utf16.count)
                      && (1...200).contains($0.voice.utf16.count) }) else { throw AudiobookServiceError.invalidResponse }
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
