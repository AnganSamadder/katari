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

struct PremiumEstimateSelection: Equatable {
    let editionID: String
    let position: Int
    let voice: String
    let model: PremiumModel

    /// Keep the loaded view and its expanded disclosure while playback advances inside this range.
    func taskSelection(using previous: Self?, quote: PremiumChapterQuote?) -> Self {
        guard let previous, let quote, previous.editionID == editionID,
              quote.passages.contains(position), quote.voice == voice, quote.model == model else { return self }
        return previous
    }
}

private struct ChapterEstimate: View {
    let edition: Edition
    let position: Int
    @AppStorage("premium.voiceID") private var voice = ""
    @AppStorage("premium.model") private var model = PremiumModel.flash
    @State private var budget: PremiumLocalBudget?
    @State private var loaded: PremiumEstimateSelection?
    @State private var result: Result<PremiumChapterQuote, PremiumQuoteError>?

    var body: some View {
        let current = PremiumEstimateSelection(editionID: edition.id, position: position, voice: voice, model: model)
        let scope = current.taskSelection(using: loaded, quote: try? result?.get())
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
                let balance = await PremiumLocalBudget.read(from: PremiumEnvironment.budgetFile)
                let history: PremiumAttemptHistory
                switch balance {
                case let .available(_, recorded): history = recorded
                case .unavailable: history = .init()
                }
                let quote = try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice,
                                                                   model: model, history: history)
                try Task.checkCancellation()
                budget = balance
                result = .success(quote)
            } catch let error as PremiumQuoteError {
                guard !Task.isCancelled else { return }
                result = .failure(error)
            } catch { return }
            loaded = scope
        }
    }

    @ViewBuilder private func details(_ quote: PremiumChapterQuote) -> some View {
        Section("Narration chapter \(quote.chapter)") {
            if let title = quote.title, !title.isEmpty { Text(verbatim: title) }
            Text("Passages \(quote.passages.lowerBound + 1)–\(quote.passages.upperBound)")
            Text("\(quote.model.rawValue) · voice \(quote.voice)")
            Text("Characters to send: \(quote.characters)")
            if quote.hasRecordedAttempt {
                Text("This device recorded a previous narration request for some or all of this chapter. It may already have been billed.")
                    .accessibilityIdentifier("premium.recordedAttempt")
            }
            DisclosureGroup("Request details (\(quote.chunks.count))") {
                ForEach(quote.chunks.indices, id: \.self) { index in
                    let chunk = quote.chunks[index]
                    Text("Request \(index + 1) · passages \(chunk.passages.lowerBound + 1)–\(chunk.passages.upperBound + 1) · \(chunk.characters) characters · USD \(usd(chunk.characters * quote.model.microdollarsPerCharacter))")
                }
            }
        }
        Section("Estimated cost") {
            Text("USD \(usd(quote.microdollars)) at USD \(usd(quote.model.microdollarsPerCharacter * 1_000)) per 1,000 characters.")
            if let budget {
                switch budget {
                case let .available(remaining, _):
                    Text("Remaining local budget: USD \(usd(remaining))")
                    if quote.microdollars > remaining {
                        Text("The full chapter estimate exceeds the remaining local budget.")
                    }
                case .unavailable:
                    Text("The local budget could not be read.")
                }
            }
            Text("This estimate is calculated on this device. Account rates and credits may differ.")
        }
    }

    private func usd(_ microdollars: Int) -> String {
        (Double(microdollars) / 1_000_000).formatted(.number.precision(.fractionLength(2...6)))
    }
}
