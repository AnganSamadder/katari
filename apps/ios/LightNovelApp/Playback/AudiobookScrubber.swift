import SwiftUI
import UIKit

/// Hold the original bounds while a finger is down, even if playback crosses
/// into the next chapter. Only release (or a VoiceOver step) changes playback.
struct AudiobookScrubber: View {
    let player: PlaybackCoordinator
    let timeline: AudiobookTimeline
    @Binding var previewPassage: Int?
    @AppStorage("audio.seekScope") private var scope = AudiobookTimeline.Scope.chapter
    @State private var draft: Draft?

    private struct Draft {
        let bounds: Range<Int>
        let frame: Int
    }

    var body: some View {
        if let bounds = draft?.bounds ?? timeline.bounds(scope, at: player.position) {
            let frame = draft?.frame ?? player.audiobookFrame ?? bounds.lowerBound
            let elapsed = min(bounds.count, max(0, frame - bounds.lowerBound))
            let duration = Double(bounds.count) / Double(AudiobookTimeline.rate)
            let seconds = Double(elapsed) / Double(AudiobookTimeline.rate)
            VStack(spacing: 0) {
                SeekBar(seconds: seconds, duration: duration, description: "\(time(seconds)) of \(time(duration))") { value in
                    let next = target(value, in: bounds)
                    draft = Draft(bounds: bounds, frame: next)
                    previewPassage = timeline.target(at: next).passage
                } finish: { value in
                    if let value {
                        player.seekAudiobook(toFrame: target(value, in: bounds), in: timeline.id)
                    }
                    draft = nil
                    previewPassage = nil
                }
                .frame(height: 44)
                HStack {
                    Text(verbatim: time(seconds))
                        .accessibilityIdentifier("player.clipElapsed")
                    Spacer(minLength: 4)
                    Menu {
                        Picker("Seek within", selection: $scope) {
                            ForEach(AudiobookTimeline.Scope.allCases, id: \.self) { option in
                                Text(title(option)).tag(option)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(title(scope))
                            Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Seek within")
                    .accessibilityValue(title(scope))
                    .accessibilityIdentifier("player.seekScope")
                    Spacer(minLength: 4)
                    Text(verbatim: time(duration))
                        .accessibilityIdentifier("player.recordingDuration")
                }
                .font(.caption.monospacedDigit())
            }
            .onDisappear {
                draft = nil
                previewPassage = nil
            }
        }
    }

    private func target(_ seconds: Double, in bounds: Range<Int>) -> Int {
        let offset = Int((seconds * Double(AudiobookTimeline.rate)).rounded())
        return min(bounds.upperBound - 1, bounds.lowerBound + max(0, offset))
    }

    private func title(_ option: AudiobookTimeline.Scope) -> String {
        if option == .book, timeline.passages != player.edition.passages.indices { return "Recording" }
        return option.rawValue
    }

    private func time(_ seconds: Double) -> String {
        Duration.seconds(Int(seconds)).formatted(.time(pattern: seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// SwiftUI's editing callback can miss the end of a drag while the live
/// transcript is scrolling. Take the final value directly from the control.
private struct SeekBar: UIViewRepresentable {
    let seconds: Double
    let duration: Double
    let description: String
    let preview: (Double) -> Void
    let finish: (Double?) -> Void

    func makeUIView(context: Context) -> AudiobookSlider {
        let slider = AudiobookSlider()
        slider.accessibilityLabel = "Audio position"
        slider.accessibilityIdentifier = "player.clipPosition"
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateUIView(_ slider: AudiobookSlider, context: Context) {
        slider.preview = preview
        slider.finish = finish
        slider.accessibilityValue = description
        guard !slider.dragging else { return }
        slider.maximumValue = Float(duration)
        slider.value = Float(seconds)
    }
}

final class AudiobookSlider: UISlider {
    var preview: ((Double) -> Void)?
    var finish: ((Double?) -> Void)?
    private(set) var dragging = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        addTarget(self, action: #selector(begin), for: .touchDown)
        addTarget(self, action: #selector(changed), for: .valueChanged)
        addTarget(self, action: #selector(end), for: [.touchUpInside, .touchUpOutside])
        addTarget(self, action: #selector(cancel), for: .touchCancel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func begin() {
        dragging = true
        preview?(Double(value))
    }

    @objc private func changed() {
        if dragging { preview?(Double(value)) }
        else { finish?(Double(value)) }
    }

    @objc private func end() {
        dragging = false
        finish?(Double(value))
    }

    @objc private func cancel() {
        dragging = false
        finish?(nil)
    }

    override func accessibilityIncrement() { finish?(min(Double(maximumValue), Double(value) + 5)) }
    override func accessibilityDecrement() { finish?(max(0, Double(value) - 5)) }
}
