import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Observation
import TunerCore
import VLCKit

enum AspectRatioMode: String, CaseIterable, Identifiable {
    case fit
    case fill
    case resize

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fit: return "Fit"
        case .fill: return "Fill"
        case .resize: return "Stretch"
        }
    }

    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .resize: return .resize
        }
    }

    var vlcFitMode: VLCMediaPlayer.VideoFitMode {
        switch self {
        case .fit: return .smaller
        case .fill: return .larger
        case .resize: return VLCMediaPlayer.VideoFitMode.none
        }
    }
}

struct MediaTrackOption: Identifiable, Hashable {
    let id: String
    let displayName: String
    let avOption: AVMediaSelectionOption?
    let vlcTrackIndex: Int?
}

struct StreamDiagnostics: Sendable {
    var resolution: String = "—"
    var indicatedBitrateMbps: String = "—"
    var observedBitrateMbps: String = "—"
    var droppedFrames: Int = 0
    var stalls: Int = 0
    var uri: String = ""
}

enum PlaybackStatus: Equatable {
    case idle
    case loading
    case playing
    case paused
    case buffering
    case failed(String)
}

private final class VLCDelegateBridge: NSObject, VLCMediaPlayerDelegate {
    var onStateChanged: ((VLCMediaPlayerState) -> Void)?
    var onBufferingChanged: ((Float) -> Void)?
    var onLengthChanged: ((Int64) -> Void)?
    var onRecordingStarted: (() -> Void)?
    var onRecordingStopped: ((URL?) -> Void)?

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        onStateChanged?(newState)
    }

    func mediaPlayerBufferingChanged(_ progress: Float) {
        onBufferingChanged?(progress)
    }

    func mediaPlayerLengthChanged(_ length: Int64) {
        onLengthChanged?(length)
    }

    func mediaPlayerStartedRecording(_ player: VLCMediaPlayer) {
        onRecordingStarted?()
    }

    func mediaPlayer(_ player: VLCMediaPlayer, recordingStoppedAt url: URL?) {
        onRecordingStopped?(url)
    }
}

@Observable
@MainActor
final class PlayerEngine {
    let player = AVPlayer()
    let vlcPlayer: VLCMediaPlayer
    let vlcVideoView: VLCVideoView
    let avPlayerView: PlayerContainerNSView

    var preferredBackend: PlaybackBackend = .vlc
    var activeBackend: PlaybackBackend = .vlc
    var bufferProfile: StreamBufferProfile = .balanced
    var preferredLanguage: PreferredLanguage = .none
    var currentItem: PlayableItem?
    var status: PlaybackStatus = .idle {
        didSet { syncNowPlaying() }
    }
    var playbackRate: Float = 1.0 {
        didSet {
            let clamped = max(0.5, min(2.0, playbackRate))
            if clamped != playbackRate { playbackRate = clamped }
            if activeBackend == .vlc {
                vlcPlayer.rate = clamped
            } else if player.rate > 0 {
                player.rate = clamped
            }
            syncNowPlaying()
        }
    }
    var resolutionBadge: String? = nil
    var isRecording: Bool = false
    var recordingElapsedSeconds: TimeInterval = 0
    var recordingLimitSeconds: TimeInterval? = nil
    var recordingTitle: String = ""
    var isMuted: Bool = false {
        didSet {
            player.isMuted = isMuted
            vlcPlayer.audio?.isMuted = isMuted
        }
    }
    var volume: Float = 1.0 {
        didSet {
            let clamped = max(0, min(1, volume))
            if clamped != volume { volume = clamped }
            player.volume = clamped
            vlcPlayer.audio?.volume = Int32(clamped * 100)
            if clamped > 0 && isMuted {
                isMuted = false
            }
        }
    }
    var aspectRatio: AspectRatioMode = .fit {
        didSet {
            vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
            vlcVideoView.fillScreen = (aspectRatio == .fill)
            avPlayerView.playerLayer.videoGravity = aspectRatio.videoGravity
        }
    }
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var isSeekable: Bool = false

    var audioTracks: [MediaTrackOption] = []
    var subtitleTracks: [MediaTrackOption] = []
    var selectedAudioTrackID: String?
    var selectedSubtitleTrackID: String?
    var diagnostics = StreamDiagnostics()
    var showExternalFallbackSuggestion = false
    var lastErrorDetail: String?
    var activeUserAgentLabel: String = "Default"
    var activeURLLabel: String = "—"

    var onProgressUpdate: ((PlayableItem, TimeInterval, TimeInterval) -> Void)?
    var onPlaybackEnded: ((PlayableItem) -> Void)?
    var onRecordingSaved: ((URL, String, String, TimeInterval) -> Void)?
    /// Observable transient message displayed by whichever stage currently owns the video surface.
    var osdMessage: OSDMessage?
    @ObservationIgnored private var nextOSDMessageID = 0
    @ObservationIgnored private var osdDismissTask: Task<Void, Never>?

    let mediaSession = MediaSessionController()

    @ObservationIgnored private let vlcDelegateBridge = VLCDelegateBridge()
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var periodicTimeObserver: Any?
    @ObservationIgnored private nonisolated(unsafe) var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var audibleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var legibleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var lastReportedSaveTime: Date = .distantPast
    @ObservationIgnored private var urlCandidates: [URL] = []
    @ObservationIgnored private var urlAttemptIndex = 0
    @ObservationIgnored private var uaCandidates: [String?] = [nil]
    @ObservationIgnored private var uaAttemptIndex = 0
    @ObservationIgnored private var isAdvancingFallback = false
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var currentResumeSeconds: TimeInterval?
    @ObservationIgnored private var didPlayCurrentAttempt = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private let maxReconnectAttempts = 4
    @ObservationIgnored private var playingStableTask: Task<Void, Never>?
    @ObservationIgnored private var attemptID = 0
    /// After a user seek, ignore engine time callbacks briefly so the scrubber doesn't jump back.
    @ObservationIgnored private var seekGraceUntil: Date = .distantPast
    /// VLCKit delivers state changes asynchronously; ignore the `.stopped` caused by our own stop().
    @ObservationIgnored private var ignoreVLCStopUntil: Date = .distantPast
    @ObservationIgnored private var recordingTimerTask: Task<Void, Never>?
    @ObservationIgnored private var recordingChannelName: String = ""

