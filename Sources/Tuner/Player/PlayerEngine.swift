import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Network
import Observation
import TunerCore
import VLCKit

enum AspectRatioMode: String, Codable, CaseIterable, Identifiable {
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

struct StreamDiagnostics: Equatable, Sendable {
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
    case ended
    case failed(String)
}

private final class CallbackGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }
}

private final class VLCDelegateBridge: NSObject, VLCMediaPlayerDelegate {
    private let lock = NSLock()
    private var _generation = 0

    /// Thread-safe attempt generation. VLCKit callbacks arrive off the main actor; the engine
    /// sets this when an attempt starts or stops and captures it when each callback fires.
    var generation: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _generation
        }
        set {
            lock.lock()
            _generation = newValue
            lock.unlock()
        }
    }

    var onStateChanged: ((VLCMediaPlayerState, Int) -> Void)?
    var onBufferingChanged: ((Float, Int) -> Void)?
    var onLengthChanged: ((Int64, Int) -> Void)?
    var onRecordingStarted: (() -> Void)?
    var onRecordingStopped: ((URL?) -> Void)?

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        onStateChanged?(newState, generation)
    }

    func mediaPlayerBufferingChanged(_ progress: Float) {
        onBufferingChanged?(progress, generation)
    }

    func mediaPlayerLengthChanged(_ length: Int64) {
        onLengthChanged?(length, generation)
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
            if isMuted != oldValue { onPreferencesChanged?() }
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
            if clamped != oldValue { onPreferencesChanged?() }
        }
    }
    var aspectRatio: AspectRatioMode = .fit {
        didSet {
            vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
            vlcVideoView.fillScreen = (aspectRatio == .fill)
            avPlayerView.playerLayer.videoGravity = aspectRatio.videoGravity
            if aspectRatio != oldValue { onPreferencesChanged?() }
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
    /// Final error detail shown after playback has failed.
    var lastErrorDetail: String?
    /// Transient in-progress text (retry, reconnect, waiting for network) shown under the spinner.
    var statusMessage: String?
    var activeUserAgentLabel: String = "Default"
    var activeURLLabel: String = "—"

    var onProgressUpdate: ((PlayableItem, TimeInterval, TimeInterval) -> Void)?
    var onPlaybackEnded: ((PlayableItem) -> Void)?
    var onRecordingSaved: ((URL, String, String, TimeInterval) -> Void)?
    /// Called when volume, mute, or aspect ratio changes so the app can persist preferences.
    var onPreferencesChanged: (() -> Void)?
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
    @ObservationIgnored private var fallbackTask: Task<Void, Never>?
    @ObservationIgnored private var startupBudgetTask: Task<Void, Never>?
    @ObservationIgnored private var avStallTask: Task<Void, Never>?
    @ObservationIgnored private var startupBudgetItemID: String?
    @ObservationIgnored private var currentVLCMedia: VLCMedia?
    @ObservationIgnored private var currentAVPlayerItem: AVPlayerItem?
    @ObservationIgnored private var avNotificationObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var activeVLCGeneration: Int?
    @ObservationIgnored private var nextVLCGeneration = 0
    @ObservationIgnored private var activeAVGeneration: Int?
    @ObservationIgnored private var nextAVGeneration = 0
    @ObservationIgnored private let avGenerationBox = CallbackGeneration()
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var isNetworkAvailable = true
    @ObservationIgnored private var isWaitingForNetwork = false
    @ObservationIgnored private var isReconnecting = false
    @ObservationIgnored private var wasLivePlayingBeforeSleep = false
    @ObservationIgnored private var vlcStallActive = false
    @ObservationIgnored private var vlcStallCount = 0
    @ObservationIgnored private var lastVLCPlaybackPosition: TimeInterval?
    @ObservationIgnored private var lastVLCAdvanceDate: Date = Date()
    @ObservationIgnored private var avStallDetected = false
    @ObservationIgnored private nonisolated(unsafe) var sleepObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var currentResumeSeconds: TimeInterval?
    @ObservationIgnored private var didPlayCurrentAttempt = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private let maxReconnectAttempts = 4
    @ObservationIgnored private var playingStableTask: Task<Void, Never>?
    @ObservationIgnored private var attemptID = 0
    /// After a user seek, ignore engine time callbacks briefly so the scrubber doesn't jump back.
    @ObservationIgnored private var seekGraceUntil: Date = .distantPast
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

        vlcDelegateBridge.onStateChanged = { [weak self] newState, generation in
            Task { @MainActor [weak self] in
                guard let self, self.activeVLCGeneration == generation else { return }
                self.handleVLCStateChange(newState)
            }
        }
        vlcDelegateBridge.onBufferingChanged = { [weak self] progress, generation in
            Task { @MainActor [weak self] in
                guard let self, self.activeVLCGeneration == generation,
                      self.activeBackend == .vlc, self.currentItem != nil else { return }
                self.handleVLCBufferingChange(progress)
            }
        }
        vlcDelegateBridge.onLengthChanged = { [weak self] length, generation in
            Task { @MainActor [weak self] in
                guard let self, self.activeVLCGeneration == generation,
                      self.activeBackend == .vlc, let item = self.currentItem,
                      !item.isLive, length > 0 else { return }
                self.updateDuration(Double(length) / 1000)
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
        startNetworkMonitoring()
        observeSleepWake()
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
        startupBudgetTask?.cancel()
        fallbackTask?.cancel()
        avStallTask?.cancel()
        pathMonitor.cancel()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        for observer in avNotificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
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
        isWaitingForNetwork = false
        isReconnecting = false
        statusMessage = nil
        startStartupBudget(for: item)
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
        isWaitingForNetwork = false
        isReconnecting = false
        statusMessage = nil
        startStartupBudget(for: item)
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
        startupBudgetTask?.cancel()
        startupBudgetTask = nil
        stopBothEngines()
        currentItem = nil
        currentResumeSeconds = nil
        isWaitingForNetwork = false
        isReconnecting = false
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
        statusMessage = nil
        activeURLLabel = "—"
        syncNowPlaying()
    }

    func play() {
        guard let item = currentItem else { return }
        if status == .ended {
            restartFromBeginning(item)
            return
        }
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
        guard let item = currentItem else { return }
        if status == .ended {
            restartFromBeginning(item)
            return
        }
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

    private func restartFromBeginning(_ item: PlayableItem) {
        reportProgressIfNeeded(force: true)
        urlAttemptIndex = 0
        uaAttemptIndex = 0
        reconnectAttempt = 0
        currentResumeSeconds = nil
        currentTime = 0
        lastErrorDetail = nil
        statusMessage = nil
        isWaitingForNetwork = false
        isReconnecting = false
        startStartupBudget(for: item)
        startCurrentAttempt(item: item)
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
        invalidateVLCGeneration()
        invalidateAVGeneration()
        cleanupAVObservers()
        probeTask?.cancel()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        fallbackTask?.cancel()
        playingStableTask?.cancel()
        diagnosticsTask?.cancel()
        avStallTask?.cancel()
        avStallTask = nil
        fallbackTask = nil
        isAdvancingFallback = false
        currentVLCMedia = nil
        currentAVPlayerItem = nil
        vlcStallActive = false
        avStallDetected = false

        player.pause()
        player.replaceCurrentItem(with: nil)

        if vlcPlayer.isPlaying || vlcPlayer.state != .stopped {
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
            statusMessage = nil
            cancelStartupBudget()
            status = .failed("No valid stream URL available.")
            return
        }

        let targetURL = urlCandidates[min(urlAttemptIndex, urlCandidates.count - 1)]
        let chosenUA = uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil

        attemptID += 1
        activateCallbackGenerations()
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
        vlcStallActive = false
        vlcStallCount = 0
        lastVLCPlaybackPosition = nil
        lastVLCAdvanceDate = Date()
        avStallDetected = false

        if activeBackend == .vlc {
            startVLCPlayback(item: item, url: targetURL, userAgent: chosenUA)
        } else {
            startAVPlayback(item: item, url: targetURL, userAgent: chosenUA)
        }
        startDiagnosticsLoop()
        startWatchdog(for: item)
    }

    private func activateCallbackGenerations() {
        nextVLCGeneration += 1
        vlcDelegateBridge.generation = nextVLCGeneration
        activeVLCGeneration = nextVLCGeneration

        nextAVGeneration += 1
        avGenerationBox.value = nextAVGeneration
        activeAVGeneration = nextAVGeneration
    }

    private func invalidateVLCGeneration() {
        activeVLCGeneration = nil
        nextVLCGeneration += 1
        vlcDelegateBridge.generation = nextVLCGeneration
    }

    private func invalidateAVGeneration() {
        activeAVGeneration = nil
        nextAVGeneration += 1
        avGenerationBox.value = nextAVGeneration
    }

    private func startStartupBudget(for item: PlayableItem) {
        startupBudgetTask?.cancel()
        startupBudgetItemID = item.id
        startupBudgetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard let self, !Task.isCancelled,
                  self.currentItem?.id == item.id,
                  self.startupBudgetItemID == item.id,
                  !self.didPlayCurrentAttempt else { return }
            switch self.status {
            case .loading, .buffering:
                self.failStartupBudget(item: item)
            default:
                break
            }
        }
    }

    private func failStartupBudget(item: PlayableItem) {
        fallbackTask?.cancel()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        startupBudgetTask?.cancel()
        startupBudgetTask = nil
        isAdvancingFallback = false
        isWaitingForNetwork = false
        stopBothEngines()
        statusMessage = nil
        showExternalFallbackSuggestion = true
        status = .failed("Timed out after 45 seconds — the server never started the stream.")
        let primaryURL = urlCandidates.first ?? item.streamURL
        runFailureProbe(for: item, url: primaryURL, userAgent: uaCandidates.first ?? nil)
    }

    private func cancelStartupBudget() {
        startupBudgetTask?.cancel()
        startupBudgetTask = nil
        startupBudgetItemID = nil
    }

    /// Fails over to the next URL/User-Agent if a stream never starts (some panels hang instead of erroring).
    private func startWatchdog(for item: PlayableItem) {
        watchdogTask?.cancel()
        let myAttempt = attemptID
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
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
        currentVLCMedia = media
        vlcPlayer.media = media
        vlcPlayer.audio?.isMuted = isMuted
        vlcPlayer.audio?.volume = Int32(volume * 100)
        vlcVideoView.fillScreen = (aspectRatio == .fill)
        vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
        vlcPlayer.play()
    }

    private func handleVLCBufferingChange(_ progress: Float) {
        guard status != .paused, status != .idle, status != .ended,
              Date() >= seekGraceUntil else { return }
        if progress < 1.0 {
            if status == .playing && !vlcStallActive {
                vlcStallActive = true
                vlcStallCount += 1
                status = .buffering
            } else if status != .playing && status != .buffering {
                status = .buffering
            }
        }
    }

    private func handleVLCStateChange(_ newState: VLCMediaPlayerState) {
        guard activeBackend == .vlc, let item = currentItem else { return }
        switch newState {
        case .opening:
            if !didPlayCurrentAttempt && status != .loading {
                status = .loading
            }
        case .playing:
            didPlayCurrentAttempt = true
            isReconnecting = false
            lastErrorDetail = nil
            statusMessage = nil
            cancelStartupBudget()
            if status != .playing { status = .playing }
            vlcStallActive = false
            lastVLCAdvanceDate = Date()
            lastVLCPlaybackPosition = nil
            updateSeekable(!item.isLive && vlcPlayer.isSeekable)
            applyPendingVLCResumeIfPossible()
            refreshVLCTracks()
            // Reset the reconnect counter only once playback stays stable for 15s.
            playingStableTask?.cancel()
            let myAttempt = attemptID
            if reconnectAttempt > 0 {
                playingStableTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                          self.status == .playing, self.currentItem?.id == item.id else { return }
                    self.reconnectAttempt = 0
                }
            }
        case .paused:
            vlcStallActive = false
            if status != .paused && status != .ended { status = .paused }
        case .error:
            if didPlayCurrentAttempt || isReconnecting {
                if attemptReconnect(for: item, reason: "Stream interrupted — reconnecting…") { return }
                failPlayback(message: "VLCKit could not play this stream.", item: item)
                return
            }
            handleAttemptFailure(message: "VLCKit could not play this stream.", allowFallback: true)
        case .stopped:
            guard !isAdvancingFallback, status != .idle else { return }
            // Reject late `.stopped` callbacks for a previous media: verify the player's actual
            // current state and media on the main actor instead of using a time window.
            guard let media = currentVLCMedia,
                  vlcPlayer.media === media,
                  vlcPlayer.state == .stopped else { return }
            if didPlayCurrentAttempt || isReconnecting {
                if item.isLive {
                    if !attemptReconnect(for: item, reason: "Live stream ended — reconnecting…") {
                        failPlayback(message: "Live stream ended.", item: item)
                    }
                    return
                }
                if didPlayCurrentAttempt {
                    // VOD / catch-up: either the title finished or the connection dropped mid-way.
                    let nearEnd = duration > 0 && currentTime >= duration - 20
                    if nearEnd {
                        finishVODPlayback(item)
                        return
                    }
                    if duration <= 0 {
                        // Unknown duration: never assume the title ended. Use the player's position
                        // as the resume point if available, then treat this as a drop and reconnect.
                        if let ms = vlcPlayer.time.value?.doubleValue, ms > 0 {
                            currentTime = ms / 1000
                        }
                        if currentTime > 5 {
                            currentResumeSeconds = currentResumeSeconds ?? currentTime
                        }
                    }
                } else if !item.isLive, currentTime > 5 {
                    currentResumeSeconds = currentResumeSeconds ?? currentTime
                }
                if !attemptReconnect(for: item, reason: "Connection dropped — resuming…") {
                    failPlayback(message: "Playback stopped unexpectedly.", item: item)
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
        vlcStallActive = false
        statusMessage = nil
        status = .ended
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
        guard isNetworkAvailable else {
            enterWaitingForNetwork()
            return true
        }
        guard reconnectAttempt < maxReconnectAttempts else { return false }
        reconnectAttempt += 1
        isReconnecting = true
        let attempt = reconnectAttempt
        let delaySeconds = min(6.0, Double(attempt) * 1.5)
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        }
        status = .buffering
        statusMessage = "\(reason) (attempt \(attempt)/\(maxReconnectAttempts))"
        isAdvancingFallback = true
        let myAttempt = attemptID
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == item.id else { return }
            self.isAdvancingFallback = false
            guard self.isNetworkAvailable else {
                self.enterWaitingForNetwork()
                return
            }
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
        currentAVPlayerItem = playerItem
        let myAttempt = attemptID

        statusObservation = playerItem.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let itemStatus = observed.status
            let error = observed.error as NSError?
            let logComment = observed.errorLog()?.events.last?.errorComment
            let logStatus = observed.errorLog()?.events.last?.errorStatusCode
            Task { @MainActor [weak self] in
                guard let self, self.attemptID == myAttempt,
                      self.currentAVPlayerItem === playerItem else { return }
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
                guard let self, self.activeBackend == .avPlayer, self.attemptID == myAttempt,
                      self.currentAVPlayerItem === playerItem,
                      let finished = self.currentItem else { return }
                if finished.isLive {
                    if !self.attemptReconnect(for: finished, reason: "Live stream ended — reconnecting…") {
                        self.failPlayback(message: "Live stream ended unexpectedly.", item: finished)
                    }
                } else {
                    self.finishVODPlayback(finished)
                }
            }
        }

        let stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.attemptID == myAttempt,
                      self.currentAVPlayerItem === playerItem else { return }
                self.handleAVStall(item: item)
            }
        }

        let failedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor [weak self] in
                guard let self, self.attemptID == myAttempt,
                      self.currentAVPlayerItem === playerItem else { return }
                self.handleAVFailedToPlayToEnd(item: item, error: error)
            }
        }
        avNotificationObservers.append(stallObserver)
        avNotificationObservers.append(failedObserver)

        player.replaceCurrentItem(with: playerItem)
        player.play()
    }

    private func handleAVStall(item: PlayableItem) {
        guard activeBackend == .avPlayer, currentItem?.id == item.id else { return }
        guard didPlayCurrentAttempt else { return }
        guard isNetworkAvailable else {
            enterWaitingForNetwork()
            return
        }
        avStallDetected = true
        if status != .paused && status != .ended { status = .buffering }
        avStallTask?.cancel()
        let myAttempt = attemptID
        avStallTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == item.id, self.avStallDetected,
                  self.player.timeControlStatus != .playing, self.status != .paused else { return }
            self.avStallDetected = false
            if !self.attemptReconnect(for: item, reason: "Stream interrupted — reconnecting…") {
                self.failPlayback(message: "Playback stopped unexpectedly.", item: item)
            }
        }
    }

    private func handleAVFailedToPlayToEnd(item: PlayableItem, error: NSError?) {
        guard activeBackend == .avPlayer, currentItem?.id == item.id else { return }
        if !isNetworkAvailable {
            enterWaitingForNetwork()
            return
        }
        if didPlayCurrentAttempt {
            let reason = item.isLive ? "Live stream interrupted — reconnecting…" : "Connection dropped — resuming…"
            if !attemptReconnect(for: item, reason: reason) {
                failPlayback(message: error?.localizedDescription ?? "Playback stopped unexpectedly.", item: item)
            }
        } else {
            handleAttemptFailure(message: error?.localizedDescription ?? "Unable to play this stream with AVPlayer.", allowFallback: true)
        }
    }

    private func failPlayback(message: String, item: PlayableItem) {
        statusMessage = nil
        status = .failed(message)
        showExternalFallbackSuggestion = true
        let primaryURL = urlCandidates.first ?? item.streamURL
        runFailureProbe(for: item, url: primaryURL, userAgent: uaCandidates.first ?? nil)
    }

    private func handleAVItemStatus(
        _ itemStatus: AVPlayerItem.Status,
        error: NSError?,
        logStatus: Int?,
        logComment: String?,
        item: PlayableItem
    ) {
        guard activeBackend == .avPlayer, currentItem?.id == item.id else { return }
        switch itemStatus {
        case .readyToPlay:
            lastErrorDetail = nil
            if let playerItem = player.currentItem {
                let dur = playerItem.duration.seconds
                if dur.isFinite && dur > 0 {
                    updateDuration(dur)
                    updateSeekable(!item.isLive)
                } else {
                    updateDuration(0)
                    updateSeekable(false)
                }
                if let resume = currentResumeSeconds, resume > 5, isSeekable {
                    currentResumeSeconds = nil
                    seek(to: resume)
                }
                let myAttempt = attemptID
                Task { [weak self] in
                    guard let self, self.attemptID == myAttempt else { return }
                    await self.loadAVMediaTracks(for: playerItem)
                }
            }
            if player.rate > 0 {
                markAVPlaybackStarted()
            }

        case .failed:
            if didPlayCurrentAttempt || isReconnecting {
                if !isNetworkAvailable {
                    enterWaitingForNetwork()
                    return
                }
                let reason = item.isLive ? "Stream interrupted — reconnecting…" : "Connection dropped — resuming…"
                if attemptReconnect(for: item, reason: reason) { return }
                let msg = error?.localizedDescription ?? "Playback stopped unexpectedly."
                failPlayback(message: msg, item: item)
                return
            }
            let msg = error?.localizedDescription ?? "Unable to play this stream with AVPlayer."
            if let logStatus, logStatus != 0 {
                lastErrorDetail = "HTTP \(logStatus)\(logComment.map { " · \($0)" } ?? "") (UA: \(activeUserAgentLabel))"
            } else if let err = error {
                lastErrorDetail = "\(err.domain) (\(err.code)) · UA: \(activeUserAgentLabel)"
            }
            handleAttemptFailure(message: msg, allowFallback: true)

        case .unknown:
            if status != .loading { status = .loading }

        @unknown default:
            break
        }
    }

    private func markAVPlaybackStarted() {
        didPlayCurrentAttempt = true
        isReconnecting = false
        lastErrorDetail = nil
        statusMessage = nil
        cancelStartupBudget()
        avStallDetected = false
        avStallTask?.cancel()
        if status != .playing { status = .playing }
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
        guard isNetworkAvailable else {
            enterWaitingForNetwork()
            return
        }
        if isReconnecting {
            if attemptReconnect(for: item, reason: "Reconnecting…") { return }
            failPlayback(message: message, item: item)
            return
        }

        if allowFallback {
            let myAttempt = attemptID
            // Try next URL candidate first if it looks like a URL-path rejection (403/404), fast!
            if urlAttemptIndex + 1 < urlCandidates.count {
                urlAttemptIndex += 1
                let nextLabel = Self.redactedURLString(urlCandidates[urlAttemptIndex])
                status = .buffering
                statusMessage = "Trying alternate path: \(nextLabel)…"
                isAdvancingFallback = true
                fallbackTask?.cancel()
                fallbackTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                          self.currentItem?.id == item.id else { return }
                    self.isAdvancingFallback = false
                    guard self.isNetworkAvailable else {
                        self.enterWaitingForNetwork()
                        return
                    }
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
                statusMessage = "Retrying stream shapes with UA: \(nextUA)…"
                isAdvancingFallback = true
                fallbackTask?.cancel()
                fallbackTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                          self.currentItem?.id == item.id else { return }
                    self.isAdvancingFallback = false
                    guard self.isNetworkAvailable else {
                        self.enterWaitingForNetwork()
                        return
                    }
                    self.startCurrentAttempt(item: item)
                }
                return
            }
        }

        statusMessage = nil
        cancelStartupBudget()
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
        let myAttempt = attemptID
        probeTask = Task { @MainActor [weak self] in
            let detail = await Self.probeHTTPStatus(url: url, userAgent: userAgent, uaLabel: uaLabel)
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == item.id else { return }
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
            let generation = self?.avGenerationBox.value ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer,
                      self.activeAVGeneration == generation,
                      let item = self.currentItem else { return }
                if case .failed = self.status { return }
                switch control {
                case .playing:
                    self.markAVPlaybackStarted()
                    self.avStallDetected = false
                    self.avStallTask?.cancel()
                case .paused:
                    if self.status != .ended { self.status = .paused }
                case .waitingToPlayAtSpecifiedRate:
                    if self.status != .paused && self.status != .ended {
                        self.status = .buffering
                    }
                @unknown default:
                    break
                }
                _ = item
            }
        }
    }

    private func startPeriodicTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        periodicTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let generation = self?.avGenerationBox.value ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer,
                      self.activeAVGeneration == generation,
                      let playerItem = self.player.currentItem else { return }
                let sec = time.seconds
                if self.avStallDetected, self.status == .buffering,
                   sec.isFinite, sec >= 0, abs(sec - self.currentTime) > 0.05 {
                    self.avStallDetected = false
                    self.avStallTask?.cancel()
                    self.markAVPlaybackStarted()
                }
                if sec.isFinite && sec >= 0 && Date() >= self.seekGraceUntil {
                    if self.currentTime != sec { self.currentTime = sec }
                }
                let dur = playerItem.duration.seconds
                if dur.isFinite && dur > 0 {
                    self.updateDuration(dur)
                    if let item = self.currentItem, !item.isLive {
                        self.updateSeekable(true)
                    }
                }
                self.reportProgressIfNeeded(force: false)
            }
        }
    }

    private func startDiagnosticsLoop() {
        diagnosticsTask?.cancel()
        let myAttempt = attemptID
        diagnosticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { continue }
                guard self.attemptID == myAttempt else { break }

                if self.activeBackend == .vlc {
                    let now = Date()
                    let timeMs = self.vlcPlayer.time.value?.doubleValue
                    let playbackTime: TimeInterval? = timeMs.map { $0 / 1000 }
                    if now >= self.seekGraceUntil, let playbackTime, playbackTime >= 0 {
                        if self.currentTime != playbackTime { self.currentTime = playbackTime }
                    }
                    if let lenMs = self.vlcPlayer.media?.length.value?.doubleValue, lenMs > 0 {
                        self.updateDuration(lenMs / 1000)
                    }
                    if let item = self.currentItem, !item.isLive {
                        self.updateSeekable(self.vlcPlayer.isSeekable && self.duration > 0)
                        self.applyPendingVLCResumeIfPossible()
                    }
                    self.detectVLCStall(playbackTime: playbackTime, now: now)
                    var snap = StreamDiagnostics(uri: self.activeURLLabel)
                    let size = self.vlcPlayer.videoSize
                    if size.width > 0 && size.height > 0 {
                        let tag = size.width >= 3800 ? " (4K)" : ""
                        snap.resolution = "\(Int(size.width)) × \(Int(size.height))\(tag)"
                        self.updateResolutionBadge(Self.badge(for: size))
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
                    snap.stalls = self.vlcStallCount
                    self.updateDiagnostics(snap)
                    self.reportProgressIfNeeded(force: false)
                } else if let item = self.player.currentItem {
                    var snap = StreamDiagnostics(uri: self.activeURLLabel)
                    let size = item.presentationSize
                    if size.width > 0 && size.height > 0 {
                        let tag = size.width >= 3800 ? " (4K)" : ""
                        snap.resolution = "\(Int(size.width)) × \(Int(size.height))\(tag)"
                        self.updateResolutionBadge(Self.badge(for: size))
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
                    self.updateDiagnostics(snap)
                }
            }
        }
    }

    private func detectVLCStall(playbackTime: TimeInterval?, now: Date) {
        guard activeBackend == .vlc, currentItem != nil else { return }
        if status == .paused || status == .loading || status == .ended || status == .idle || now < seekGraceUntil {
            lastVLCPlaybackPosition = playbackTime
            lastVLCAdvanceDate = now
            if status == .paused { vlcStallActive = false }
            return
        }
        guard status == .playing || (status == .buffering && vlcStallActive) else { return }
        guard let playbackTime else { return }
        if lastVLCPlaybackPosition == nil {
            lastVLCPlaybackPosition = playbackTime
            lastVLCAdvanceDate = now
            return
        }
        if abs(playbackTime - (lastVLCPlaybackPosition ?? playbackTime)) > 0.05 {
            lastVLCPlaybackPosition = playbackTime
            lastVLCAdvanceDate = now
            if vlcStallActive {
                vlcStallActive = false
                if status == .buffering { status = .playing }
            }
        } else if status == .playing && now.timeIntervalSince(lastVLCAdvanceDate) >= 2.0 {
            vlcStallActive = true
            vlcStallCount += 1
            status = .buffering
        }
    }

    private func updateDuration(_ value: TimeInterval) {
        if duration != value { duration = value }
    }

    private func updateSeekable(_ value: Bool) {
        if isSeekable != value { isSeekable = value }
    }

    private func updateResolutionBadge(_ value: String?) {
        if resolutionBadge != value { resolutionBadge = value }
    }

    private func updateDiagnostics(_ value: StreamDiagnostics) {
        if diagnostics != value { diagnostics = value }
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
        for observer in avNotificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        avNotificationObservers.removeAll()
    }

    // MARK: - Network & Sleep/Wake

    private func startNetworkMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange(available)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Tuner.NetworkMonitor"))
    }

    private func handleNetworkPathChange(_ available: Bool) {
        let wasAvailable = isNetworkAvailable
        isNetworkAvailable = available
        if !available {
            if wasAvailable { enterWaitingForNetwork() }
        } else if !wasAvailable {
            handleNetworkRestored()
        }
    }

    private func enterWaitingForNetwork() {
        guard currentItem != nil else { return }
        switch status {
        case .idle, .failed, .ended, .paused:
            return
        default:
            break
        }
        cancelStartupBudget()
        isWaitingForNetwork = true
        if let item = currentItem, !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        }
        fallbackTask?.cancel()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        avStallTask?.cancel()
        isAdvancingFallback = false
        status = .buffering
        statusMessage = "Waiting for network…"
    }

    private func handleNetworkRestored() {
        guard isWaitingForNetwork, let item = currentItem else { return }
        isWaitingForNetwork = false
        isReconnecting = false
        reconnectAttempt = 0
        statusMessage = nil
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        }
        startStartupBudget(for: item)
        startCurrentAttempt(item: item)
    }

    private func observeSleepWake() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWillSleep()
            }
        }
        wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemDidWake()
            }
        }
    }

    private func handleSystemWillSleep() {
        guard let item = currentItem else { return }
        reportProgressIfNeeded(force: true)
        wasLivePlayingBeforeSleep = item.isLive && status == .playing
        if status == .playing || status == .buffering || status == .loading {
            pause()
        }
    }

    private func handleSystemDidWake() {
        let shouldReloadLive = wasLivePlayingBeforeSleep
        wasLivePlayingBeforeSleep = false
        guard shouldReloadLive, let item = currentItem, item.isLive else { return }
        reload()
    }
}
