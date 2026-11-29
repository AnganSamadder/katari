import SwiftUI

struct PremiumDownloadsScreen: View {
    let store: PremiumDownloads
    @State private var clips: [PremiumDownloads.Clip]?
    @State private var selection: [PremiumDownloads.Clip] = []
    @State private var confirming = false
    @State private var retention = false
    @State private var disablingRetention = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Text(error)
                Button("Reload downloads") { Task { await refresh() } }
            }
            if PremiumEnvironment.connection != nil, PremiumEnvironment.budgetURL.isFileURL, retention || clips != nil {
                Section {
                    Toggle("Allow offline chapter storage", isOn: Binding(
                        get: { retention },
                        set: { value in
                            if value { setRetention(true) } else { disablingRetention = true }
                        }
                    ))
                    .accessibilityIdentifier("premium.retention")
                } footer: {
                    Text("After generating a chapter, choose Save chapter for offline playback in Premium voice. Each chapter requires your permission.")
                }
            }
            if let clips {
                if clips.isEmpty { Text("No saved premium clips") }
                ForEach(clips) { clip in
                    Button {
                        selection = [clip]
                        confirming = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: clip.book)
                                Text(verbatim: clip.chapter)
                                Text(detail(clip)).font(.footnote)
                            }
                            Spacer()
                            Image(systemName: "trash").foregroundStyle(.red)
                        }
                    }
                    .accessibilityLabel("Delete \(clip.book), \(clip.chapter), \(detail(clip))")
                }
                if !clips.isEmpty {
                    Button("Delete all saved clips", role: .destructive) {
                        selection = clips
                        confirming = true
                    }
                }
            } else if error == nil {
                ProgressView("Loading downloads")
            }
        }
        .disabled(busy)
        .navigationTitle("Premium downloads")
        .task { await refresh() }
        .alert("Turn off storage and delete saved clips?", isPresented: $disablingRetention) {
            Button("Cancel", role: .cancel) {}
            Button("Turn off and delete", role: .destructive) { setRetention(false) }
        } message: {
            Text("This removes saved premium clips from this device. Your spending history is kept.")
        }
        .alert(selection.count == 1 ? "Delete this saved clip?" : "Delete these saved clips?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                let selected = selection
                busy = true
                Task {
                    do { try await store.remove(selected); await refresh() }
                    catch {
                        await refresh()
                        self.error = "Some clips could not be deleted. Review the downloads and try again."
                    }
                    busy = false
                }
            }
        } message: {
            if selection.count == 1, let clip = selection.first {
                Text("\(clip.book) · \(clip.chapter)\n\(detail(clip))")
            } else { Text("Delete \(selection.count) saved clips from this device?") }
        }
    }

    private func detail(_ clip: PremiumDownloads.Clip) -> String {
        let size = clip.bytes.map { $0.formatted(.byteCount(style: .file)) } ?? "Size unavailable"
        return "\(clip.date.formatted()) · \(size)"
    }

    private func setRetention(_ allowed: Bool) {
        busy = true
        Task {
            do { try await store.setRetention(allowed); await refresh() }
            catch {
                await refresh()
                self.error = "Offline storage could not be updated completely. Review the saved clips and try again."
            }
            busy = false
        }
    }

    private func refresh() async {
        retention = await store.retentionAllowed
        do { clips = try await store.clips(); error = nil }
        catch { clips = nil; self.error = "Saved downloads could not be loaded." }
    }
}