    init() {
        let videoView = VLCVideoView()
        videoView.backColor = .black
        videoView.fillScreen = false
        videoView.wantsLayer = true
        videoView.autoresizingMask = [.width, .height]
        self.vlcVideoView = videoView

        let avView = PlayerContainerNSView()
        avView.autoresizingMask = [.width, .height]
        avView.playerLayer.player = player
        avView.playerLayer.videoGravity = .resizeAspect
        self.avPlayerView = avView

        self.vlcPlayer = VLCMediaPlayer(options: [
            "--no-video-title-show",
            "--network-caching=3000",
            "--live-caching=3000",
            "--file-caching=2000",
            "--avcodec-hw=any",
            "--avcodec-threads=0",
            "--drop-late-frames",
            "--clock-jitter=0"
        ])
        self.vlcPlayer.drawable = videoView
        self.vlcPlayer.delegate = vlcDelegateBridge
        self.vlcPlayer.audio?.volume = Int32(volume * 100)
        self.vlcPlayer.videoFitMode = aspectRatio.vlcFitMode

        vlcDelegateBridge.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.handleVLCStateChange(newState)
            }
        }
        vlcDelegateBridge.onBufferingChanged = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .vlc, self.currentItem != nil else { return }
                if progress < 1.0 && self.status != .playing {
                    self.status = .buffering
                }
            }
        }
        vlcDelegateBridge.onLengthChanged = { [weak self] length in
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .vlc, let item = self.currentItem, !item.isLive, length > 0 else { return }
                self.duration = Double(length) / 1000
            }
        }
        vlcDelegateBridge.onRecordingStarted = { [weak self] in
            Task { @MainActor [weak self] in
                self?.isRecording = true
            }
        }
        vlcDelegateBridge.onRecordingStopped = { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let elapsed = self.recordingElapsedSeconds
                let title = self.recordingTitle
                let channel = self.recordingChannelName
                self.recordingTimerTask?.cancel()
                self.isRecording = false
                self.recordingElapsedSeconds = 0
                self.recordingLimitSeconds = nil
                if let url {
                    self.onRecordingSaved?(url, title, channel, elapsed)
                }
            }
        }

        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        observeAVPlayerState()
        startPeriodicTimeObserver()
    }

    /// Moves the single persistent video surface into `host` without recreating the VLCKit drawable.
    func attachVideoSurface(to host: NSView) {
        let activeView: NSView = activeBackend == .vlc ? vlcVideoView : avPlayerView
        let inactiveView: NSView = activeBackend == .vlc ? avPlayerView : vlcVideoView

        if inactiveView.superview === host {
            inactiveView.removeFromSuperview()
        }
        if activeView.superview !== host {
            activeView.removeFromSuperview()
            activeView.translatesAutoresizingMaskIntoConstraints = true
            activeView.frame = host.bounds
            activeView.autoresizingMask = [.width, .height]
            host.addSubview(activeView)
        } else if activeView.frame != host.bounds {
            activeView.frame = host.bounds
        }
        activeView.layoutSubtreeIfNeeded()
        if activeBackend == .vlc {
            if (vlcPlayer.drawable as? VLCVideoView) !== vlcVideoView {
                vlcPlayer.drawable = vlcVideoView
            }
            vlcVideoView.fillScreen = (aspectRatio == .fill)
            vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
        } else {
            if avPlayerView.playerLayer.player !== player {
                avPlayerView.playerLayer.player = player
            }
            avPlayerView.playerLayer.videoGravity = aspectRatio.videoGravity
        }
        activeView.needsLayout = true
        activeView.needsDisplay = true
    }

    func detachVideoSurface(from host: NSView) {
        if vlcVideoView.superview === host {
            vlcVideoView.removeFromSuperview()
        }
        if avPlayerView.superview === host {
            avPlayerView.removeFromSuperview()
        }
    }

    deinit {
        diagnosticsTask?.cancel()
        osdDismissTask?.cancel()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let token = periodicTimeObserver {
            player.removeTimeObserver(token)
        }
    }

    var isPlaying: Bool {
        status == .playing
    }

    func play(item: PlayableItem, backend: PlaybackBackend? = nil, resumeAt seconds: TimeInterval? = nil) {
        // Persist the outgoing item's position before any state is replaced.
        reportProgressIfNeeded(force: true)
        if let backend {
            preferredBackend = backend
        }
        activeBackend = preferredBackend
        urlCandidates = Self.expandedURLCandidates(for: item)
        urlAttemptIndex = 0
        uaCandidates = buildUserAgentCandidates(for: item, backend: activeBackend)
        uaAttemptIndex = 0
        currentResumeSeconds = (seconds ?? 0) > 5 ? seconds : nil
        reconnectAttempt = 0
        startCurrentAttempt(item: item)
    }

    func reload(withBackend override: PlaybackBackend? = nil) {
        guard let item = currentItem else { return }
        reportProgressIfNeeded(force: true)
        if let override {
            activeBackend = override
        } else {
            activeBackend = preferredBackend
        }
        urlCandidates = Self.expandedURLCandidates(for: item)
        urlAttemptIndex = 0
        uaCandidates = buildUserAgentCandidates(for: item, backend: activeBackend)
        uaAttemptIndex = 0
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        } else {
            currentResumeSeconds = nil
        }
        reconnectAttempt = 0
        startCurrentAttempt(item: item)
    }

    /// Saves the current VOD position immediately (e.g. on app quit).
    func flushProgress() {
        reportProgressIfNeeded(force: true)
    }

    func stop() {
        if isRecording {
            stopRecording()
        }
        reportProgressIfNeeded(force: true)
        stopBothEngines()
        currentItem = nil
        currentResumeSeconds = nil
        status = .idle
        playbackRate = 1.0
        resolutionBadge = nil
        currentTime = 0
        duration = 0
        isSeekable = false
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = nil
        selectedSubtitleTrackID = nil
        diagnostics = StreamDiagnostics()
        showExternalFallbackSuggestion = false
        lastErrorDetail = nil
        activeURLLabel = "—"
        syncNowPlaying()
    }

    func play() {
        guard currentItem != nil else { return }
        if activeBackend == .vlc {
            vlcPlayer.play()
            if playbackRate != 1.0 { vlcPlayer.rate = playbackRate }
        } else {
            player.play()
            if playbackRate != 1.0 { player.rate = playbackRate }
        }
        status = .playing
    }

    func pause() {
        guard currentItem != nil else { return }
        if activeBackend == .vlc {
            vlcPlayer.pause()
        } else {
            player.pause()
        }
        status = .paused
    }

    func togglePlayPause() {
        guard currentItem != nil else { return }
        if activeBackend == .vlc {
            if vlcPlayer.isPlaying {
                vlcPlayer.pause()
                status = .paused
            } else {
                vlcPlayer.play()
                if playbackRate != 1.0 { vlcPlayer.rate = playbackRate }
                status = .playing
            }
        } else {
            if player.rate > 0 {
                player.pause()
                status = .paused
            } else {
                player.play()
                if playbackRate != 1.0 { player.rate = playbackRate }
                status = .playing
            }
        }
    }

    func toggleMute() {
        isMuted.toggle()
        postOSDMessage(icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", text: isMuted ? "Muted" : "Unmuted")
    }

    func seek(to seconds: TimeInterval) {
        guard isSeekable, currentItem != nil else { return }
        var target = max(0, seconds)
        if duration > 0 {
            target = min(target, max(0, duration - 1))
        }
        if activeBackend == .vlc {
            vlcPlayer.time = VLCTime(number: NSNumber(value: Int64(target * 1000)))
        } else {
            let cmTarget = CMTime(seconds: target, preferredTimescale: 600)
            player.seek(to: cmTarget, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        currentResumeSeconds = nil
        currentTime = target
        seekGraceUntil = Date().addingTimeInterval(1.5)
    }

    func skip(by delta: TimeInterval) {
        guard isSeekable else { return }
        seek(to: currentTime + delta)
        let label = delta > 0 ? "+\(Int(delta))s" : "\(Int(delta))s"
        postOSDMessage(icon: delta > 0 ? "goforward.10" : "gobackward.10", text: label)
    }

    func cycleAspectRatio() {
        let all = AspectRatioMode.allCases
        if let idx = all.firstIndex(of: aspectRatio) {
            aspectRatio = all[(idx + 1) % all.count]
            postOSDMessage(icon: "aspectratio", text: "Aspect: \(aspectRatio.label)")
        }
    }

    func setPlaybackRate(_ rate: Float) {
        guard let item = currentItem, !item.isLive else { return }
        playbackRate = rate
        let formatted = rate == floor(rate) ? String(format: "%.0f×", rate) : String(format: "%.2g×", rate)
        postOSDMessage(icon: "speedometer", text: "Speed: \(formatted)")
    }

    func startRecording(toDirectory directory: URL, title: String, channelName: String, limitSeconds: TimeInterval?) {
        guard activeBackend == .vlc, currentItem != nil, !isRecording else { return }
        recordingTitle = title
        recordingChannelName = channelName
        recordingElapsedSeconds = 0
        recordingLimitSeconds = limitSeconds
        isRecording = true
        vlcPlayer.startRecording(atPath: directory.path)
        postOSDMessage(icon: "record.circle.fill", text: "Recording Started")

        recordingTimerTask?.cancel()
        recordingTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.isRecording else { break }
                self.recordingElapsedSeconds += 1
                if let limit = self.recordingLimitSeconds, self.recordingElapsedSeconds >= limit {
                    self.stopRecording()
                    break
                }
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        recordingTimerTask?.cancel()
        vlcPlayer.stopRecording()
        postOSDMessage(icon: "stop.circle.fill", text: "Recording Saved")
    }

    func postOSDMessage(icon: String, text: String) {
        nextOSDMessageID += 1
        let message = OSDMessage(id: nextOSDMessageID, icon: icon, text: text)
        osdMessage = message
        osdDismissTask?.cancel()
        osdDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled, self.osdMessage?.id == message.id else { return }
            self.osdMessage = nil
        }
    }

    private func syncNowPlaying() {
        mediaSession.updateNowPlaying(
            item: currentItem,
            isPlaying: status == .playing,
            currentTime: currentTime,
            duration: duration,
            rate: playbackRate
        )
    }

    func selectAudioTrack(_ track: MediaTrackOption) {
        if activeBackend == .vlc {
            if let idx = track.vlcTrackIndex {
                vlcPlayer.selectTrack(at: idx, type: .audio)
                selectedAudioTrackID = track.id
            }
        } else {
            guard let item = player.currentItem, let group = audibleGroup else { return }
            item.select(track.avOption, in: group)
            selectedAudioTrackID = track.id
        }
    }

    func selectSubtitleTrack(_ track: MediaTrackOption) {
        if activeBackend == .vlc {
            if let idx = track.vlcTrackIndex {
                vlcPlayer.selectTrack(at: idx, type: .text)
            } else {
                for t in vlcPlayer.textTracks {
                    t.isSelected = false
                }
            }
            selectedSubtitleTrackID = track.id
        } else {
            guard let item = player.currentItem, let group = legibleGroup else { return }
            item.select(track.avOption, in: group)
            selectedSubtitleTrackID = track.id
        }
    }

    // MARK: - Attempt Orchestration

    private func stopBothEngines() {
        cleanupAVObservers()
        probeTask?.cancel()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        playingStableTask?.cancel()
        diagnosticsTask?.cancel()
        isAdvancingFallback = false

        player.pause()
        player.replaceCurrentItem(with: nil)

        if vlcPlayer.isPlaying || vlcPlayer.state != .stopped {
            ignoreVLCStopUntil = Date().addingTimeInterval(1.0)
            vlcPlayer.stop()
        }
        vlcPlayer.media = nil
    }

    private func startCurrentAttempt(item: PlayableItem) {
        // Retries of the same item keep their saved position (pending resume wins over a 0s playhead).
        if currentItem?.id == item.id {
            reportProgressIfNeeded(force: true)
        }
        stopBothEngines()

        guard !urlCandidates.isEmpty else {
            currentItem = item
            status = .failed("No valid stream URL available.")
            return
        }

        let targetURL = urlCandidates[min(urlAttemptIndex, urlCandidates.count - 1)]
        let chosenUA = uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil

        attemptID += 1
        currentItem = item
        status = .loading
        playbackRate = 1.0
        resolutionBadge = nil
        currentTime = currentResumeSeconds ?? 0
        duration = 0
        isSeekable = false
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = nil
        selectedSubtitleTrackID = nil
        diagnostics = StreamDiagnostics(uri: Self.redactedURLString(targetURL))
        activeURLLabel = Self.redactedURLString(targetURL)
        activeUserAgentLabel = chosenUA ?? (activeBackend == .vlc ? "libVLC Default" : "Native AVPlayer")
        showExternalFallbackSuggestion = (activeBackend == .avPlayer && item.isLikelyUnsupportedByAVPlayer)
        didPlayCurrentAttempt = false

        if activeBackend == .vlc {
            startVLCPlayback(item: item, url: targetURL, userAgent: chosenUA)
        } else {
            startAVPlayback(item: item, url: targetURL, userAgent: chosenUA)
        }
        startDiagnosticsLoop()
        startWatchdog(for: item)
    }

    /// Fails over to the next URL/User-Agent if a stream never starts (some panels hang instead of erroring).
    private func startWatchdog(for item: PlayableItem) {
        watchdogTask?.cancel()
        let myAttempt = attemptID
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == item.id, !self.didPlayCurrentAttempt else { return }
            switch self.status {
            case .loading, .buffering:
                self.handleAttemptFailure(message: "Timed out waiting for the stream to start.", allowFallback: true)
            default:
                break
            }
        }
    }

    // MARK: - VLCKit Playback

    private func startVLCPlayback(item: PlayableItem, url: URL, userAgent: String?) {
        guard let media = VLCMedia(url: url) else {
            handleAttemptFailure(message: "VLCKit could not create media for URL.", allowFallback: true)
            return
        }
        // Tuned buffering + hardware decoding + auto deinterlacing for smooth 4K/UHD & interlaced live TV.
        media.addOption(":network-caching=\(item.isLive ? bufferProfile.vlcLiveCachingMs : bufferProfile.vlcVODCachingMs)")
        media.addOption(":live-caching=\(bufferProfile.vlcLiveCachingMs)")
        media.addOption(":file-caching=2000")
        media.addOption(":avcodec-hw=any")
        media.addOption(":avcodec-threads=0")
        media.addOption(":drop-late-frames")
        media.addOption(":deinterlace=-1")
        media.addOption(":http-reconnect")
        media.addOption(":http-forward-cookies")
        if let userAgent, !userAgent.isEmpty {
            media.addOption(":http-user-agent=\(userAgent)")
        }
        if (vlcPlayer.drawable as? VLCVideoView) !== vlcVideoView {
            vlcPlayer.drawable = vlcVideoView
        }
        vlcPlayer.media = media
        vlcPlayer.audio?.isMuted = isMuted
        vlcPlayer.audio?.volume = Int32(volume * 100)
        vlcVideoView.fillScreen = (aspectRatio == .fill)
        vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
        vlcPlayer.play()
    }

    private func handleVLCStateChange(_ newState: VLCMediaPlayerState) {
        guard activeBackend == .vlc, let item = currentItem else { return }
        switch newState {
        case .opening:
            if !didPlayCurrentAttempt {
                status = .loading
            }
        case .playing:
            didPlayCurrentAttempt = true
            lastErrorDetail = nil
            status = .playing
            isSeekable = !item.isLive && vlcPlayer.isSeekable
            applyPendingVLCResumeIfPossible()
            refreshVLCTracks()
            // Reset the reconnect counter only once playback stays stable for 15s.
            playingStableTask?.cancel()
            if reconnectAttempt > 0 {
                playingStableTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self, !Task.isCancelled, self.status == .playing, self.currentItem?.id == item.id else { return }
                    self.reconnectAttempt = 0
                }
            }
        case .paused:
            status = .paused
        case .error:
            if didPlayCurrentAttempt && attemptReconnect(for: item, reason: "Stream interrupted — reconnecting…") {
                return
            }
            handleAttemptFailure(message: "VLCKit could not play this stream.", allowFallback: true)
        case .stopped:
            guard !isAdvancingFallback, Date() >= ignoreVLCStopUntil, status != .idle else { return }
            if didPlayCurrentAttempt {
                if item.isLive {
                    if !attemptReconnect(for: item, reason: "Live stream ended — reconnecting…") {
                        status = .failed("Live stream ended.")
                    }
                    return
                }
                // VOD / catch-up: either the title finished or the connection dropped mid-way.
                let nearEnd = duration > 0 && currentTime >= duration - 20
                if nearEnd || duration <= 0 {
                    finishVODPlayback(item)
                } else if !attemptReconnect(for: item, reason: "Connection dropped — resuming…") {
                    status = .failed("Playback stopped unexpectedly.")
                }
            } else {
                switch status {
                case .loading, .buffering:
                    handleAttemptFailure(message: "Stream closed before playback started.", allowFallback: true)
                default:
                    break
                }
            }
        case .stopping, .nothingSpecial:
            break
        @unknown default:
            break
        }
    }

    private func finishVODPlayback(_ item: PlayableItem) {
        if duration > 0 {
            currentTime = duration
        }
        currentResumeSeconds = nil
        status = .paused
        reportProgressIfNeeded(force: true)
        onPlaybackEnded?(item)
    }

    private func applyPendingVLCResumeIfPossible() {
        guard let resume = currentResumeSeconds, didPlayCurrentAttempt, vlcPlayer.isSeekable else { return }
        currentResumeSeconds = nil
        guard resume > 5 else { return }
        vlcPlayer.time = VLCTime(number: NSNumber(value: Int64(resume * 1000)))
        currentTime = resume
        seekGraceUntil = Date().addingTimeInterval(2.0)
    }

    private func attemptReconnect(for item: PlayableItem, reason: String) -> Bool {
        guard reconnectAttempt < maxReconnectAttempts else { return false }
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delaySeconds = min(6.0, Double(attempt) * 1.5)
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        }
        status = .buffering
        lastErrorDetail = "\(reason) (attempt \(attempt)/\(maxReconnectAttempts))"
        isAdvancingFallback = true
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.currentItem?.id == item.id else { return }
            self.isAdvancingFallback = false
            self.startCurrentAttempt(item: item)
        }
        return true
    }

    private func refreshVLCTracks() {
        let aud = vlcPlayer.audioTracks
        audioTracks = aud.enumerated().map { idx, t in
            MediaTrackOption(id: "vlc-aud-\(t.trackId)", displayName: t.trackName, avOption: nil, vlcTrackIndex: idx)
        }
        selectedAudioTrackID = aud.first(where: { $0.isSelected }).map { "vlc-aud-\($0.trackId)" }
        applyPreferredAudioTrackIfNeeded()

        let txt = vlcPlayer.textTracks
        if txt.isEmpty {
            subtitleTracks = []
            selectedSubtitleTrackID = nil
        } else {
            var subs = [MediaTrackOption(id: "sub-off", displayName: "Off", avOption: nil, vlcTrackIndex: nil)]
            subs.append(contentsOf: txt.enumerated().map { idx, t in
                MediaTrackOption(id: "vlc-sub-\(t.trackId)", displayName: t.trackName, avOption: nil, vlcTrackIndex: idx)
            })
            subtitleTracks = subs
            selectedSubtitleTrackID = txt.first(where: { $0.isSelected }).map { "vlc-sub-\($0.trackId)" } ?? "sub-off"
        }
    }

    // MARK: - AVPlayer Playback

    private func startAVPlayback(item: PlayableItem, url: URL, userAgent: String?) {
        var options: [String: Any] = [:]
        var headers = item.httpHeaders
        headers.removeValue(forKey: "User-Agent")
        if let userAgent, !userAgent.isEmpty {
            headers["User-Agent"] = userAgent
        }
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }

        let asset = AVURLAsset(url: url, options: options)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = item.isLive ? bufferProfile.avLiveBufferSeconds : 15
        playerItem.preferredPeakBitRate = 0
        playerItem.canUseNetworkResourcesForLiveStreamingWhilePaused = false

        statusObservation = playerItem.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let itemStatus = observed.status
            let error = observed.error as NSError?
            let logComment = observed.errorLog()?.events.last?.errorComment
            let logStatus = observed.errorLog()?.events.last?.errorStatusCode
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleAVItemStatus(
                    itemStatus,
                    error: error,
                    logStatus: logStatus,
                    logComment: logComment,
                    item: item
                )
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer, let finished = self.currentItem else { return }
                if finished.isLive {
                    self.handleAttemptFailure(message: "Live stream ended unexpectedly.", allowFallback: true)
                } else {
                    self.status = .paused
                    self.onPlaybackEnded?(finished)
                }
            }
        }

        player.replaceCurrentItem(with: playerItem)
        player.play()
    }

    private func handleAVItemStatus(
        _ itemStatus: AVPlayerItem.Status,
        error: NSError?,
        logStatus: Int?,
        logComment: String?,
        item: PlayableItem
    ) {
        guard activeBackend == .avPlayer else { return }
        switch itemStatus {
        case .readyToPlay:
            lastErrorDetail = nil
            if let playerItem = player.currentItem {
                let dur = playerItem.duration.seconds
                if dur.isFinite && dur > 0 {
                    duration = dur
                    isSeekable = !item.isLive
                } else {
                    duration = 0
                    isSeekable = false
                }
                if let resume = currentResumeSeconds, resume > 5, isSeekable {
                    currentResumeSeconds = nil
                    seek(to: resume)
                }
                Task { [weak self] in
                    await self?.loadAVMediaTracks(for: playerItem)
                }
            }
            if player.rate > 0 {
                status = .playing
            }

        case .failed:
            let msg = error?.localizedDescription ?? "Unable to play this stream with AVPlayer."
            if let logStatus, logStatus != 0 {
                lastErrorDetail = "HTTP \(logStatus)\(logComment.map { " · \($0)" } ?? "") (UA: \(activeUserAgentLabel))"
            } else if let err = error {
                lastErrorDetail = "\(err.domain) (\(err.code)) · UA: \(activeUserAgentLabel)"
            }
            handleAttemptFailure(message: msg, allowFallback: true)

        case .unknown:
            status = .loading

        @unknown default:
            break
        }
    }

    // MARK: - Smart Fallback & Diagnostics

    private nonisolated static func expandedURLCandidates(for item: PlayableItem) -> [URL] {
        var urls: [URL] = []
        func append(_ url: URL?) {
            guard let url else { return }
            let clean = strippingDefaultPort(url)
            if !urls.contains(clean) {
                urls.append(clean)
            }
        }

        // First include any precomputed URLs (e.g. direct_source, alt server_info host)
        for candidate in item.urlCandidates {
            append(candidate)
        }

        // Synthesize Jellyfin.Xtream no-/live/ and standard /live/ variants even for cached channels
        if item.isLive {
            let baseList = urls
            for existing in baseList {
                let parts = existing.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                guard let scheme = existing.scheme, let host = existing.host else { continue }
                let port = existing.port.map { ":\($0)" } ?? ""
                let root = "\(scheme)://\(host)\(port)"

                if parts.count >= 4 && parts[0].lowercased() == "live" {
                    let user = parts[1]
                    let pass = parts[2]
                    let idPart = parts[3].split(separator: ".").first.map(String.init) ?? parts[3]
                    append(URL(string: "\(root)/\(user)/\(pass)/\(idPart)"))
                    append(URL(string: "\(root)/\(user)/\(pass)/\(idPart).m3u8"))
                    append(URL(string: "\(root)/\(user)/\(pass)/\(idPart).ts"))
                    append(URL(string: "\(root)/live/\(user)/\(pass)/\(idPart).m3u8"))
                    append(URL(string: "\(root)/live/\(user)/\(pass)/\(idPart).ts"))
                } else if parts.count == 3 {
                    let user = parts[0]
                    let pass = parts[1]
                    let idPart = parts[2].split(separator: ".").first.map(String.init) ?? parts[2]
                    append(URL(string: "\(root)/\(user)/\(pass)/\(idPart)"))
                    append(URL(string: "\(root)/\(user)/\(pass)/\(idPart).m3u8"))
                    append(URL(string: "\(root)/\(user)/\(pass)/\(idPart).ts"))
                    append(URL(string: "\(root)/live/\(user)/\(pass)/\(idPart).m3u8"))
                    append(URL(string: "\(root)/live/\(user)/\(pass)/\(idPart).ts"))
                }
            }
        }

        return urls
    }

    private func handleAttemptFailure(message: String, allowFallback: Bool) {
        guard let item = currentItem, !isAdvancingFallback else { return }

        if allowFallback {
            // Try next URL candidate first if it looks like a URL-path rejection (403/404), fast!
            if urlAttemptIndex + 1 < urlCandidates.count {
                urlAttemptIndex += 1
                let nextLabel = Self.redactedURLString(urlCandidates[urlAttemptIndex])
                status = .buffering
                lastErrorDetail = "Trying alternate path: \(nextLabel)…"
                isAdvancingFallback = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard let self, self.currentItem?.id == item.id else { return }
                    self.isAdvancingFallback = false
                    self.startCurrentAttempt(item: item)
                }
                return
            }

            // All URL shapes failed with current UA — try next User-Agent starting from candidate 0
            if uaAttemptIndex + 1 < uaCandidates.count {
                uaAttemptIndex += 1
                urlAttemptIndex = 0
                let nextUA = uaCandidates[uaAttemptIndex] ?? "Default"
                status = .buffering
                lastErrorDetail = "Retrying stream shapes with UA: \(nextUA)…"
                isAdvancingFallback = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard let self, self.currentItem?.id == item.id else { return }
                    self.isAdvancingFallback = false
                    self.startCurrentAttempt(item: item)
                }
                return
            }
        }

        showExternalFallbackSuggestion = true
        status = .failed(message)
        let primaryURL = urlCandidates.first ?? item.streamURL
        runFailureProbe(for: item, url: primaryURL, userAgent: uaCandidates.first ?? nil)
    }

    private func buildUserAgentCandidates(for item: PlayableItem, backend: PlaybackBackend) -> [String?] {
        var result: [String?] = []
        if let ua = item.userAgent?.nilIfBlank, ua != "Tuner/1.0 (macOS)" {
            result.append(ua)
        }
        let defaults: [String?] = backend == .vlc
            ? ["IPTVSmartersPro", "TiviMate/4.7.0", "VLC/3.0.21 LibVLC/3.0.21", "Lavf/58.76.100", nil]
            : [nil, "IPTVSmartersPro", "TiviMate/4.7.0", "VLC/3.0.21 LibVLC/3.0.21", "okhttp/4.9.3"]
        for candidate in defaults {
            if !result.contains(where: { $0 == candidate }) {
                result.append(candidate)
            }
        }
        return result
    }

    private func runFailureProbe(for item: PlayableItem, url: URL, userAgent: String?) {
        probeTask?.cancel()
        let uaLabel = userAgent ?? "Default"
        probeTask = Task { @MainActor [weak self] in
            let detail = await Self.probeHTTPStatus(url: url, userAgent: userAgent, uaLabel: uaLabel)
            guard let self, !Task.isCancelled, self.currentItem?.id == item.id else { return }
            if let detail {
                self.lastErrorDetail = detail
            }
        }
    }

    private nonisolated static func probeHTTPStatus(url: URL, userAgent: String?, uaLabel: String) async -> String? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.setValue("bytes=0-255", forHTTPHeaderField: "Range")
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { return nil }
            let server = http.value(forHTTPHeaderField: "Server").map { " · Server: \($0)" } ?? ""
            let contentType = http.value(forHTTPHeaderField: "Content-Type").map { " · \($0.split(separator: ";").first ?? "")" } ?? ""
            var finalNote = ""
            if let finalURL = http.url, finalURL.host != url.host {
                finalNote = " → \(redactedURLString(finalURL))"
            }

            var bodySnippet = ""
            if http.statusCode >= 400 {
                var collected = Data()
                for try await byte in bytes {
                    collected.append(byte)
                    if collected.count >= 2048 { break }
                }
                if let text = String(data: collected, encoding: .utf8) {
                    bodySnippet = cleanHTMLSnippet(text, sourceURL: url)
                }
            }

            let hint: String
            switch http.statusCode {
            case 401:
                hint = " — Credentials rejected."
            case 403:
                hint = bodySnippet.isEmpty ? " — Server denied access (IP/geo lock, blocked User-Agent, or connection limit)." : " — \"\(bodySnippet)\""
            case 404:
                hint = bodySnippet.isEmpty ? " — Stream not found." : " — \"\(bodySnippet)\""
            case 458:
                hint = " — Provider reports max connections reached."
            case 502, 503, 504:
                hint = " — Provider upstream offline."
            case 520...526:
                hint = " — Cloudflare/origin error."
            default:
                hint = bodySnippet.isEmpty ? "" : " — \"\(bodySnippet)\""
            }
            return "HTTP \(http.statusCode)\(server)\(contentType) · \(redactedURLString(url))\(finalNote)\(hint)"
        } catch {
            return "Probe failed: \(error.localizedDescription) (UA: \(uaLabel))"
        }
    }

    private nonisolated static func strippingDefaultPort(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let scheme = components.scheme?.lowercased()
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
            return components.url ?? url
        }
        return url
    }

    private nonisolated static func cleanHTMLSnippet(_ raw: String, sourceURL: URL) -> String {
        var text = raw
        if let titleRange = text.range(of: "<title[^>]*>(.*?)</title>", options: [.regularExpression, .caseInsensitive]) {
            text = String(text[titleRange])
        }
        text = text.replacingOccurrences(of: "<style[\\s\\S]*?</style>", with: " ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: " ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Never leak credentials if a server echoes the requested path inside its error page.
        let parts = sourceURL.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.count >= 3 {
            let start = ["live", "movie", "series", "timeshift"].contains(parts[0].lowercased()) ? 1 : 0
            if start + 1 < parts.count {
                for secret in [parts[start], parts[start + 1]] where secret.count >= 2 {
                    text = text.replacingOccurrences(of: secret, with: "***")
                }
            }
        }
        return String(text.prefix(160))
    }

    nonisolated static func redactedURLString(_ url: URL) -> String {
        let host = url.host ?? ""
        let port = url.port.map { ":\($0)" } ?? ""
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.count >= 4 && ["live", "movie", "series", "timeshift"].contains(parts[0].lowercased()) {
            let tail = parts.dropFirst(3).joined(separator: "/")
            return "\(url.scheme ?? "http")://\(host)\(port)/\(parts[0])/***/***/\(tail)"
        }
        if parts.count == 3 {
            return "\(url.scheme ?? "http")://\(host)\(port)/***/***/\(parts[2])"
        }
        return "\(url.scheme ?? "http")://\(host)\(port)\(url.path)"
    }

    private func loadAVMediaTracks(for playerItem: AVPlayerItem) async {
        let asset = playerItem.asset

        if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
            audibleGroup = group
            let current = playerItem.currentMediaSelection.selectedMediaOption(in: group)
            audioTracks = group.options.enumerated().map { idx, opt in
                MediaTrackOption(id: "aud-\(idx)-\(opt.displayName)", displayName: opt.displayName, avOption: opt, vlcTrackIndex: nil)
            }
            selectedAudioTrackID = audioTracks.first(where: { $0.avOption == current })?.id ?? audioTracks.first?.id
            applyPreferredAudioTrackIfNeeded()
        } else {
            audibleGroup = nil
            audioTracks = []
        }

        if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
            legibleGroup = group
            let current = playerItem.currentMediaSelection.selectedMediaOption(in: group)
            var options: [MediaTrackOption] = [
                MediaTrackOption(id: "sub-off", displayName: "Off", avOption: nil, vlcTrackIndex: nil)
            ]
            options.append(contentsOf: group.options.enumerated().map { idx, opt in
                MediaTrackOption(id: "sub-\(idx)-\(opt.displayName)", displayName: opt.displayName, avOption: opt, vlcTrackIndex: nil)
            })
            subtitleTracks = options
            selectedSubtitleTrackID = current.flatMap { sel in
                options.first(where: { $0.avOption == sel })?.id
            } ?? "sub-off"
        } else {
            legibleGroup = nil
            subtitleTracks = []
        }
    }

    private func observeAVPlayerState() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] avPlayer, _ in
            let control = avPlayer.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer, self.currentItem != nil else { return }
                if case .failed = self.status { return }
                switch control {
                case .playing:
                    self.status = .playing
                case .paused:
                    self.status = .paused
                case .waitingToPlayAtSpecifiedRate:
                    self.status = .buffering
                @unknown default:
                    break
                }
            }
        }
    }

    private func startPeriodicTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        periodicTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer, let playerItem = self.player.currentItem else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 && Date() >= self.seekGraceUntil {
                    self.currentTime = sec
                }
                let dur = playerItem.duration.seconds
                if dur.isFinite && dur > 0 {
                    self.duration = dur
                    if let item = self.currentItem, !item.isLive {
                        self.isSeekable = true
                    }
                }
                self.reportProgressIfNeeded(force: false)
            }
        }
    }

    private func startDiagnosticsLoop() {
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { continue }

                if self.activeBackend == .vlc {
                    if Date() >= self.seekGraceUntil, let ms = self.vlcPlayer.time.value?.doubleValue, ms >= 0 {
                        self.currentTime = ms / 1000
                    }
                    if let lenMs = self.vlcPlayer.media?.length.value?.doubleValue, lenMs > 0 {
                        self.duration = lenMs / 1000
                    }
                    if let item = self.currentItem, !item.isLive {
                        self.isSeekable = self.vlcPlayer.isSeekable && self.duration > 0
                        self.applyPendingVLCResumeIfPossible()
                    }
                    var snap = StreamDiagnostics(uri: self.activeURLLabel)
                    let size = self.vlcPlayer.videoSize
                    if size.width > 0 && size.height > 0 {
                        let tag = size.width >= 3800 ? " (4K)" : ""
                        snap.resolution = "\(Int(size.width)) × \(Int(size.height))\(tag)"
                        self.resolutionBadge = Self.badge(for: size)
                    }
                    if let stats = self.vlcPlayer.media?.statistics {
                        if stats.inputBitrate > 0 {
                            snap.observedBitrateMbps = String(format: "%.2f Mbps", Double(stats.inputBitrate) * 8.0)
                        }
                        if stats.demuxBitrate > 0 {
                            snap.indicatedBitrateMbps = String(format: "%.2f Mbps", Double(stats.demuxBitrate) * 8.0)
                        }
                        snap.droppedFrames = Int(stats.lostPictures)
                    }
                    self.diagnostics = snap
                    self.reportProgressIfNeeded(force: false)
                } else if let item = self.player.currentItem {
                    var snap = StreamDiagnostics(uri: self.activeURLLabel)
                    let size = item.presentationSize
                    if size.width > 0 && size.height > 0 {
                        let tag = size.width >= 3800 ? " (4K)" : ""
                        snap.resolution = "\(Int(size.width)) × \(Int(size.height))\(tag)"
                        self.resolutionBadge = Self.badge(for: size)
                    }
                    if let event = item.accessLog()?.events.last {
                        if event.indicatedBitrate > 0 {
                            snap.indicatedBitrateMbps = String(format: "%.2f Mbps", event.indicatedBitrate / 1_000_000)
                        }
                        if event.observedBitrate > 0 {
                            snap.observedBitrateMbps = String(format: "%.2f Mbps", event.observedBitrate / 1_000_000)
                        }
                        snap.droppedFrames = event.numberOfDroppedVideoFrames
                        snap.stalls = event.numberOfStalls
                    }
                    self.diagnostics = snap
                }
            }
        }
    }

    private func reportProgressIfNeeded(force: Bool) {
        guard let item = currentItem, !item.isLive else { return }
        // Don't clobber an existing resume point with 0 before playback/resume settles.
        guard currentTime >= 5 || (duration > 0 && currentTime >= duration * 0.94) else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastReportedSaveTime) >= 5 else { return }
        lastReportedSaveTime = now
        onProgressUpdate?(item, currentTime, duration)
    }

    /// Selects the preferred audio track (explicit Settings language, or English when playing from an English section).
    func applyPreferredAudioTrackIfNeeded() {
        guard audioTracks.count > 1 else { return }
        let targetLang: PreferredLanguage
        if preferredLanguage != .none {
            targetLang = preferredLanguage
        } else if let item = currentItem,
                  PreferredLanguage.english.matches(name: item.title, categoryName: item.subtitle) {
            targetLang = .english
        } else {
            return
        }

        if let current = audioTracks.first(where: { $0.id == selectedAudioTrackID }),
           Self.audioTrackMatches(current.displayName, language: targetLang) {
            return
        }
        if let match = audioTracks.first(where: { Self.audioTrackMatches($0.displayName, language: targetLang) }) {
            selectAudioTrack(match)
        }
    }

    private nonisolated static func audioTrackMatches(_ displayName: String, language: PreferredLanguage) -> Bool {
        if language.matches(text: displayName) { return true }
        // Audio track labels are often short ISO codes like "en", "eng", "English (5.1)"
        let tokens = displayName.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        switch language {
        case .english: return tokens.contains("EN") || tokens.contains("ENG") || tokens.contains("ENGLISH")
        case .french: return tokens.contains("FR") || tokens.contains("FRA") || tokens.contains("FRE") || tokens.contains("FRENCH")
        case .spanish: return tokens.contains("ES") || tokens.contains("ESP") || tokens.contains("SPA") || tokens.contains("SPANISH")
        case .german: return tokens.contains("DE") || tokens.contains("DEU") || tokens.contains("GER") || tokens.contains("GERMAN")
        case .italian: return tokens.contains("IT") || tokens.contains("ITA") || tokens.contains("ITALIAN")
        case .portuguese: return tokens.contains("PT") || tokens.contains("POR") || tokens.contains("PORTUGUESE")
        case .arabic: return tokens.contains("AR") || tokens.contains("ARA") || tokens.contains("ARABIC")
        default: return false
        }
    }

    private nonisolated static func badge(for size: CGSize) -> String? {
        if size.width >= 3800 || size.height >= 2100 { return "4K" }
        if size.width >= 1900 || size.height >= 1060 { return "1080p" }
        if size.width >= 1260 || size.height >= 700 { return "720p" }
        return nil
    }

    private func cleanupAVObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
