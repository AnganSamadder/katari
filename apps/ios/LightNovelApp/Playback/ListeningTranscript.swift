import SwiftUI

/// Keep browsing independent from the audio cursor. Only a deliberate tap seeks.
struct ListeningTranscript: View {
    let player: PlaybackCoordinator
    var previewPassage: Int? = nil
    let serif: Bool
    let skipOpening: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var scrolling: ScrollPosition
    @Binding var browsing: Bool
    @State private var focus: LineLayout?
    @State private var opening: LineLayout?

    /// A few lines of Japanese or large text can fill the entire pane. Keep
    /// the first line visible and constrain both fades to the unused space.
    private struct LineLayout: Equatable {
        static let minimumHeight: CGFloat = 44
        let index: Int
        let height: CGFloat
        let pane: CGFloat

        var overflows: Bool { height > pane }
        var fade: CGFloat { max(0, min(0.14, (pane - height) / (2 * max(1, pane)))) }

        // Limit how far down centering can place the opening passage.
        // Keep a full tap target above the lower fade when both lines fit.
        func openingInset(spacing: CGFloat) -> CGFloat {
            let edge = pane * fade
            let available = pane - edge - height - spacing - Self.minimumHeight
            return max(edge, min(pane * 0.46, available.rounded(.down)))
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let roomy = size.width > 620 && size.height > 235
            let spacing: CGFloat = roomy ? 24 : 15
            let passage = previewPassage ?? player.position
            let start = player.edition.storyStart ?? 0
            let first = skipOpening && passage >= start ? start : 0
            let fade: CGFloat = !browsing && focus?.index == passage ? (focus?.fade ?? 0.14) : 0.14
            let topInset = if let opening, opening.index == first, opening.pane == size.height,
                              first + 1 < player.edition.passages.count {
                opening.openingInset(spacing: spacing)
            } else {
                size.height * 0.46
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: spacing) {
                    ForEach(first..<player.edition.passages.count, id: \.self) { index in
                        line(index, current: passage == index, roomy: roomy)
                            .onGeometryChange(for: LineLayout?.self) { proxy in
                                guard passage == index else { return nil }
                                return LineLayout(index: index, height: proxy.size.height, pane: size.height)
                            } action: { layout in
                                guard let layout, passage == index else { return }
                                if index == first { opening = layout }
                                let wasTall = focus?.index == index && focus?.overflows == true
                                focus = layout
                                if !browsing && wasTall != layout.overflows { center(index, animated: false) }
                            }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, roomy ? 36 : 22)
                .frame(maxWidth: 750, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.top, topInset)
                .padding(.bottom, size.height * 0.46)
            }
            .scrollIndicators(.hidden)
            .scrollPosition($scrolling)
            .accessibilityIdentifier("player.transcript")
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { browsing = true }
            }
            .mask {
                if reduceTransparency || contrast == .increased || typeSize.isAccessibilitySize || fade == 0 {
                    Rectangle()
                } else {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0), .init(color: .black, location: fade),
                        .init(color: .black, location: 1 - fade), .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
            }
            // During a picture fade the parent already proposes the final
            // size while the scroll view is still using its old viewport.
            .onScrollGeometryChange(for: CGSize?.self) { scroll in
                let pane = scroll.containerSize
                return abs(pane.height - size.height) < 1 && abs(pane.width - size.width) < 1 ? size : nil
            } action: { _, settled in
                if settled != nil && !browsing { center(passage, animated: false) }
            }
            .onChange(of: passage) { _, new in
                if !browsing || previewPassage != nil { center(new, animated: previewPassage == nil) }
            }
            .onChange(of: previewPassage != nil) { _, previewing in
                if previewing { browsing = false }
                center(passage, animated: false)
            }
            .onChange(of: player.seekRevision) {
                browsing = false
                center(player.position, animated: true)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if browsing {
                Button {
                    browsing = false
                    center(player.position, animated: true)
                } label: {
                    Label("Follow narration", systemImage: "waveform")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("player.follow")
            }
        }
    }

    private func center(_ index: Int, animated: Bool) {
        let long = focus?.index == index && focus?.overflows == true
        withAnimation(animated && !reduceMotion ? .easeInOut(duration: 0.38) : nil) {
            scrolling.scrollTo(id: index, anchor: long ? .top : .center)
        }
    }

    private func line(_ index: Int, current: Bool, roomy: Bool) -> some View {
        let passage = player.edition.passages[index].anchor.quote
        let inactive = contrast == .increased ? 0.78 : 0.59
        let choose = {
            if player.seek(to: index, restartCurrent: true) {
                browsing = false
                center(index, animated: true)
            }
        }
        return Text(verbatim: passage)
            .font(.system(roomy ? .title : .title2, design: serif ? .serif : .default, weight: .semibold))
            .lineSpacing(roomy ? 5 : 3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.white.opacity(current ? 1 : inactive))
            .animation(reduceMotion || previewPassage != nil ? nil : .easeInOut(duration: 0.26), value: current)
            .frame(maxWidth: .infinity, minHeight: LineLayout.minimumHeight, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: choose)
            .accessibilityIdentifier(current ? "player.currentPassage" : "player.line.\(index)")
            .accessibilityAddTraits(current ? .isSelected : [])
            .accessibilityHint("Jump to this passage")
            .accessibilityAction { choose() }
    }
}
