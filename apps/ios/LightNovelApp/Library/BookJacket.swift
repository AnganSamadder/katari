import SwiftUI

/// A typographic library binding for editions without a separately indexed cover.
struct BookJacket: View {
    let title: String
    let author: String
    let editionID: String

    private var cloth: Color {
        let shades = ["#35524C", "#344B5E", "#60443D", "#534962"]
        let choice = UInt8(editionID.prefix(2), radix: 16) ?? 0
        return Color(readerHex: shades[Int(choice) % shades.count])
    }

    var body: some View {
        GeometryReader { frame in
            ZStack(alignment: .leading) {
                cloth
                Canvas { context, size in
                    var path = Path()
                    for row in 0..<7 {
                        let y = size.height * 0.57 + CGFloat(row) * 3
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addQuadCurve(to: CGPoint(x: size.width, y: y - 4),
                                          control: CGPoint(x: size.width * 0.55, y: y + 12))
                    }
                    context.stroke(path, with: .color(.white.opacity(0.33)), lineWidth: 0.6)
                }
                Rectangle().fill(.black.opacity(0.15)).frame(width: 5)
                VStack(alignment: .leading) {
                    Text(title).font(.system(size: frame.size.width * 0.18, design: .serif))
                        .minimumScaleFactor(0.7).lineLimit(4)
                    Spacer()
                    Text(author.uppercased()).font(.system(size: 7, weight: .semibold)).tracking(0.8).lineLimit(1)
                }
                .foregroundStyle(Color(readerHex: "#F6F1E8"))
                .padding(.leading, 13).padding(.trailing, 7).padding(.vertical, 12)
            }
        }
        .aspectRatio(0.68, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 3))
        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.primary.opacity(0.1)) }
        .accessibilityHidden(true)
    }
}
