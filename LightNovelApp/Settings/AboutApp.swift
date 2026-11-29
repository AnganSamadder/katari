import SwiftUI

struct AboutApp: View {
    var body: some View {
        List {
            Section {
                Text(verbatim: BrandConfig.displayName)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text("Version \(version)")
                }
            }
            Section {
                Text("EPUB navigation by the Readium Foundation. The Lantern Ferry is an original demonstration edition.")
                NavigationLink("Open-source licenses") { LicenseNotices() }
            }
        }
        .navigationTitle("About")
    }
}

private struct LicenseNotices: View {
    private static let paragraphs: [String] = {
        guard let url = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n\n")
    }()

    var body: some View {
        ScrollView {
            if Self.paragraphs.isEmpty {
                Text("The license notices could not be loaded.")
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Self.paragraphs.indices, id: \.self) { index in
                        Text(verbatim: Self.paragraphs[index])
                    }
                }
                .font(.footnote)
                .textSelection(.enabled)
                .padding()
            }
        }
        .navigationTitle("Licenses")
    }
}
