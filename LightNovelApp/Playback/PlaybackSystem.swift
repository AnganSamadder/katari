import MediaPlayer

@MainActor
final class PlaybackSystem {
    enum Command: Sendable, Equatable { case play, pause, toggle, previous, next, position(Double) }

    private weak var player: PlaybackCoordinator?
    private let title: String
    var privateLockScreen: Bool { didSet { publish() } }
    private var registrations: [(MPRemoteCommand, Any)] = []

    init(player: PlaybackCoordinator, title: String, privateLockScreen: Bool) {
        self.player = player
        self.title = title
        self.privateLockScreen = privateLockScreen

        let remote = MPRemoteCommandCenter.shared()
        let controls: [(MPRemoteCommand, Command)] = [
            (remote.playCommand, .play), (remote.pauseCommand, .pause),
            (remote.togglePlayPauseCommand, .toggle),
            (remote.previousTrackCommand, .previous), (remote.nextTrackCommand, .next)
        ]
        for (control, command) in controls {
            let target = control.addTarget { @Sendable [weak self] _ in
                self?.dispatch(command) ?? .noActionableNowPlayingItem
            }
            registrations.append((control, target))
        }
        let seek = remote.changePlaybackPositionCommand
        let target = seek.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return self?.dispatch(.position(event.positionTime)) ?? .noActionableNowPlayingItem
        }
        registrations.append((seek, target))
        remote.skipForwardCommand.isEnabled = false
        remote.skipBackwardCommand.isEnabled = false
        publish()
    }

    // MediaPlayer needs the result of the command before its handler returns.
    private nonisolated func dispatch(_ command: Command) -> MPRemoteCommandHandlerStatus {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { perform(command) }
        }
        return DispatchQueue.main.sync { perform(command) }
    }

    func perform(_ command: Command) -> MPRemoteCommandHandlerStatus {
        guard let player, !player.edition.passages.isEmpty else { return .noActionableNowPlayingItem }
        switch command {
        case .play:
            player.play()
            return player.isPlaying ? .success : .commandFailed
        case .pause:
            player.pause()
        case .toggle:
            return perform(player.isPlaying || player.hasPreview ? .pause : .play)
        case let .position(seconds):
            guard let timeline = player.audiobookTimeline, player.audiobookFrame != nil,
                  seconds.isFinite, seconds >= 0, seconds <= Double(timeline.frames) / Double(AudiobookTimeline.rate)
            else { return .noSuchContent }
            let frame = Int((seconds * Double(AudiobookTimeline.rate)).rounded())
            return player.seekAudiobook(toFrame: frame, in: timeline.id) ? .success : .commandFailed
        case .previous, .next:
            let next = player.position + (command == .previous ? -1 : 1)
            guard player.edition.passages.indices.contains(next) else { return .noSuchContent }
            return player.seek(to: next) ? .success : .commandFailed
        }
        return .success
    }

    func publish() {
        guard let player else { return }
        let remote = MPRemoteCommandCenter.shared()
        let hasBook = !player.edition.passages.isEmpty
        remote.playCommand.isEnabled = hasBook && !player.isPlaying
        remote.pauseCommand.isEnabled = player.isPlaying || player.hasPreview
        remote.togglePlayPauseCommand.isEnabled = hasBook
        remote.previousTrackCommand.isEnabled = player.position > 0
        remote.nextTrackCommand.isEnabled = player.position + 1 < player.edition.passages.count
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: privateLockScreen ? BrandConfig.displayName : title,
            MPNowPlayingInfoPropertyPlaybackRate: player.isPlaying ? player.rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: player.rate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        // Control Center has one track. Always use the full available recording
        // there, independent of the reader's preferred slider resolution.
        let frame = player.audiobookFrame
        remote.changePlaybackPositionCommand.isEnabled = frame != nil
        if let timeline = player.audiobookTimeline, let frame {
            info[MPMediaItemPropertyPlaybackDuration] = Double(timeline.frames) / Double(AudiobookTimeline.rate)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(frame) / Double(AudiobookTimeline.rate)
        } else if let clip = player.currentClip {
            info[MPMediaItemPropertyPlaybackDuration] = clip.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.clipOffset
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = hasBook ? info : nil
    }

    func disconnect() {
        guard !registrations.isEmpty else { return }
        player = nil
        for (command, target) in registrations {
            command.removeTarget(target)
            command.isEnabled = false
        }
        registrations.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    isolated deinit { disconnect() }
}
