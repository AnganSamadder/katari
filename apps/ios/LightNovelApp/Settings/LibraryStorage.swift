import SwiftUI

struct LibraryStorage: View {
    let files: [EditionFiles]
    @State private var measurement = Measurement.loading
    @State private var audiobookBytes: Int?
    @State private var confirmPurge = false
    @State private var purgeFailed = false

    private enum Measurement {
        case loading, ready(LibraryStorageTotals), unavailable
    }

    var body: some View {
        List {
            Section("Imported books") {
                row("Books", value: files.count.formatted())
                switch measurement {
                case .loading:
                    ProgressView("Calculating storage")
                case let .ready(totals):
                    row("Original EPUBs", value: totals.originals.formatted(.byteCount(style: .file)))
                    row("Reading copies and artwork", value: totals.copies.formatted(.byteCount(style: .file)))
                case .unavailable:
                    Text("The size of one or more book files could not be read.")
                }
            }
            NavigationLink("Manage downloaded narration") {
                PremiumDownloadsScreen(store: PremiumEnvironment.downloads)
            }
            if let audiobookBytes, audiobookBytes > 0 {
                Section("Audiobooks") {
                    row("Offline recordings", value: Int64(audiobookBytes).formatted(.byteCount(style: .file)))
                    Button("Remove audiobook downloads", role: .destructive) { confirmPurge = true }
                        .alert("Remove offline audiobook files?", isPresented: $confirmPurge) {
                            Button("Cancel", role: .cancel) {}
                            Button("Remove", role: .destructive) {
                                Task {
                                    purgeFailed = !(await AudiobookLibrary.shared.purgeDownloads())
                                    self.audiobookBytes = try? await AudiobookFiles.shared.storedBytes()
                                }
                            }
                        } message: {
                            Text("You’ll need the original .katariaudio files to import Mac recordings again. Recordings and credits in your account stay there.")
                        }
                }
            }
            if purgeFailed { Text("Some offline audio could not be removed. Try again.") }
        }
        .navigationTitle("On-device storage")
        .task { audiobookBytes = try? await AudiobookFiles.shared.storedBytes() }
        .task(id: files.map(\.directory), priority: .utility) {
            measurement = .loading
            do {
                let totals = try await LibraryStorageTotals.measure(files)
                try Task.checkCancellation()
                measurement = .ready(totals)
            } catch {
                if !Task.isCancelled { measurement = .unavailable }
            }
        }
    }
    private func row(_ title: LocalizedStringKey, value: String) -> some View {
        LabeledContent(title, value: value)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityValue(value)
    }
}

struct LibraryStorageTotals: Equatable, Sendable {
    var originals: Int64 = 0
    var copies: Int64 = 0

    @concurrent static func measure(_ files: [EditionFiles]) async throws -> Self {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var totals = Self()
        for edition in files {
            let root = try edition.directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard root.isDirectory == true, root.isSymbolicLink == false else { throw CocoaError(.fileReadUnknown) }
            var directories = [edition.directory]
            var foundOriginal = false
            var foundRendition = false
            while let directory = directories.popLast() {
                try Task.checkCancellation()
                let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
                for child in children {
                    try Task.checkCancellation()
                    let info = try child.resourceValues(forKeys: keys)
                    guard info.isSymbolicLink == false else { continue }
                    if info.isDirectory == true {
                        directories.append(child)
                    } else if info.isRegularFile == true {
                        guard let bytes = info.fileSize else { throw CocoaError(.fileReadUnknown) }
                        if directory == edition.directory && child.lastPathComponent == edition.original.lastPathComponent {
                            foundOriginal = true
                            totals.originals += Int64(bytes)
                        } else {
                            totals.copies += Int64(bytes)
                            if directory == edition.directory && child.lastPathComponent == edition.rendition.lastPathComponent {
                                foundRendition = true
                            }
                        }
                    }
                }
            }
            guard foundOriginal && foundRendition else { throw CocoaError(.fileReadNoSuchFile) }
        }
        return totals
    }
}
