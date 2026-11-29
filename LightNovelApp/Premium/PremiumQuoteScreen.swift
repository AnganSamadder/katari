import SwiftUI

struct PremiumQuoteScreen: View {
    let edition: Edition
    let position: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let connection = PremiumEnvironment.connection, let store = PremiumEnvironment.preferenceStore {
                    if connection.status == .connected && connection.allowsCloudText {
                        ChapterEstimate(edition: edition, position: position)
                            .defaultAppStorage(store)
                    } else {
                        Text("To review a chapter estimate, connect a key and allow cloud text submission in Shelf Settings → Premium voice.")
                            .padding()
                    }
                } else {
                    Text("Premium voice connection is unavailable in this build.").padding()
                }
            }
            .navigationTitle("Premium voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct ChapterEstimate: View {
    let edition: Edition
    let position: Int
    @AppStorage("premium.voiceID") private var voice = ""
    @AppStorage("premium.model") private var model = PremiumModel.flash
    @State private var loaded: Scope?
    @State private var result: Result<PremiumChapterQuote, PremiumQuoteError>?

    private struct Scope: Equatable {
        let editionID: String
        let position: Int
        let voice: String
        let model: PremiumModel
    }

    var body: some View {
        let scope = Scope(editionID: edition.id, position: position, voice: voice, model: model)
        List {
            if loaded == scope, let result {
                switch result {
                case let .success(quote): details(quote)
                case let .failure(error): Text(error.localizedDescription)
                }
            } else {
                ProgressView("Calculating chapter estimate")
            }
        }
        .task(id: scope) {
            do {
                let quote = try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model)
                try Task.checkCancellation()
                result = .success(quote)
            } catch let error as PremiumQuoteError {
                guard !Task.isCancelled else { return }
                result = .failure(error)
            } catch { return }
            loaded = scope
        }
    }

    @ViewBuilder private func details(_ quote: PremiumChapterQuote) -> some View {
        Section("Chapter \(quote.chapter)") {
            if let title = quote.title, !title.isEmpty { Text(verbatim: title) }
            Text("Passages \(quote.passages.lowerBound + 1)–\(quote.passages.upperBound)")
            Text("\(quote.model.rawValue) · voice \(quote.voice)")
            Text("Characters to send: \(quote.characters)")
            DisclosureGroup("Request details (\(quote.chunks.count))") {
                ForEach(quote.chunks.indices, id: \.self) { index in
                    let chunk = quote.chunks[index]
                    Text("Request \(index + 1) · passages \(chunk.passages.lowerBound + 1)–\(chunk.passages.upperBound + 1) · \(chunk.characters) characters · USD \(usd(chunk.characters * quote.model.microdollarsPerCharacter))")
                }
            }
        }
        Section("Estimated cost") {
            Text("USD \(usd(quote.microdollars)) at USD \(usd(quote.model.microdollarsPerCharacter * 1_000)) per 1,000 characters.")
            Text("This estimate is calculated on this device. Account rates and credits may differ.")
        }
    }

    private func usd(_ microdollars: Int) -> String {
        (Double(microdollars) / 1_000_000).formatted(.number.precision(.fractionLength(2...6)))
    }
}
