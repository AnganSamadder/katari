import SwiftUI

enum ReaderTheme: String, CaseIterable, Codable, Identifiable {
    case system, paper, ink, sepia
    var id: Self { self }
    var label: String { self == .system ? "Follow system" : rawValue.capitalized }

    func colors(darkSystem: Bool) -> (surface: String, ink: String, context: String) {
        switch self {
        case .system: (darkSystem ? ReaderTheme.ink : .paper).colors(darkSystem: darkSystem)
        case .paper: ("#F6F1E8", "#25242B", "#6A6467")
        case .ink: ("#171B25", "#F2ECE2", "#A39DA5")
        case .sepia: ("#F1E3CB", "#352923", "#716156")
        }
    }
}

struct ReaderAppearance: Equatable {
    var theme: ReaderTheme = .system
    var fontScale = 1.0
    var lineSpacing = 1.5
    var margin = 20.0
    var usePublisherFont = true
    var darkSystem = false
    var increasedContrast = false
    var reduceMotion = false
}

extension Color {
    init(readerHex hex: String) {
        let bits = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(.sRGB, red: Double(bits >> 16) / 255,
                  green: Double((bits >> 8) & 255) / 255,
                  blue: Double(bits & 255) / 255)
    }
}
