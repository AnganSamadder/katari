import Foundation

enum AudiobookEnvironment {
    static let api: AudiobookAPI? = {
        #if READER_QA
        guard CommandLine.arguments.contains("--audiobook-qa") else { return nil }
        return AudiobookAPI(service: AudiobookFixture())
        #else
        return AudiobookHTTP.configured.map { AudiobookAPI(service: $0) }
        #endif
    }()
}

extension AudiobookStatus {
    var isActive: Bool { state == "queued" || state == "running" }
}
