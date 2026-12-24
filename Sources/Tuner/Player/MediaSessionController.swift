import Foundation
import IOKit.pwr_mgt
import MediaPlayer
import TunerCore

@MainActor
final class MediaSessionController {
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion = false

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onSeek: ((TimeInterval) -> Void)?

    init() {
        setupRemoteCommands()
    }

    deinit {
        if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
        }
    }

    func setPreventDisplaySleep(_ prevent: Bool, reason: String = "Tuner video playback") {
        if prevent && !hasSleepAssertion {
            var assertionID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &assertionID
            )
            if result == kIOReturnSuccess {
                sleepAssertionID = assertionID
                hasSleepAssertion = true
            }
        } else if !prevent && hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
    }

    func updateNowPlaying(
        item: PlayableItem?,
        isPlaying: Bool,
        currentTime: TimeInterval,
        duration: TimeInterval,
        rate: Float
    ) {
        let center = MPNowPlayingInfoCenter.default()
        guard let item else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            setPreventDisplaySleep(false)
            return
        }

        setPreventDisplaySleep(isPlaying, reason: "Playing \(item.title)")

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.subtitle.isEmpty ? "Tuner" : item.subtitle,
            MPNowPlayingInfoPropertyIsLiveStream: item.isLive,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0
        ]
        if !item.isLive && duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    private func setupRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()

        commands.playCommand.isEnabled = true
        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPlay?() }
            return .success
        }

        commands.pauseCommand.isEnabled = true
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPause?() }
            return .success
        }

        commands.togglePlayPauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onTogglePlayPause?() }
            return .success
        }

        commands.nextTrackCommand.isEnabled = true
        commands.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onNext?() }
            return .success
        }

        commands.previousTrackCommand.isEnabled = true
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPrevious?() }
            return .success
        }

        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.onSeek?(posEvent.positionTime) }
            return .success
        }
    }
}
