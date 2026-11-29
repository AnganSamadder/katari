import SwiftUI

struct PlateImage: View {
    let plate: ReachedArtwork.Plate
    let files: EditionFiles
    let detail: Bool
    @Binding var zoom: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var decoded: CGImage?
    @State private var failed = false
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            canvas
            if detail {
                footer
            }
        }
    }

    private var footer: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if !plate.alt.isEmpty {
                    Text(verbatim: plate.alt).font(.callout).foregroundStyle(.secondary)
                }
                if decoded != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack { zoomControls }
                        VStack(alignment: .leading) { zoomControls }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 130)
    }

    private var canvas: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let pixels = pixelLimit(for: size)
            ZStack {
                if let decoded {
                    if detail {
                        zoomableImage(decoded, in: size)
                    } else {
                        Image(decorative: decoded, scale: 1).resizable().scaledToFit()
                    }
                } else if failed {
                    Label("Illustration unavailable", systemImage: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView("Loading illustration")
                }
            }
            .frame(width: size.width, height: size.height)
            .task(id: pixels) {
                do {
                    let image = try await ArtImageLoader.shared.image(for: plate, files: files, maxPixelSize: pixels)
                    try Task.checkCancellation()
                    decoded = image
                    failed = false
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
        }
    }

    @ViewBuilder
    private var zoomControls: some View {
        Button {
            zoom = max(1, zoom / 1.5)
        } label: {
            Image(systemName: "minus.magnifyingglass").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Zoom out")
        .disabled(zoom <= 1)
        Button {
            zoom = min(4, zoom * 1.5)
        } label: {
            Image(systemName: "plus.magnifyingglass").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Zoom in")
        .disabled(zoom >= 4)
        Button { zoom = 1 } label: {
            Text("Fit").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityHint("Resets the illustration to fit the panel")
        Text(zoom, format: .percent.precision(.fractionLength(0)))
            .monospacedDigit()
            .accessibilityLabel("Zoom level")
            .accessibilityValue(Text(zoom, format: .percent.precision(.fractionLength(0))))
    }

    private func pixelLimit(for size: CGSize) -> Int {
        let target = max(size.width, size.height) * displayScale * (detail ? 2 : 1)
        return Int(min(ceil(max(1, target) / 256) * 256, detail ? 3072 : 1536))
    }

    private func zoomableImage(_ image: CGImage, in size: CGSize) -> some View {
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let factor = min(4, max(1, zoom * magnification))
        return ScrollView([.horizontal, .vertical]) {
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: CGFloat(image.width) * scale * factor,
                       height: CGFloat(image.height) * scale * factor)
                .frame(minWidth: size.width, minHeight: size.height)
        }
        .defaultScrollAnchor(.center)
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, factor, _ in factor = value.magnification }
            .onEnded { value in zoom = min(4, max(1, zoom * value.magnification)) })
    }
}
