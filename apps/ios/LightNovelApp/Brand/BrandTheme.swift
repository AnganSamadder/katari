import SwiftUI

enum ReaderTheme: String, CaseIterable, Codable, Identifiable {
    case system, paper, ink, sepia
    var id: Self { self }
    var label: String { self == .system ? "Follow system" : rawValue.capitalized }

    func colors(darkSystem: Bool, increasedContrast: Bool = false) -> (surface: String, ink: String, context: String) {
        switch self {
        case .system: (darkSystem ? ReaderTheme.ink : .paper).colors(darkSystem: darkSystem, increasedContrast: increasedContrast)
        case .paper: ("#F6F1E8", "#25242B", increasedContrast ? "#504B4E" : "#6A6467")
        case .ink: ("#171B25", "#F2ECE2", increasedContrast ? "#C4BDC6" : "#A39DA5")
        case .sepia: ("#F1E3CB", "#352923", increasedContrast ? "#55473E" : "#716156")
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
