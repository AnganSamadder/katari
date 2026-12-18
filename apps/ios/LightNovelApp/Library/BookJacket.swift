import SwiftUI

struct ShelfCover: View {
    let book: ShelfBook
    let store: LibraryStore
    let width: CGFloat
    @State private var image: CGImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        let files = store.files(for: book.edition)
        let pixels = max(320, Int(width * scale * 1.65))
        let key = "\(files.directory.path):\(store.coverRevision(for: book.edition)?.uuidString ?? ""):\(pixels)"
        Group {
            if let image {
                Image(decorative: image, scale: scale).resizable().scaledToFit()
                    .clipShape(.rect(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.09)) }
            } else {
                BookJacket(title: book.title, author: book.author, editionID: book.id)
            }
        }
        .frame(width: width, height: width / 0.68)
        .shadow(color: .black.opacity(0.14), radius: 5, y: 3)
        .accessibilityHidden(true)
        .task(id: key) {
            image = nil
            let result: CGImage?
            if let resource = book.edition.coverResource {
                result = try? await ArtImageLoader.shared.image(resource: resource, files: files, maxPixelSize: pixels)
            } else if let data = store.matchedCover(for: book.edition) {
                result = try? await ArtImageLoader.shared.cover(data: data, pixels: pixels)
            } else { return }
            if !Task.isCancelled { image = result }
        }
    }
}

/// A typographic binding for editions without a publisher's jacket.
private struct BookJacket: View {
    let title: String
    let author: String
    let editionID: String

    private var cloth: Color {
        let shades = ["#255049", "#254768", "#804B35", "#5D405D"]
        let choice = UInt8(editionID.prefix(2), radix: 16) ?? 0
        return Color(readerHex: shades[Int(choice) % shades.count])
    }

    var body: some View {
        GeometryReader { frame in
            let width = frame.size.width
            ZStack(alignment: .leading) {
                Rectangle().fill(cloth.gradient)
                Canvas { context, size in
                    let sun = width * 0.24
                    context.fill(Path(ellipseIn: CGRect(x: width * 0.62, y: size.height * 0.49,
                                                        width: sun, height: sun)), with: .color(.white.opacity(0.64)))
                    for row in 0..<7 {
                        let y = size.height * 0.61 + CGFloat(row) * size.height * 0.028
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addQuadCurve(to: CGPoint(x: width, y: y - width * 0.06),
                                          control: CGPoint(x: width * 0.55, y: y + width * 0.14))
                        context.stroke(path, with: .color(.white.opacity(0.45)), lineWidth: width * 0.007)
                    }
                }
                Rectangle().fill(.black.opacity(0.14)).frame(width: width * 0.05)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: width * 0.16, weight: .medium, design: .serif))
                        .minimumScaleFactor(0.7).lineLimit(4)
                        .frame(maxHeight: frame.size.height * 0.38, alignment: .top)
                    Spacer(minLength: 0)
                    Text(author.uppercased()).font(.system(size: width * 0.066, weight: .semibold))
                        .tracking(width * 0.008).lineLimit(1)
                }
                .foregroundStyle(Color(readerHex: "#F6F1E8"))
                .padding(.leading, width * 0.13).padding(.trailing, width * 0.08)
                .padding(.vertical, frame.size.height * 0.08)
            }
        }
        .aspectRatio(0.68, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.1)) }
    }
}
