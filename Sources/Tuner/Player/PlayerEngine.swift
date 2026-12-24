import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Network
import Observation
import QuartzCore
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

    /// Safe form for logging (never embeds the failure text).
    var logName: String {
        switch self {
        case .idle: return "idle"
        case .loading: return "loading"
        case .playing: return "playing"
        case .paused: return "paused"
        case .buffering: return "buffering"
        case .ended: return "ended"
        case .failed: return "failed"
        }
    }
}

/// Delegate bridge created fresh for each playback attempt. The generation is fixed at
/// creation time so a late callback from VLCKit's background thread can never be tagged with
/// whatever attempt happens to be current when the callback is delivered.
private final class VLCDelegateBridge: NSObject, VLCMediaPlayerDelegate {
    let generation: Int

    var onStateChanged: ((VLCMediaPlayerState) -> Void)?
    var onBufferingChanged: ((Float) -> Void)?
    var onLengthChanged: ((Int64) -> Void)?
    var onRecordingStarted: (() -> Void)?
    var onRecordingStopped: ((URL?) -> Void)?

    init(generation: Int) {
        self.generation = generation
        super.init()
    }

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

private final class WeakVideoSlot {
    weak var view: VideoSlotNSView?
    init(_ view: VideoSlotNSView) { self.view = view }
}

/// Transparent parking host that never intercepts clicks meant for the window underneath.
private final class ParkingVideoHostView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Off-screen, borderless, non-activating helper window used only when the main window is unavailable.
private final class ParkingWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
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
    @ObservationIgnored private nonisolated(unsafe) var osdDismissTask: Task<Void, Never>?

    let mediaSession = MediaSessionController()

    @ObservationIgnored private var vlcDelegateBridge: VLCDelegateBridge?
    @ObservationIgnored private var retiredVLCDelegateBridges: [VLCDelegateBridge] = []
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
    @ObservationIgnored private nonisolated(unsafe) var probeTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var startupBudgetTask: Task<Void, Never>?
    @ObservationIgnored private var startupBudgetDeadline: Date?
    @ObservationIgnored private var startupBudgetStartedAt: Date?
    @ObservationIgnored private nonisolated(unsafe) var avStallTask: Task<Void, Never>?
    @ObservationIgnored private var startupBudgetItemID: String?
    @ObservationIgnored private var currentVLCMedia: VLCMedia?
    @ObservationIgnored private var currentAVPlayerItem: AVPlayerItem?
    @ObservationIgnored private nonisolated(unsafe) var avNotificationObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var activeVLCGeneration: Int?
    @ObservationIgnored private var nextVLCGeneration = 0
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var isNetworkAvailable = true
    @ObservationIgnored private var isWaitingForNetwork = false
    @ObservationIgnored private var isReconnecting = false
    @ObservationIgnored private var wasLivePlayingBeforeSleep = false
    @ObservationIgnored private var vlcStallActive = false
    @ObservationIgnored private var vlcStallCount = 0
    @ObservationIgnored private var vlcStallStartedDate: Date?
    @ObservationIgnored private var vlcAttemptDidProgress = false
    @ObservationIgnored private var hasObservedVLCTimeAdvance = false
    @ObservationIgnored private var hasObservedVLCVideoAdvance = false
    @ObservationIgnored private var lastVLCDisplayedPictures: UInt64?
    @ObservationIgnored private var lastVLCPlaybackPosition: TimeInterval?
    @ObservationIgnored private var lastVLCAdvanceDate: Date = Date()
    @ObservationIgnored private var avStallDetected = false
    @ObservationIgnored private nonisolated(unsafe) var sleepObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var currentResumeSeconds: TimeInterval?
    @ObservationIgnored private var didPlayCurrentAttempt = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private let maxReconnectAttempts = 4
    @ObservationIgnored private nonisolated(unsafe) var playingStableTask: Task<Void, Never>?
    @ObservationIgnored private var attemptID = 0
    /// After a user seek, ignore engine time callbacks briefly so the scrubber doesn't jump back.
    @ObservationIgnored private var seekGraceUntil: Date = .distantPast
    @ObservationIgnored private nonisolated(unsafe) var recordingTimerTask: Task<Void, Never>?
    @ObservationIgnored private var recordingChannelName: String = ""

    // Connection / retry / watchdog state
    @ObservationIgnored private var currentMaxConnections: Int?
    @ObservationIgnored private var sessionBufferProfile: StreamBufferProfile?
    @ObservationIgnored private var didStepUpBufferForCurrentItem = false
    @ObservationIgnored private var reconnectTimestampsByItem: [String: [Date]] = [:]
    @ObservationIgnored private var lastConnectionStopDate: Date?
    @ObservationIgnored private var lastAttemptLaunchDate: Date?
    @ObservationIgnored private nonisolated(unsafe) var connectionStartTask: Task<Void, Never>?
    @ObservationIgnored private var isAttemptScheduled = false
    @ObservationIgnored private var lastAttemptProgressDate: Date = Date()
    @ObservationIgnored private var lastVLCReadBytes: UInt64?
    @ObservationIgnored private var lastVLCDemuxReadBytes: UInt64?
    @ObservationIgnored private var lastVLCByteActivityDate: Date = Date()
    @ObservationIgnored private var lastVLCByteDelta: UInt64 = 0
    @ObservationIgnored private var lastAVBytesTransferred: UInt64?
    @ObservationIgnored private var lastAVLoadedSeconds: TimeInterval?
    @ObservationIgnored private var vlcStallBaselinePictures: UInt64?
    @ObservationIgnored private var vlcStallBaselineBytes: UInt64?

    // Video surface ownership / parking / output verification
    @ObservationIgnored weak var mainWindow: NSWindow? {
        didSet {
            guard oldValue !== mainWindow else { return }
            if let main = mainWindow {
                if main.isVisible,
                   let content = main.contentView,
                   fallbackParkingWindow?.isVisible == true {
                    addParkingView(to: content)
                }
                reattachActiveVideoView(reason: "main window available")
            }
        }
    }
    @ObservationIgnored private let parkingView = ParkingVideoHostView()
    @ObservationIgnored private var fallbackParkingWindow: NSWindow?
    @ObservationIgnored private var registeredSlots: [PlayerSurface: WeakVideoSlot] = [:]
    @ObservationIgnored private var currentOwnerSurface: PlayerSurface?
    @ObservationIgnored private var videoTransferGeneration = 0
    @ObservationIgnored private nonisolated(unsafe) var videoOutputCheckTask: Task<Void, Never>?
    @ObservationIgnored private var videoOutputRecoveryUntil: Date = .distantPast
    @ObservationIgnored private var pendingVideoOutputVerification = false
    @ObservationIgnored private var videoOutputBaselinePictures: UInt64?
    @ObservationIgnored private var videoOutputBaselineBytes: UInt64?
    @ObservationIgnored private var videoOutputRecoveryPhase = 0
    @ObservationIgnored private var videoOutputMoveDate: Date = .distantPast
    @ObservationIgnored private var videoOutputHadPicturesBeforeMove = false
    @ObservationIgnored private var videoOutputRestartUsedForMove = false
    @ObservationIgnored private var hasSeenFirstPictureThisAttempt = false

    // Credentials to mask in user-visible error strings and log lines.
    @ObservationIgnored private var sensitiveStrings: [String] = []

    // Remembered stream shape / User-Agent (provided and persisted by AppState).
    var rememberedShapeProvider: ((UUID, Bool) -> RememberedStreamShape?)?
    var onStreamShapeSucceeded: ((UUID, Bool, StreamShape, String?) -> Void)?
    var onRememberedShapeFailed: ((UUID, Bool, StreamShape) -> Void)?
    var onStreamShapeCleared: ((UUID, Bool, StreamShape, String) -> Void)?
    var connectionStatusProvider: (@MainActor (UUID) async -> (activeConnections: Int, maxConnections: Int)?)?
    @ObservationIgnored private var rememberedShape: RememberedStreamShape?
    @ObservationIgnored private var activeAttemptURL: URL?
    @ObservationIgnored private var activeAttemptUserAgent: String?
    @ObservationIgnored private var didRememberShapeForAttempt = false
    @ObservationIgnored private var didReportRememberedFailureForAttempt = false

    // Live drop / candidate rotation / initial buffer fill tracking.
    @ObservationIgnored private nonisolated(unsafe) var connectionStatusTask: Task<Void, Never>?
    @ObservationIgnored private var currentAttemptPlayingStartedAt: Date?
    @ObservationIgnored private var shortLiveDropsThisItem = 0
    @ObservationIgnored private var consecutiveShortDropsOnCurrentCandidate = 0
    @ObservationIgnored private var didNoteLiveDropForAttempt = false
    @ObservationIgnored private var didReportRememberedShapeShortDropForTune = false
    @ObservationIgnored private var hasCompletedInitialVLCBuffer = false
    @ObservationIgnored private nonisolated(unsafe) var rememberShapeTask: Task<Void, Never>?

    // Network loss debounce
    @ObservationIgnored private var networkPathSatisfied = true
    @ObservationIgnored private var networkLostConfirmed = false
    @ObservationIgnored private nonisolated(unsafe) var networkLossTask: Task<Void, Never>?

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

        parkingView.wantsLayer = true
        parkingView.layer?.backgroundColor = NSColor.clear.cgColor
        parkingView.alphaValue = 0.0
        parkingView.frame = NSRect(x: 0, y: 0, width: 2, height: 2)
        parkingView.autoresizingMask = []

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
        self.vlcPlayer.delegate = nil
        self.vlcPlayer.audio?.volume = Int32(volume * 100)
        self.vlcPlayer.videoFitMode = aspectRatio.vlcFitMode

        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        observeAVPlayerState()
        startPeriodicTimeObserver()
        startNetworkMonitoring()
        observeSleepWake()
    }

    // MARK: - Video Surface Ownership & Recovery

    private var activeVideoView: NSView {
        activeBackend == .vlc ? vlcVideoView : avPlayerView
    }

    var activeVideoSlot: VideoSlotNSView? {
        activeVideoView.superview as? VideoSlotNSView
    }

    private var inactiveVideoView: NSView {
        activeBackend == .vlc ? avPlayerView : vlcVideoView
    }

    private func surfaceName(_ surface: PlayerSurface?) -> String {
        guard let surface else { return "none" }
        switch surface {
        case .inline: return "inline"
        case .fullscreen: return "fullscreen"
        case .miniPlayer: return "miniPlayer"
        }
    }

    private func viewLocationName(_ superview: NSView?, window: NSWindow?) -> String {
        guard let superview else { return "none" }
        if superview === parkingView || superview.superview === fallbackParkingWindow?.contentView {
            return window == nil ? "parking(no-window)" : "parking"
        }
        return window == nil ? "slot(no-window)" : "slot"
    }

    /// Called by AppState whenever `playerPresentation` changes.
    func setOwnerSurface(_ surface: PlayerSurface?) {
        if currentOwnerSurface != surface {
            currentOwnerSurface = surface
            PlaybackLog.shared.log("surface: owner changed to \(surfaceName(surface))")
        }
        reattachActiveVideoView(reason: "owner surface")
    }

    /// Registers a SwiftUI slot for a surface. Safe to call from make/update.
    func registerVideoSlot(_ slot: VideoSlotNSView, for surface: PlayerSurface) {
        slot.engine = self
        slot.surface = surface
        registeredSlots[surface] = WeakVideoSlot(slot)
        PlaybackLog.shared.log("surface: slot registered \(surfaceName(surface)) hasWindow=\(slot.window != nil)")
        handleSlotRegistration(slot, surface: surface)
    }

    private func isSlotInVisibleWindow(_ slot: VideoSlotNSView) -> Bool {
        guard let window = slot.window else { return false }
        return window.isVisible
    }

    private func handleSlotRegistration(_ slot: VideoSlotNSView, surface: PlayerSurface) {
        let active = activeVideoView
        if currentOwnerSurface == surface, isSlotInVisibleWindow(slot) {
            moveActiveVideoView(to: slot, reason: "slot registered")
            return
        }
        if active.superview === slot, slot.window == nil {
            reattachActiveVideoView(reason: "owner slot has no window yet")
            return
        }
        if active.window == nil || active.superview == nil {
            reattachActiveVideoView(reason: "slot registered ensure in window")
        }
    }

    /// Called from SwiftUI updateNSView.
    func refreshVideoSlot(_ slot: VideoSlotNSView, for surface: PlayerSurface, isOwner: Bool) {
        if slot.surface != surface { slot.surface = surface }
        if registeredSlots[surface]?.view !== slot {
            registerVideoSlot(slot, for: surface)
            return
        }
        if isOwner {
            if isSlotInVisibleWindow(slot) {
                moveActiveVideoView(to: slot, reason: "owner update")
            } else {
                reattachActiveVideoView(reason: "owner update pending window")
            }
        } else if activeVideoView.superview === slot || inactiveVideoView.superview === slot {
            reattachActiveVideoView(reason: "slot became non-owner")
        }
    }

    func videoSlotDidMoveToWindow(_ slot: VideoSlotNSView) {
        let surface = slot.surface
        if let window = slot.window {
            PlaybackLog.shared.log("surface: slot entered window \(surfaceName(surface)) visible=\(window.isVisible)")
            if window.isVisible, let surface, currentOwnerSurface == surface {
                moveActiveVideoView(to: slot, reason: "slot entered window")
            } else if activeVideoView.superview !== slot {
                reattachActiveVideoView(reason: "slot entered hidden window")
            }
            return
        }
        PlaybackLog.shared.log("surface: slot left window \(surfaceName(surface))")
        if activeVideoView.superview === slot { reattachActiveVideoView(reason: "slot left window") }
    }

    /// Called when SwiftUI dismantles a slot. Late teardown of an old surface must never touch
    /// the video view once it belongs to a newer owner slot.
    func unregisterVideoSlot(_ slot: VideoSlotNSView) {
        let surface = slot.surface
        if let surface, registeredSlots[surface]?.view === slot {
            registeredSlots.removeValue(forKey: surface)
        }
        let heldActive = activeVideoView.superview === slot
        PlaybackLog.shared.log(
            "surface: slot dismantled \(surfaceName(surface)) heldActive=\(heldActive) "
            + "activeWindow=\(activeVideoView.window != nil)"
        )
        if heldActive { reattachActiveVideoView(reason: "slot dismantled") }
    }

    private func reattachActiveVideoView(reason: String) {
        let target = targetHostForActiveVideoView()
        moveActiveVideoView(to: target, reason: reason)
    }

    private func targetHostForActiveVideoView() -> NSView {
        if let owner = currentOwnerSurface,
           let slot = registeredSlots[owner]?.view,
           isSlotInVisibleWindow(slot) {
            return slot
        }
        return ensureParkingHostInWindow()
    }

    private func ensureParkingHostInWindow() -> NSView {
        if let main = mainWindow, main.isVisible, let content = main.contentView {
            addParkingView(to: content)
            return parkingView
        }
        if let window = parkingView.window, window.isVisible, parkingView.superview != nil {
            return parkingView
        }
        if parkingView.superview != nil {
            parkingView.removeFromSuperview()
        }
        return fallbackParkingHost()
    }

    private func addParkingView(to content: NSView) {
        if let fallback = fallbackParkingWindow, content.window !== fallback {
            fallback.orderOut(nil)
        }
        guard parkingView.superview !== content else { return }
        parkingView.removeFromSuperview()
        parkingView.translatesAutoresizingMaskIntoConstraints = true
        parkingView.frame = NSRect(x: 0, y: 0, width: 2, height: 2)
        parkingView.autoresizingMask = []
        content.addSubview(parkingView, positioned: .below, relativeTo: nil)
    }

    private func fallbackParkingHost() -> NSView {
        if fallbackParkingWindow == nil {
            let window = ParkingWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 2, height: 2),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.backgroundColor = .clear
            window.isOpaque = false
            window.alphaValue = 0.0
            window.ignoresMouseEvents = true
            window.isMovable = false
            window.level = .normal
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .transient, .ignoresCycle]
            fallbackParkingWindow = window
        }
        if let content = fallbackParkingWindow?.contentView {
            addParkingView(to: content)
            fallbackParkingWindow?.orderBack(nil)
        }
        return parkingView
    }

    private func logVideoViewMove(
        from oldSuperview: NSView?,
        oldWindow: NSWindow?,
        to host: NSView,
        reason: String
    ) {
        let from = viewLocationName(oldSuperview, window: oldWindow)
        let to = viewLocationName(host, window: host.window)
        PlaybackLog.shared.log(
            "surface: video view moved \(from) -> \(to) winChanged=\(oldWindow !== host.window) reason=\(reason)"
        )
    }

    private func hasPicturesDisplayedNow() -> Bool {
        if activeBackend == .vlc {
            let pictures = vlcPlayer.media?.statistics.displayedPictures ?? 0
            return pictures > 0 || hasSeenFirstPictureThisAttempt
        }
        return avPlayerView.playerLayer.isReadyForDisplay || hasSeenFirstPictureThisAttempt
    }

    private func moveActiveVideoView(to host: NSView, reason: String) {
        let activeView = activeVideoView
        let inactiveView = inactiveVideoView
        if inactiveView.superview != nil { inactiveView.removeFromSuperview() }

        let hadPicturesBeforeMove = hasPicturesDisplayedNow()
        let oldSuperview = activeView.superview
        let oldWindow = activeView.window
        let superviewChanged = oldSuperview !== host
        if superviewChanged {
            activeView.removeFromSuperview()
            activeView.translatesAutoresizingMaskIntoConstraints = true
            activeView.autoresizingMask = [.width, .height]
            activeView.frame = host.bounds
            host.addSubview(activeView)
            logVideoViewMove(from: oldSuperview, oldWindow: oldWindow, to: host, reason: reason)
            if let slot = host as? VideoSlotNSView,
               let window = slot.window, window.isKeyWindow,
               !shouldAvoidFocusSteal(in: window) {
                window.makeFirstResponder(slot)
            }
        }
        if activeView.frame != host.bounds { activeView.frame = host.bounds }
        host.needsLayout = true
        activeView.needsLayout = true
        activeView.needsDisplay = true
        configureActiveVideoBackend()

        let windowChanged = oldWindow !== activeView.window
        if superviewChanged || windowChanged {
            videoOutputMoveDate = Date()
            videoOutputHadPicturesBeforeMove = hadPicturesBeforeMove
            videoOutputRestartUsedForMove = false
            videoOutputRecoveryPhase = 0
            videoOutputRecoveryUntil = Date().addingTimeInterval(4.0)
            pendingVideoOutputVerification = true
            resetVLCAdvanceForSurfaceMove()
            captureVideoOutputBaselines()
            scheduleVideoOutputCheck(reason: reason)
        }
        if activeView.window == nil {
            PlaybackLog.shared.log("surface: warning active video view has no window after move reason=\(reason)")
        }
    }

    /// True when focus is in a text input or a sheet/overlay, so focusing the video slot must not steal it.
    private func shouldAvoidFocusSteal(in window: NSWindow) -> Bool {
        if window.isSheet || window.attachedSheet != nil || NSApp.modalWindow != nil {
            return true
        }
        if let responder = window.firstResponder {
            if responder is NSTextView || responder is NSTextField || responder is NSSearchField {
                return true
            }
        }
        for candidate in NSApp.windows where candidate.isVisible && candidate !== window {
            if candidate.isSheet { return true }
            let className = String(describing: type(of: candidate)).lowercased()
            if className.contains("popover") || className.contains("menu") || className.contains("alert") {
                return true
            }
        }
        return false
    }

    /// Moves first responder to the visible video slot so playback keys work after clicking a list row.
    func focusActiveVideoSlot() {
        guard let slot = activeVideoView.superview as? VideoSlotNSView,
              let window = slot.window,
              window.isVisible, window.isKeyWindow,
              !shouldAvoidFocusSteal(in: window) else { return }
        if window.firstResponder !== slot {
            window.makeFirstResponder(slot)
        }
    }

    private func configureActiveVideoBackend() {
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
    }

    private func resetVLCAdvanceForSurfaceMove() {
        lastVLCAdvanceDate = Date()
        lastVLCByteActivityDate = Date()
        lastVLCPlaybackPosition = nil
    }

    private func avTransferredBytes() -> UInt64 {
        let events = currentAVPlayerItem?.accessLog()?.events ?? []
        let maxBytes = events.map { UInt64(max(0, $0.numberOfBytesTransferred)) }.max() ?? 0
        return maxBytes
    }

    private func avLoadedSeconds() -> TimeInterval {
        let ranges = currentAVPlayerItem?.loadedTimeRanges ?? []
        return ranges.map { $0.timeRangeValue.end.seconds }.max() ?? 0
    }

    private func captureVideoOutputBaselines() {
        if activeBackend == .vlc {
            let stats = vlcPlayer.media?.statistics
            videoOutputBaselinePictures = stats?.displayedPictures
            videoOutputBaselineBytes = (stats?.readBytes ?? 0) &+ (stats?.demuxReadBytes ?? 0)
        } else {
            videoOutputBaselinePictures = avPlayerView.playerLayer.isReadyForDisplay ? 1 : 0
            videoOutputBaselineBytes = avTransferredBytes()
        }
    }

    private func scheduleVideoOutputCheck(reason: String, delay: TimeInterval = 0.6) {
        guard currentItem != nil else { return }
        videoOutputRecoveryPhase = 0
        videoTransferGeneration += 1
        let generation = videoTransferGeneration
        let myAttempt = attemptID
        videoOutputCheckTask?.cancel()
        videoOutputCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  self.videoTransferGeneration == generation,
                  self.attemptID == myAttempt else { return }
            self.runVideoOutputCheck(reason: reason, generation: generation, attempt: myAttempt)
        }
    }

    private func scheduleVideoOutputRecoveryCheck(reason: String, generation: Int, attempt: Int) {
        videoOutputCheckTask?.cancel()
        let elapsed = Date().timeIntervalSince(videoOutputMoveDate)
        let delay = max(1.6, 4.0 - elapsed)
        videoOutputCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  self.videoTransferGeneration == generation,
                  self.attemptID == attempt else { return }
            self.runVideoOutputCheck(reason: reason, generation: generation, attempt: attempt)
        }
    }

    private func runVideoOutputCheck(reason: String, generation: Int, attempt: Int) {
        guard generation == videoTransferGeneration, attempt == attemptID, currentItem != nil else { return }
        guard status == .playing else {
            PlaybackLog.shared.log("video-output check skipped reason=\(reason) status=\(status.logName)")
            return
        }
        if activeBackend == .vlc {
            checkVLCVideoOutput(reason: reason, generation: generation, attempt: attempt)
        } else {
            checkAVVideoOutput(reason: reason, generation: generation, attempt: attempt)
        }
    }

    private func vlcOutputSnapshot() -> (pictures: UInt64, bytes: UInt64) {
        let stats = vlcPlayer.media?.statistics
        let pictures = stats?.displayedPictures ?? 0
        let bytes = (stats?.readBytes ?? 0) &+ (stats?.demuxReadBytes ?? 0)
        return (pictures, bytes)
    }

    private func vlcPicturesAdvanced(current: UInt64) -> Bool {
        guard let baseline = videoOutputBaselinePictures else { return false }
        return current > baseline
    }

    private func checkVLCVideoOutput(reason: String, generation: Int, attempt: Int) {
        guard vlcPlayer.state == .playing else {
            PlaybackLog.shared.log("video-output check skipped reason=\(reason) vlcState=\(Self.vlcStateName(vlcPlayer.state))")
            return
        }
        if vlcVideoView.window == nil {
            PlaybackLog.shared.log("video-output check: active view has no window — reattaching")
            reattachActiveVideoView(reason: "video output recovery")
            return
        }
        let stats = vlcPlayer.media?.statistics
        let snapshot = vlcOutputSnapshot()
        let baselinePictures = videoOutputBaselinePictures ?? 0
        let baselineBytes = videoOutputBaselineBytes ?? 0
        let pictureDelta = snapshot.pictures >= baselinePictures ? snapshot.pictures - baselinePictures : 0
        let byteDelta = snapshot.bytes >= baselineBytes ? snapshot.bytes - baselineBytes : 0
        let hasOut = vlcPlayer.hasVideoOut
        let picturesAdvanced = vlcPicturesAdvanced(current: snapshot.pictures)
        if snapshot.pictures > 0 {
            hasSeenFirstPictureThisAttempt = true
        }
        // If we have a picture baseline, require displayed pictures to advance (or hasVideoOut when
        // the stats counter is unavailable). A live vout that stopped painting can still report
        // hasVideoOut, so pictures are the stronger signal after moving the drawable.
        let outputOK: Bool
        if stats == nil {
            outputOK = hasOut
        } else if videoOutputBaselinePictures == nil {
            outputOK = hasOut || snapshot.pictures > 0
        } else {
            outputOK = picturesAdvanced
        }
        if outputOK {
            PlaybackLog.shared.log(
                "video-output check OK reason=\(reason) hasVideoOut=\(hasOut) "
                + "picturesDelta=\(pictureDelta) bytesDelta=\(byteDelta)"
            )
            videoOutputRecoveryPhase = 0
            videoOutputRecoveryUntil = Date().addingTimeInterval(1.0)
            return
        }
        handleFailedVideoOutput(
            reason: reason,
            generation: generation,
            attempt: attempt,
            hasVideoOut: hasOut,
            pictureDelta: pictureDelta,
            byteDelta: byteDelta
        )
    }

    private func checkAVVideoOutput(reason: String, generation: Int, attempt: Int) {
        if avPlayerView.window == nil {
            PlaybackLog.shared.log("video-output check: active view has no window — reattaching")
            reattachActiveVideoView(reason: "video output recovery")
            return
        }
        let ready = avPlayerView.playerLayer.isReadyForDisplay
        if ready {
            hasSeenFirstPictureThisAttempt = true
            PlaybackLog.shared.log("video-output check OK reason=\(reason) backend=avPlayer readyForDisplay=true")
            videoOutputRecoveryPhase = 0
            videoOutputRecoveryUntil = Date().addingTimeInterval(1.0)
            return
        }
        let bytes = avTransferredBytes()
        let baselineBytes = videoOutputBaselineBytes ?? 0
        let byteDelta = bytes >= baselineBytes ? bytes - baselineBytes : 0
        handleFailedVideoOutput(
            reason: reason,
            generation: generation,
            attempt: attempt,
            hasVideoOut: false,
            pictureDelta: 0,
            byteDelta: byteDelta
        )
    }

    private func handleFailedVideoOutput(
        reason: String,
        generation: Int,
        attempt: Int,
        hasVideoOut: Bool,
        pictureDelta: UInt64,
        byteDelta: UInt64
    ) {
        PlaybackLog.shared.log(
            "video-output check FAILED reason=\(reason) hasVideoOut=\(hasVideoOut) "
            + "picturesDelta=\(pictureDelta) bytesDelta=\(byteDelta) phase=\(videoOutputRecoveryPhase)"
        )
        if videoOutputRecoveryPhase == 0 {
            videoOutputRecoveryPhase = 1
            videoOutputRecoveryUntil = Date().addingTimeInterval(6.0)
            reassertVideoOutput()
            PlaybackLog.shared.log("video-output recovery: re-asserted drawable/layout reason=\(reason)")
            captureVideoOutputBaselines()
            scheduleVideoOutputRecoveryCheck(reason: reason, generation: generation, attempt: attempt)
            return
        }
        videoOutputRecoveryPhase = 0
        let eligibility = videoOutputRestartEligibility(pictureDelta: pictureDelta, byteDelta: byteDelta)
        if eligibility.allowed {
            restartForVideoOutputRecovery(reason: reason)
        } else {
            PlaybackLog.shared.log("video-output recovery: restart skipped reason=\(eligibility.reason)")
        }
    }

    private func videoOutputRestartEligibility(
        pictureDelta: UInt64,
        byteDelta: UInt64
    ) -> (allowed: Bool, reason: String) {
        guard let item = currentItem else { return (false, "no item") }
        if isRecording { return (false, "recording") }
        if item.isLive { return (false, "live") }
        if !streamHasVideoTrack() { return (false, "no video track") }
        if !hasSeenFirstPictureThisAttempt { return (false, "no first picture yet") }
        if status != .playing { return (false, "status \(status.logName)") }
        if Date() < seekGraceUntil { return (false, "seek/resume in progress") }
        if currentResumeSeconds != nil { return (false, "resume pending") }
        if vlcStallActive || avStallDetected { return (false, "stalled") }
        if !videoOutputHadPicturesBeforeMove { return (false, "no pictures before move") }
        guard let slot = activeVideoView.superview as? VideoSlotNSView,
              isSlotInVisibleWindow(slot) else { return (false, "not in a visible slot") }
        if videoOutputRestartUsedForMove { return (false, "already restarted for this move") }
        if Date().timeIntervalSince(videoOutputMoveDate) < 4.0 { return (false, "grace period") }
        if byteDelta == 0 { return (false, "no bytes arriving") }
        if pictureDelta > 0 { return (false, "pictures advanced") }
        return (true, "eligible")
    }

    private func streamHasVideoTrack() -> Bool {
        if activeBackend == .vlc {
            if vlcPlayer.hasVideoOut { return true }
            if !vlcPlayer.videoTracks.isEmpty { return true }
            return false
        }
        return avPlayerView.playerLayer.isReadyForDisplay || hasSeenFirstPictureThisAttempt
    }

    private func reassertVideoOutput() {
        if activeBackend == .vlc {
            vlcPlayer.drawable = vlcVideoView
            vlcVideoView.fillScreen = (aspectRatio == .fill)
            vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
            if let superview = vlcVideoView.superview, vlcVideoView.frame != superview.bounds {
                vlcVideoView.frame = superview.bounds
            }
            vlcVideoView.needsLayout = true
            vlcVideoView.layoutSubtreeIfNeeded()
            vlcVideoView.needsDisplay = true
            vlcVideoView.displayIfNeeded()
            vlcVideoView.window?.displayIfNeeded()
            return
        }
        if avPlayerView.playerLayer.player !== player {
            avPlayerView.playerLayer.player = player
        }
        avPlayerView.playerLayer.videoGravity = aspectRatio.videoGravity
        if let superview = avPlayerView.superview, avPlayerView.frame != superview.bounds {
            avPlayerView.frame = superview.bounds
        }
        avPlayerView.needsLayout = true
        avPlayerView.layoutSubtreeIfNeeded()
        avPlayerView.layer?.setNeedsDisplay()
        avPlayerView.playerLayer.setNeedsDisplay()
        CATransaction.flush()
    }

    private func restartForVideoOutputRecovery(reason: String) {
        guard let item = currentItem else { return }
        videoOutputRestartUsedForMove = true
        reconnectTimestampsByItem[item.id, default: []].append(Date())
        if !item.isLive, currentTime > 0 {
            currentResumeSeconds = currentTime
        } else if item.isLive {
            currentResumeSeconds = nil
        }
        let resumeLabel = currentResumeSeconds.map { String(format: "%.1fs", $0) } ?? "start"
        PlaybackLog.shared.log(
            "video-output recovery: restarting attempt at \(resumeLabel) "
            + "url=\(Self.redactedURLString(item.streamURL)) reason=\(reason)"
        )
        videoOutputRecoveryPhase = 0
        videoOutputMoveDate = Date()
        videoOutputRecoveryUntil = Date().addingTimeInterval(5.0)
        pendingVideoOutputVerification = true
        startStartupBudget(for: item)
        startCurrentAttempt(item: item)
    }

    deinit {
        diagnosticsTask?.cancel()
        osdDismissTask?.cancel()
        startupBudgetTask?.cancel()
        rememberShapeTask?.cancel()
        avStallTask?.cancel()
        probeTask?.cancel()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        connectionStartTask?.cancel()
        connectionStatusTask?.cancel()
        networkLossTask?.cancel()
        videoOutputCheckTask?.cancel()
        playingStableTask?.cancel()
        recordingTimerTask?.cancel()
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

    /// True while a stream connection is active or an attempt/reconnect is pending.
    var isPlaybackConnectionBusy: Bool {
        if isAttemptScheduled || isReconnecting || isAdvancingFallback || isWaitingForNetwork {
            return true
        }
        guard currentItem != nil else { return false }
        switch status {
        case .loading, .playing, .paused, .buffering:
            return true
        case .idle, .ended, .failed:
            return false
        }
    }

    /// True when a mid-stream rebuffer can be paused by the user (initial loading cannot).
    var isMidStreamBuffering: Bool {
        status == .buffering && didPlayCurrentAttempt && !isWaitingForNetwork
            && !isReconnecting && !isAttemptScheduled
    }

    func setSensitiveStrings(_ secrets: [String]) {
        sensitiveStrings = secrets.filter { !$0.isEmpty }
    }

    private func sanitized(_ text: String) -> String {
        PlaybackLogSanitizer.sanitize(text, secrets: sensitiveStrings)
    }


    private var isSingleConnectionAccount: Bool {
        guard let max = currentMaxConnections else { return false }
        return max <= 1
    }

    private var minimumConnectionSpacing: TimeInterval {
        isSingleConnectionAccount ? 2.5 : 1.0
    }

    private var effectiveBufferProfile: StreamBufferProfile {
        sessionBufferProfile ?? bufferProfile
    }

    func play(
        item: PlayableItem,
        backend: PlaybackBackend? = nil,
        resumeAt seconds: TimeInterval? = nil,
        maxConnections: Int? = nil
    ) {
        // Persist the outgoing item's position before any state is replaced.
        reportProgressIfNeeded(force: true)
        if let backend {
            preferredBackend = backend
        }
        activeBackend = preferredBackend
        currentMaxConnections = maxConnections
        urlCandidates = Self.expandedURLCandidates(for: item)
        uaCandidates = buildUserAgentCandidates(for: item, backend: activeBackend)
        applyRememberedShapeIfAvailable(for: item)
        urlAttemptIndex = 0
        uaAttemptIndex = 0
        currentResumeSeconds = (seconds ?? 0) > 5 ? seconds : nil
        reconnectAttempt = 0
        didReportRememberedFailureForAttempt = false
        didReportRememberedShapeShortDropForTune = false
        shortLiveDropsThisItem = 0
        consecutiveShortDropsOnCurrentCandidate = 0
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        isWaitingForNetwork = false
        isReconnecting = false
        statusMessage = nil
        lastErrorDetail = nil
        sessionBufferProfile = nil
        didStepUpBufferForCurrentItem = false
        reconnectTimestampsByItem[item.id] = []
        PlaybackLog.shared.log(
            "play request kind=\(item.kind.rawValue) backend=\(activeBackend.rawValue) "
            + "url=\(Self.redactedURLString(item.streamURL)) "
            + "maxConnections=\(maxConnections.map(String.init) ?? "unknown")"
        )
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
        uaCandidates = buildUserAgentCandidates(for: item, backend: activeBackend)
        applyRememberedShapeIfAvailable(for: item)
        urlAttemptIndex = 0
        uaAttemptIndex = 0
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        } else {
            currentResumeSeconds = nil
        }
        reconnectAttempt = 0
        didReportRememberedFailureForAttempt = false
        didReportRememberedShapeShortDropForTune = false
        shortLiveDropsThisItem = 0
        consecutiveShortDropsOnCurrentCandidate = 0
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        isWaitingForNetwork = false
        isReconnecting = false
        statusMessage = nil
        lastErrorDetail = nil
        sessionBufferProfile = nil
        didStepUpBufferForCurrentItem = false
        reconnectTimestampsByItem[item.id] = []
        PlaybackLog.shared.log(
            "reload request kind=\(item.kind.rawValue) backend=\(activeBackend.rawValue) "
            + "url=\(Self.redactedURLString(item.streamURL)) "
            + "maxConnections=\(currentMaxConnections.map(String.init) ?? "unknown")"
        )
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
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        shortLiveDropsThisItem = 0
        consecutiveShortDropsOnCurrentCandidate = 0
        didNoteLiveDropForAttempt = false
        currentAttemptPlayingStartedAt = nil
        hasCompletedInitialVLCBuffer = false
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
        lastErrorDetail = nil
        statusMessage = nil
        activeURLLabel = "—"
        syncNowPlaying()
    }

    func play() {
        guard let item = currentItem else { return }
        switch status {
        case .ended:
            restartFromBeginning(item)
            return
        case .failed:
            // A failed item has no loaded media; reload it instead of pretending to play.
            reload()
            return
        case .idle, .loading, .buffering:
            // Playback is already starting; never force `.playing` before the engine agrees.
            return
        case .playing, .paused:
            break
        }
        if activeBackend == .vlc {
            vlcPlayer.play()
            if playbackRate != 1.0 { vlcPlayer.rate = playbackRate }
        } else {
            player.play()
            if playbackRate != 1.0 { player.rate = playbackRate }
        }
        if status != .playing { status = .playing }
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
        switch status {
        case .ended:
            restartFromBeginning(item)
            return
        case .failed:
            reload()
            return
        case .buffering where didPlayCurrentAttempt && !isWaitingForNetwork && !isReconnecting && !isAttemptScheduled:
            // A mid-stream rebuffer can still be paused by the user.
            pause()
            return
        case .idle, .loading, .buffering:
            return
        case .playing, .paused:
            break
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
        didReportRememberedFailureForAttempt = false
        didReportRememberedShapeShortDropForTune = false
        shortLiveDropsThisItem = 0
        consecutiveShortDropsOnCurrentCandidate = 0
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        currentResumeSeconds = nil
        currentTime = 0
        lastErrorDetail = nil
        statusMessage = nil
        isWaitingForNetwork = false
        isReconnecting = false
        sessionBufferProfile = nil
        didStepUpBufferForCurrentItem = false
        reconnectTimestampsByItem[item.id] = []
        PlaybackLog.shared.log("replay request kind=\(item.kind.rawValue) url=\(Self.redactedURLString(item.streamURL))")
        startStartupBudget(for: item)
        startCurrentAttempt(item: item)
    }

    func toggleMute() {
        isMuted.toggle()
        postOSDMessage(icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", text: isMuted ? "Muted" : "Unmuted")
    }

    func adjustVolume(by delta: Float) {
        let next = max(0, min(1, volume + delta))
        volume = next
        if next > 0 && isMuted { isMuted = false }
        let percent = Int((next * 100).rounded())
        let icon = next == 0 ? "speaker.slash.fill" : (next < 0.4 ? "speaker.wave.1.fill" : (next < 0.75 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"))
        postOSDMessage(icon: icon, text: "Volume \(percent)%")
    }

    private func clockString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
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
        guard isSeekable else {
            postOSDMessage(icon: "exclamationmark.triangle", text: "Seeking not available")
            return
        }
        var target = max(0, currentTime + delta)
        if duration > 0 { target = min(target, max(0, duration - 1)) }
        seek(to: target)
        let label = delta > 0 ? "+\(Int(delta))s" : "\(Int(delta))s"
        postOSDMessage(icon: delta > 0 ? "goforward.10" : "gobackward.10", text: "\(label) · \(clockString(target))")
    }

    func seek(toFraction fraction: Double) {
        guard isSeekable, duration > 0 else {
            postOSDMessage(icon: "exclamationmark.triangle", text: "Seeking not available")
            return
        }
        let clamped = max(0, min(1, fraction))
        let target = max(0, min(duration - 1, duration * clamped))
        seek(to: target)
        postOSDMessage(icon: "arrow.right.to.line", text: "\(Int((clamped * 100).rounded()))% · \(clockString(target))")
    }

    func seekToStart() {
        guard isSeekable, duration > 0 else {
            postOSDMessage(icon: "exclamationmark.triangle", text: "Seeking not available")
            return
        }
        seek(to: 0)
        postOSDMessage(icon: "backward.end.fill", text: "Start · 0:00")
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

    func stepPlaybackRate(_ direction: Int) {
        guard let item = currentItem, !item.isLive else {
            postOSDMessage(icon: "speedometer", text: "Speed is fixed on live streams")
            return
        }
        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        let currentIndex = rates.enumerated().min(by: { abs($0.element - playbackRate) < abs($1.element - playbackRate) })?.offset ?? 2
        let nextIndex = max(0, min(rates.count - 1, currentIndex + direction))
        setPlaybackRate(rates[nextIndex])
    }

    func resetPlaybackRate() {
        guard let item = currentItem, !item.isLive else {
            postOSDMessage(icon: "speedometer", text: "Speed is fixed on live streams")
            return
        }
        setPlaybackRate(1.0)
    }

    func cycleSubtitleTrack() {
        guard currentItem != nil else { return }
        guard !subtitleTracks.isEmpty else {
            postOSDMessage(icon: "captions.bubble", text: "No Subtitles")
            return
        }
        let currentIndex = subtitleTracks.firstIndex(where: { $0.id == selectedSubtitleTrackID }) ?? 0
        let next = subtitleTracks[(currentIndex + 1) % subtitleTracks.count]
        selectSubtitleTrack(next)
        postOSDMessage(icon: "captions.bubble", text: "Subtitles: \(next.displayName)")
    }

    func cycleAudioTrack() {
        guard currentItem != nil else { return }
        guard audioTracks.count > 1 else {
            let name = audioTracks.first?.displayName ?? "Default"
            postOSDMessage(icon: "waveform", text: "Audio: \(name)")
            return
        }
        let currentIndex = audioTracks.firstIndex(where: { $0.id == selectedAudioTrackID }) ?? 0
        let next = audioTracks[(currentIndex + 1) % audioTracks.count]
        selectAudioTrack(next)
        postOSDMessage(icon: "waveform", text: "Audio: \(next.displayName)")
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

    private var hasActiveEngineConnection: Bool {
        currentVLCMedia != nil
            || currentAVPlayerItem != nil
            || player.currentItem != nil
            || vlcPlayer.media != nil
            || vlcPlayer.state != .stopped
    }

    private func stopBothEngines() {
        let hadConnection = hasActiveEngineConnection
        invalidateVLCGeneration()
        if let bridge = vlcDelegateBridge {
            retiredVLCDelegateBridges.append(bridge)
            if retiredVLCDelegateBridges.count > 3 {
                retiredVLCDelegateBridges.removeFirst(retiredVLCDelegateBridges.count - 3)
            }
        }
        // Replace the attempt bridge with an inert one so the previous attempt's queued
        // callbacks can no longer match, while `recordingStoppedAt` is still delivered
        // while a recording is being torn down.
        installVLCDelegateBridge(generation: -1)
        cleanupAVObservers()
        probeTask?.cancel()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        playingStableTask?.cancel()
        rememberShapeTask?.cancel()
        rememberShapeTask = nil
        diagnosticsTask?.cancel()
        connectionStartTask?.cancel()
        connectionStartTask = nil
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        isAttemptScheduled = false
        avStallTask?.cancel()
        avStallTask = nil
        isAdvancingFallback = false
        currentVLCMedia = nil
        currentAVPlayerItem = nil
        vlcStallActive = false
        vlcStallStartedDate = nil
        vlcStallBaselinePictures = nil
        vlcStallBaselineBytes = nil
        hasCompletedInitialVLCBuffer = false
        currentAttemptPlayingStartedAt = nil
        avStallDetected = false
        vlcAttemptDidProgress = false
        hasObservedVLCTimeAdvance = false
        hasObservedVLCVideoAdvance = false
        lastVLCDisplayedPictures = nil
        lastVLCReadBytes = nil
        lastVLCDemuxReadBytes = nil
        lastAVBytesTransferred = nil
        lastAVLoadedSeconds = nil
        hasSeenFirstPictureThisAttempt = false
        didPlayCurrentAttempt = false
        videoOutputCheckTask?.cancel()
        videoOutputCheckTask = nil
        videoTransferGeneration += 1
        videoOutputRecoveryPhase = 0
        didRememberShapeForAttempt = false

        player.pause()
        player.replaceCurrentItem(with: nil)

        if vlcPlayer.isPlaying || vlcPlayer.state != .stopped {
            vlcPlayer.stop()
        }
        vlcPlayer.media = nil
        if hadConnection {
            lastConnectionStopDate = Date()
        }
    }

    private func nextAttemptSpacing(now: Date = Date()) -> TimeInterval {
        let minimum = minimumConnectionSpacing
        var spacing: TimeInterval = 0
        if let launch = lastAttemptLaunchDate {
            spacing = max(spacing, minimum - now.timeIntervalSince(launch))
        }
        if let stop = lastConnectionStopDate {
            spacing = max(spacing, minimum - now.timeIntervalSince(stop))
        }
        return max(0, spacing)
    }

    private func startCurrentAttempt(item: PlayableItem) {
        // Retries of the same item keep their saved position (pending resume wins over a 0s playhead).
        if currentItem?.id == item.id {
            reportProgressIfNeeded(force: true)
        }
        stopBothEngines()
        let spacing = nextAttemptSpacing()
        if spacing > 0 {
            PlaybackLog.shared.log(
                "attempt spacing wait \(String(format: "%.1f", spacing))s "
                + "maxConnections=\(currentMaxConnections.map(String.init) ?? "unknown")"
            )
        }

        guard !urlCandidates.isEmpty else {
            currentItem = item
            statusMessage = nil
            cancelStartupBudget()
            isReconnecting = false
            isWaitingForNetwork = false
            status = .failed("No valid stream URL available.")
            PlaybackLog.shared.log("final failure no valid stream URL item=\(item.id)")
            return
        }

        let targetURL = urlCandidates[min(urlAttemptIndex, urlCandidates.count - 1)]
        let chosenUA = uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil

        attemptID += 1
        let myAttempt = attemptID
        activateCallbackGenerations()
        prepareAttemptState(item: item, targetURL: targetURL, chosenUA: chosenUA)
        reattachActiveVideoView(reason: "attempt prepared")
        PlaybackLog.shared.log(
            "attempt start #\(myAttempt) urlIndex=\(urlAttemptIndex) ua=\(activeUserAgentLabel) "
            + "url=\(activeURLLabel) delay=\(String(format: "%.1f", spacing))s"
        )
        isAttemptScheduled = true
        connectionStartTask?.cancel()
        connectionStartTask = Task { @MainActor [weak self] in
            if spacing > 0 {
                try? await Task.sleep(nanoseconds: UInt64(spacing * 1_000_000_000))
            }
            guard let self, !Task.isCancelled,
                  self.attemptID == myAttempt,
                  self.currentItem?.id == item.id else { return }
            self.isAttemptScheduled = false
            self.connectionStartTask = nil
            self.launchAttempt(item: item, url: targetURL, userAgent: chosenUA, attempt: myAttempt)
        }
    }

    private func prepareAttemptState(item: PlayableItem, targetURL: URL, chosenUA: String?) {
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
        lastErrorDetail = nil
        diagnostics = StreamDiagnostics(uri: Self.redactedURLString(targetURL))
        activeURLLabel = Self.redactedURLString(targetURL)
        activeUserAgentLabel = Self.userAgentLogLabel(chosenUA)
        didPlayCurrentAttempt = false
        currentAttemptPlayingStartedAt = nil
        didNoteLiveDropForAttempt = false
        hasCompletedInitialVLCBuffer = false
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        vlcStallActive = false
        vlcStallStartedDate = nil
        vlcStallCount = 0
        vlcAttemptDidProgress = false
        hasObservedVLCTimeAdvance = false
        hasObservedVLCVideoAdvance = false
        hasSeenFirstPictureThisAttempt = false
        lastVLCDisplayedPictures = nil
        lastVLCPlaybackPosition = nil
        lastVLCAdvanceDate = Date()
        lastVLCByteActivityDate = Date()
        lastVLCReadBytes = nil
        lastVLCDemuxReadBytes = nil
        lastAVBytesTransferred = nil
        lastAVLoadedSeconds = nil
        lastAttemptProgressDate = Date()
        avStallDetected = false
        activeAttemptURL = targetURL
        activeAttemptUserAgent = chosenUA
        didRememberShapeForAttempt = false
    }

    private func launchAttempt(item: PlayableItem, url: URL, userAgent: String?, attempt: Int) {
        guard attemptID == attempt, currentItem?.id == item.id else { return }
        activeAttemptURL = url
        activeAttemptUserAgent = userAgent
        didRememberShapeForAttempt = false
        currentAttemptPlayingStartedAt = nil
        didNoteLiveDropForAttempt = false
        hasCompletedInitialVLCBuffer = false
        lastAttemptLaunchDate = Date()
        lastAttemptProgressDate = Date()
        lastVLCByteActivityDate = Date()
        lastVLCAdvanceDate = Date()
        lastVLCPlaybackPosition = nil
        lastVLCReadBytes = nil
        lastVLCDemuxReadBytes = nil
        startDiagnosticsLoop()
        startWatchdog(for: item)
        if activeBackend == .vlc {
            startVLCPlayback(item: item, url: url, userAgent: userAgent)
        } else {
            startAVPlayback(item: item, url: url, userAgent: userAgent)
        }
    }

    private func noteAttemptProgress() {
        lastAttemptProgressDate = Date()
    }

    private func activateCallbackGenerations() {
        nextVLCGeneration += 1
        activeVLCGeneration = nextVLCGeneration
    }

    private func invalidateVLCGeneration() {
        activeVLCGeneration = nil
        nextVLCGeneration += 1
    }

    private func startStartupBudget(for item: PlayableItem) {
        startupBudgetTask?.cancel()
        startupBudgetItemID = item.id
        let started = Date()
        startupBudgetStartedAt = started
        startupBudgetDeadline = started.addingTimeInterval(60)
        startupBudgetTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled,
                      self.currentItem?.id == item.id,
                      self.startupBudgetItemID == item.id,
                      !self.didPlayCurrentAttempt else { return }
                guard let deadline = self.startupBudgetDeadline else { return }
                guard Date() >= deadline else { continue }
                switch self.status {
                case .loading, .buffering:
                    PlaybackLog.shared.log("startup budget firing item=\(item.id)")
                    self.failStartupBudget(item: item)
                default:
                    break
                }
                return
            }
        }
    }

    /// Quick refusals are not charged the one-connection spacing wait against the 60s budget,
    /// but cumulative extensions are capped at +30s (hard 90s ceiling from user-initiated start).
    private func extendStartupBudget(by seconds: TimeInterval) {
        guard startupBudgetItemID != nil,
              let deadline = startupBudgetDeadline,
              let startedAt = startupBudgetStartedAt else { return }
        let hardCeiling = startedAt.addingTimeInterval(90)
        let extended = min(deadline.addingTimeInterval(seconds), hardCeiling)
        if extended > deadline {
            startupBudgetDeadline = extended
        }
    }

    private func extendStartupBudgetForQuickRefusalIfNeeded() {
        let elapsed = Date().timeIntervalSince(lastAttemptLaunchDate ?? Date())
        if elapsed <= 2.0 {
            PlaybackLog.shared.log(
                "quick refusal after \(String(format: "%.1f", elapsed))s — budget extended by spacing"
            )
            extendStartupBudget(by: minimumConnectionSpacing)
        }
    }

    private func failStartupBudget(item: PlayableItem) {
        let elapsedSeconds = max(
            1,
            Int(round(Date().timeIntervalSince(startupBudgetStartedAt ?? Date().addingTimeInterval(-60))))
        )
        noteRememberedShapeFailureIfNeeded()
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        cancelStartupBudget()
        isAdvancingFallback = false
        isWaitingForNetwork = false
        isReconnecting = false
        stopBothEngines()
        statusMessage = nil
        let message = "Timed out after \(elapsedSeconds) seconds — the server never started the stream."
        status = .failed(message)
        PlaybackLog.shared.log("final failure reason=startup budget elapsed=\(elapsedSeconds)s item=\(item.id)")
        let primaryURL = urlCandidates.first ?? item.streamURL
        runFailureProbe(for: item, url: primaryURL, userAgent: uaCandidates.first ?? nil)
    }

    private func cancelStartupBudget() {
        startupBudgetTask?.cancel()
        startupBudgetTask = nil
        startupBudgetItemID = nil
        startupBudgetDeadline = nil
        startupBudgetStartedAt = nil
    }

    /// Fails over to the next URL/User-Agent if a stream never starts (some panels hang instead of erroring).
    /// Progress-aware: an attempt that has opened / buffered and is still receiving bytes is alive.
    private func startWatchdog(for item: PlayableItem) {
        watchdogTask?.cancel()
        let myAttempt = attemptID
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                      self.currentItem?.id == item.id, !self.didPlayCurrentAttempt else { return }
                guard self.status == .loading || self.status == .buffering else { return }
                let idle = Date().timeIntervalSince(self.lastAttemptProgressDate)
                if idle >= 15.0 {
                    PlaybackLog.shared.log(
                        "watchdog firing idle=\(String(format: "%.1f", idle))s attempt=#\(myAttempt) "
                        + "url=\(self.activeURLLabel)"
                    )
                    self.watchdogTask = nil
                    self.handleAttemptFailure(message: "Timed out waiting for the stream to start.", allowFallback: true)
                    return
                }
            }
        }
    }

    // MARK: - VLCKit Playback

    private func installVLCDelegateBridge(generation: Int) {
        let bridge = VLCDelegateBridge(generation: generation)
        bridge.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeVLCGeneration == generation,
                      self.activeBackend == .vlc,
                      let media = self.currentVLCMedia,
                      self.vlcPlayer.media === media else { return }
                self.handleVLCStateChange(newState)
            }
        }
        bridge.onBufferingChanged = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeVLCGeneration == generation,
                      self.activeBackend == .vlc,
                      self.currentItem != nil,
                      let media = self.currentVLCMedia,
                      self.vlcPlayer.media === media else { return }
                self.handleVLCBufferingChange(progress)
            }
        }
        bridge.onLengthChanged = { [weak self] length in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeVLCGeneration == generation,
                      self.activeBackend == .vlc,
                      let item = self.currentItem,
                      !item.isLive,
                      length > 0,
                      let media = self.currentVLCMedia,
                      self.vlcPlayer.media === media else { return }
                self.updateDuration(Double(length) / 1000)
            }
        }
        bridge.onRecordingStarted = { [weak self] in
            Task { @MainActor [weak self] in
                self?.isRecording = true
            }
        }
        bridge.onRecordingStopped = { [weak self] url in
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
        vlcDelegateBridge = bridge
        vlcPlayer.delegate = bridge
    }

    private func startVLCPlayback(item: PlayableItem, url: URL, userAgent: String?) {
        guard let media = VLCMedia(url: url) else {
            PlaybackLog.shared.log("vlc media creation failed url=\(Self.redactedURLString(url))")
            handleAttemptFailure(message: "VLCKit could not create media for URL.", allowFallback: true)
            return
        }
        let profile = effectiveBufferProfile
        // Tuned buffering + hardware decoding + auto deinterlacing for smooth 4K/UHD & interlaced live TV.
        media.addOption(":network-caching=\(item.isLive ? profile.vlcLiveCachingMs : profile.vlcVODCachingMs)")
        media.addOption(":live-caching=\(profile.vlcLiveCachingMs)")
        media.addOption(":file-caching=2000")
        media.addOption(":avcodec-hw=any")
        media.addOption(":avcodec-threads=0")
        media.addOption(":drop-late-frames")
        media.addOption(":deinterlace=-1")
        if !isSingleConnectionAccount {
            media.addOption(":http-reconnect")
        }
        media.addOption(":http-forward-cookies")
        if let userAgent, !userAgent.isEmpty {
            media.addOption(":http-user-agent=\(userAgent)")
        }
        if (vlcPlayer.drawable as? VLCVideoView) !== vlcVideoView {
            vlcPlayer.drawable = vlcVideoView
        }
        reattachActiveVideoView(reason: "vlc media start")
        installVLCDelegateBridge(generation: activeVLCGeneration ?? 0)
        currentVLCMedia = media
        vlcPlayer.media = media
        vlcPlayer.audio?.isMuted = isMuted
        vlcPlayer.audio?.volume = Int32(volume * 100)
        vlcVideoView.fillScreen = (aspectRatio == .fill)
        vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
        vlcPlayer.play()
    }

    private func handleVLCBufferingChange(_ progress: Float) {
        guard activeBackend == .vlc,
              currentItem != nil,
              let media = currentVLCMedia,
              vlcPlayer.media === media,
              status != .paused, status != .idle, status != .ended,
              Date() >= seekGraceUntil else { return }
        if case .failed = status { return }
        vlcAttemptDidProgress = true
        noteAttemptProgress()

        if progress >= 1.0 {
            handleVLCBufferingComplete()
        } else {
            handleVLCBufferingInProgress(progress)
        }
    }

    private func handleVLCBufferingComplete() {
        guard didPlayCurrentAttempt else { return }
        hasCompletedInitialVLCBuffer = true
        guard status == .buffering else { return }
        if vlcStallActive {
            logVLCStallRecovered(reason: "buffering complete")
        }
        PlaybackLog.shared.log("buffering complete progress=1.0 status=\(status.logName)")
        clearVLCStallState()
        lastVLCPlaybackPosition = nil
        lastVLCAdvanceDate = Date()
        status = .playing
    }

    private func handleVLCBufferingInProgress(_ progress: Float) {
        let now = Date()
        if didPlayCurrentAttempt, !hasCompletedInitialVLCBuffer,
           let startedAt = currentAttemptPlayingStartedAt,
           now.timeIntervalSince(startedAt) <= 6.0 {
            if status != .buffering {
                PlaybackLog.shared.log(
                    "initial buffer fill progress=\(String(format: "%.2f", progress)) status=\(status.logName)"
                )
                status = .buffering
            }
            return
        }
        if status == .playing {
            if !vlcStallActive {
                PlaybackLog.shared.log("buffering start progress=\(String(format: "%.2f", progress)) status=playing")
                beginVLCStall(
                    reason: "buffering progress \(String(format: "%.2f", progress))",
                    secondsWithoutPictures: now.timeIntervalSince(lastVLCAdvanceDate)
                )
                status = .buffering
            }
            return
        }
        if status != .buffering {
            PlaybackLog.shared.log("buffering start progress=\(String(format: "%.2f", progress)) status=\(status.logName)")
            status = .buffering
        }
        if didPlayCurrentAttempt && !vlcStallActive {
            beginVLCStall(
                reason: "buffering progress \(String(format: "%.2f", progress))",
                secondsWithoutPictures: now.timeIntervalSince(lastVLCAdvanceDate)
            )
        }
    }

    private func handleVLCStateChange(_ newState: VLCMediaPlayerState) {
        guard activeBackend == .vlc,
              !isWaitingForNetwork,
              let item = currentItem else { return }
        PlaybackLog.shared.log("vlc state \(Self.vlcStateName(newState)) status=\(status.logName)")
        if case .failed = status { return }
        switch newState {
        case .opening:
            handleVLCOpening()
        case .playing:
            handleVLCPlaying(item: item)
        case .paused:
            vlcStallActive = false
            vlcStallStartedDate = nil
            if status != .paused && status != .ended { status = .paused }
        case .error:
            handleVLCError(item: item)
        case .stopped:
            handleVLCStopped(item: item)
        case .stopping, .nothingSpecial:
            break
        @unknown default:
            break
        }
    }

    private func handleVLCOpening() {
        if let media = currentVLCMedia, vlcPlayer.media === media {
            vlcAttemptDidProgress = true
            noteAttemptProgress()
        }
        if !didPlayCurrentAttempt && status != .loading {
            status = .loading
        }
    }

    private func handleVLCPlaying(item: PlayableItem) {
        didPlayCurrentAttempt = true
        if currentAttemptPlayingStartedAt == nil {
            currentAttemptPlayingStartedAt = Date()
        }
        vlcAttemptDidProgress = true
        noteAttemptProgress()
        isReconnecting = false
        lastErrorDetail = nil
        statusMessage = nil
        cancelStartupBudget()
        if status != .playing { status = .playing }
        vlcStallActive = false
        vlcStallStartedDate = nil
        lastVLCAdvanceDate = Date()
        lastVLCByteActivityDate = Date()
        lastVLCPlaybackPosition = nil
        updateSeekable(!item.isLive && vlcPlayer.isSeekable)
        applyPendingVLCResumeIfPossible()
        refreshVLCTracks()
        if pendingVideoOutputVerification {
            pendingVideoOutputVerification = false
            videoOutputRecoveryUntil = Date().addingTimeInterval(4.0)
            captureVideoOutputBaselines()
            scheduleVideoOutputCheck(reason: "playback started after view move")
        }
        scheduleStableReconnectReset(item: item)
        scheduleRememberShapeAfterPlayback()
    }

    private func scheduleStableReconnectReset(item: PlayableItem) {
        playingStableTask?.cancel()
        let myAttempt = attemptID
        guard reconnectAttempt > 0 || consecutiveShortDropsOnCurrentCandidate > 0 else { return }
        playingStableTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.status == .playing, self.currentItem?.id == item.id else { return }
            if self.reconnectAttempt > 0 {
                self.reconnectAttempt = 0
            }
            guard self.consecutiveShortDropsOnCurrentCandidate > 0 else { return }
            let played = self.currentAttemptPlayingStartedAt.map { Date().timeIntervalSince($0) } ?? 15
            let remaining = max(0, 30 - played)
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled, self.attemptID == myAttempt,
                      self.status == .playing, self.currentItem?.id == item.id else { return }
            }
            if self.consecutiveShortDropsOnCurrentCandidate > 0 {
                self.consecutiveShortDropsOnCurrentCandidate = 0
                PlaybackLog.shared.log("short drop streak reset after stable playback item=\(item.id)")
            }
        }
    }

    private func handleVLCError(item: PlayableItem) {
        if didPlayCurrentAttempt || isReconnecting {
            let rotated = item.isLive ? noteLiveDropBeforeReconnect(for: item) : false
            let reason = rotated
                ? "Stream dropped repeatedly — trying alternate path…"
                : "Stream interrupted — reconnecting…"
            if attemptReconnect(for: item, reason: reason) { return }
            failPlayback(message: "VLCKit could not play this stream.", item: item)
            return
        }
        extendStartupBudgetForQuickRefusalIfNeeded()
        handleAttemptFailure(message: "VLCKit could not play this stream.", allowFallback: true)
    }

    private func handleVLCStopped(item: PlayableItem) {
        guard !isAdvancingFallback, status != .idle else { return }
        // Reject teardown callbacks from a previous media: require that this attempt's
        // media already reported opening/playing/buffering before trusting `.stopped`.
        guard let media = currentVLCMedia,
              vlcPlayer.media === media,
              vlcPlayer.state == .stopped,
              vlcAttemptDidProgress else { return }
        if didPlayCurrentAttempt || isReconnecting {
            handleVLCStoppedAfterPlayback(item: item)
            return
        }
        switch status {
        case .loading, .buffering:
            extendStartupBudgetForQuickRefusalIfNeeded()
            handleAttemptFailure(message: "Stream closed before playback started.", allowFallback: true)
        default:
            break
        }
    }

    private func handleVLCStoppedAfterPlayback(item: PlayableItem) {
        if item.isLive {
            let rotated = noteLiveDropBeforeReconnect(for: item)
            let reason = rotated
                ? "Stream dropped repeatedly — trying alternate path…"
                : "Live stream ended — reconnecting…"
            if !attemptReconnect(for: item, reason: reason) {
                failPlayback(message: "Live stream ended.", item: item)
            }
            return
        }
        if didPlayCurrentAttempt {
            let nearEnd = duration > 0 && currentTime >= max(duration * 0.9, duration - 20)
            if nearEnd {
                finishVODPlayback(item)
                return
            }
            if duration <= 0 {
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
    }

    private func finishVODPlayback(_ item: PlayableItem) {
        if duration > 0 {
            currentTime = duration
        }
        currentResumeSeconds = nil
        vlcStallActive = false
        vlcStallStartedDate = nil
        avStallTask?.cancel()
        avStallTask = nil
        avStallDetected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnecting = false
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

    private static func reconnectDelay(forAttempt attempt: Int) -> TimeInterval {
        switch attempt {
        case 1: return 2
        case 2: return 4
        case 3: return 8
        default: return 15
        }
    }

    private static func largerBufferProfile(than profile: StreamBufferProfile) -> StreamBufferProfile? {
        switch profile {
        case .lowLatency: return .balanced
        case .balanced: return .ultra4K
        case .ultra4K: return nil
        }
    }

    private func reconnectHistoryCount(for itemID: String, now: Date) -> Int {
        var timestamps = reconnectTimestampsByItem[itemID] ?? []
        timestamps.removeAll { now.timeIntervalSince($0) > 300 }
        reconnectTimestampsByItem[itemID] = timestamps
        return timestamps.count
    }

    private func stepUpBufferIfNeeded(for item: PlayableItem, priorReconnects: Int) -> String? {
        guard item.isLive, activeBackend == .vlc, priorReconnects >= 3 else { return nil }
        if !didStepUpBufferForCurrentItem {
            didStepUpBufferForCurrentItem = true
            let current = effectiveBufferProfile
            if let next = Self.largerBufferProfile(than: current) {
                sessionBufferProfile = next
                PlaybackLog.shared.log(
                    "caching step-up \(current.rawValue) -> \(next.rawValue) "
                    + "item=\(item.id) reconnectsIn5min=\(priorReconnects)"
                )
            } else {
                PlaybackLog.shared.log("caching step-up skipped already maximum profile=\(current.rawValue)")
            }
        }
        guard let active = sessionBufferProfile else { return nil }
        let seconds = Double(active.vlcLiveCachingMs) / 1000.0
        return String(format: "buffer raised to %.1fs", seconds)
    }

    private func failUnstableReconnectLoop(item: PlayableItem) -> Bool {
        PlaybackLog.shared.log("reconnect cap reached count=6 window=300s item=\(item.id)")
        cancelStartupBudget()
        isReconnecting = false
        isAdvancingFallback = false
        statusMessage = nil
        let myAttempt = attemptID
        stopBothEngines()
        let willCheckContention = item.isLive && isSingleConnectionAccount && connectionStatusProvider != nil
        failPlayback(
            message: "Stream is unstable — stopped after repeated reconnects.",
            item: item,
            skipFailureProbe: willCheckContention
        )
        if willCheckContention {
            scheduleConnectionContentionCheck(
                for: item,
                myAttempt: myAttempt,
                priorReconnects: 6,
                afterCap: true
            )
        }
        return true
    }

    @discardableResult
    private func noteLiveDropBeforeReconnect(for item: PlayableItem) -> Bool {
        guard item.isLive, didPlayCurrentAttempt, !didNoteLiveDropForAttempt else { return false }
        didNoteLiveDropForAttempt = true
        guard let startedAt = currentAttemptPlayingStartedAt else { return false }
        let played = Date().timeIntervalSince(startedAt)
        guard played < 25.0 else { return false }
        shortLiveDropsThisItem += 1
        consecutiveShortDropsOnCurrentCandidate += 1
        PlaybackLog.shared.log(
            "live short drop played=\(String(format: "%.1f", played))s "
            + "consecutive=\(consecutiveShortDropsOnCurrentCandidate) session=\(shortLiveDropsThisItem) "
            + "urlIndex=\(urlAttemptIndex) ua=\(Self.userAgentLogLabel(activeAttemptUserAgent)) "
            + "url=\(activeURLLabel)"
        )
        invalidateUnstableRememberedShapeIfNeeded(for: item)
        if consecutiveShortDropsOnCurrentCandidate >= 2 {
            return rotateCandidateAfterRepeatedShortDrops(for: item)
        }
        return false
    }

    private func invalidateUnstableRememberedShapeIfNeeded(for item: PlayableItem) {
        guard isRememberedShapeEligible(item),
              let url = activeAttemptURL,
              let shape = StreamShapeClassifier.classify(url) else { return }
        if didRememberShapeForAttempt {
            didRememberShapeForAttempt = false
            if let remembered = rememberedShape, remembered.shape == shape {
                rememberedShape = nil
            }
            onStreamShapeCleared?(item.accountID, item.isLive, shape, "short drop")
            PlaybackLog.shared.log(
                "remembered stream shape invalidated shape=\(shape.label) "
                + "kind=\(item.isLive ? "live" : "vod") reason=short drop"
            )
            return
        }
        guard !didReportRememberedShapeShortDropForTune else { return }
        guard let remembered = rememberedShape, remembered.shape == shape else { return }
        didReportRememberedShapeShortDropForTune = true
        onRememberedShapeFailed?(item.accountID, item.isLive, shape)
        PlaybackLog.shared.log(
            "remembered stream shape failure after short drop shape=\(shape.label) "
            + "kind=\(item.isLive ? "live" : "vod")"
        )
    }

    @discardableResult
    private func rotateCandidateAfterRepeatedShortDrops(for item: PlayableItem) -> Bool {
        guard !urlCandidates.isEmpty, !uaCandidates.isEmpty else { return false }
        let next = StreamCandidateRotator.nextCandidateIndices(
            urlIndex: urlAttemptIndex,
            urlCount: urlCandidates.count,
            uaIndex: uaAttemptIndex,
            uaCount: uaCandidates.count
        )
        guard next.urlIndex != urlAttemptIndex || next.uaIndex != uaAttemptIndex else { return false }
        urlAttemptIndex = next.urlIndex
        uaAttemptIndex = next.uaIndex
        consecutiveShortDropsOnCurrentCandidate = 0
        let nextURL = urlCandidates[min(urlAttemptIndex, urlCandidates.count - 1)]
        let nextUA = uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil
        let nextLabel = Self.redactedURLString(nextURL)
        PlaybackLog.shared.log(
            "rotating candidate after repeated short drops urlIndex=\(urlAttemptIndex) "
            + "ua=\(Self.userAgentLogLabel(nextUA)) url=\(nextLabel)"
        )
        return true
    }

    private func attemptReconnect(for item: PlayableItem, reason: String) -> Bool {
        guard isNetworkAvailable || item.streamURL.isFileURL else {
            enterWaitingForNetwork()
            return true
        }
        guard reconnectAttempt < maxReconnectAttempts else { return false }
        let now = Date()
        let priorReconnects = reconnectHistoryCount(for: item.id, now: now)
        if priorReconnects >= 6 {
            return failUnstableReconnectLoop(item: item)
        }
        let cacheNote = stepUpBufferIfNeeded(for: item, priorReconnects: priorReconnects)
        reconnectTimestampsByItem[item.id, default: []].append(now)
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delaySeconds = max(Self.reconnectDelay(forAttempt: attempt), minimumConnectionSpacing)
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        } else {
            currentResumeSeconds = nil
        }
        // Fully stop the previous connection before waiting so a one-connection provider can release it.
        stopBothEngines()
        status = .buffering
        let note = cacheNote.map { " · \($0)" } ?? ""
        statusMessage = "\(reason)\(note) (attempt \(attempt)/\(maxReconnectAttempts))"
        isReconnecting = true
        isAdvancingFallback = true
        let myAttempt = attemptID
        PlaybackLog.shared.log(
            "reconnect scheduled reason=\(reason) attempt=\(attempt) delay=\(String(format: "%.0f", delaySeconds))s "
            + "item=\(Self.redactedURLString(item.streamURL)) cacheNote=\(cacheNote ?? "none")"
        )
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == item.id else { return }
            self.reconnectTask = nil
            self.isAdvancingFallback = false
            guard self.isNetworkAvailable || item.streamURL.isFileURL else {
                self.enterWaitingForNetwork()
                return
            }
            self.startCurrentAttempt(item: item)
        }
        if item.isLive, isSingleConnectionAccount, shortLiveDropsThisItem >= 2 {
            scheduleConnectionContentionCheck(
                for: item,
                myAttempt: myAttempt,
                priorReconnects: priorReconnects,
                afterCap: false
            )
        }
        return true
    }

    private func scheduleConnectionContentionCheck(
        for item: PlayableItem,
        myAttempt: Int,
        priorReconnects: Int,
        afterCap: Bool
    ) {
        guard item.isLive, isSingleConnectionAccount,
              let provider = connectionStatusProvider else { return }
        let accountID = item.accountID
        let itemID = item.id
        connectionStatusTask?.cancel()
        connectionStatusTask = Task { @MainActor [weak self] in
            // Wait briefly so our own freshly closed stream is not counted as another device.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, !Task.isCancelled,
                  !self.isWaitingForNetwork,
                  self.attemptID == myAttempt,
                  self.currentItem?.id == itemID else { return }
            if !afterCap, !self.isReconnecting { return }
            let connStatus = await provider(accountID)
            guard !Task.isCancelled,
                  !self.isWaitingForNetwork,
                  self.attemptID == myAttempt,
                  self.currentItem?.id == itemID else { return }
            if !afterCap, !self.isReconnecting { return }
            self.connectionStatusTask = nil
            guard let connStatus,
                  connStatus.maxConnections > 0,
                  connStatus.activeConnections >= connStatus.maxConnections else {
                if afterCap, case .failed = self.status {
                    let primaryURL = self.urlCandidates.first ?? item.streamURL
                    self.runFailureProbe(for: item, url: primaryURL, userAgent: self.uaCandidates.first ?? nil)
                }
                return
            }
            let message = "Connection limit reached (\(connStatus.activeConnections)/\(connStatus.maxConnections) active) — another device may be using this account."
            PlaybackLog.shared.log(
                "connection contention detected active=\(connStatus.activeConnections) "
                + "max=\(connStatus.maxConnections) account=\(accountID.uuidString)"
            )
            let safeMessage = self.sanitized(message)
            if afterCap {
                self.probeTask?.cancel()
                self.lastErrorDetail = nil
                if case .failed = self.status {
                    self.status = .failed(safeMessage)
                } else {
                    self.statusMessage = safeMessage
                }
                return
            }
            self.statusMessage = safeMessage
            let shouldStopFighting = self.shortLiveDropsThisItem >= 2
                || self.reconnectAttempt >= 2
                || priorReconnects >= 2
            if shouldStopFighting {
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.isAdvancingFallback = false
                self.isReconnecting = false
                self.failPlayback(message: message, item: item, skipFailureProbe: true)
            }
        }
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
                    let rotated = self.noteLiveDropBeforeReconnect(for: finished)
                    let reason = rotated
                        ? "Stream dropped repeatedly — trying alternate path…"
                        : "Live stream ended — reconnecting…"
                    if !self.attemptReconnect(for: finished, reason: reason) {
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
        guard didPlayCurrentAttempt, status != .paused, status != .ended else { return }
        guard isNetworkAvailable || item.streamURL.isFileURL else {
            enterWaitingForNetwork()
            return
        }
        avStallDetected = true
        status = .buffering
        avStallTask?.cancel()
        let myAttempt = attemptID
        avStallTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                      self.currentItem?.id == item.id, self.avStallDetected,
                      self.status == .buffering else { return }
                if self.player.timeControlStatus == .playing { return }
                let now = Date()
                let idle = now.timeIntervalSince(self.lastAttemptProgressDate)
                guard now >= self.videoOutputRecoveryUntil, idle >= 15.0 else { continue }
                self.avStallDetected = false
                if !self.attemptReconnect(for: item, reason: "Stream interrupted — reconnecting…") {
                    self.failPlayback(message: "Playback stopped unexpectedly.", item: item)
                }
                return
            }
        }
    }

    private func handleAVFailedToPlayToEnd(item: PlayableItem, error: NSError?) {
        guard activeBackend == .avPlayer, currentItem?.id == item.id else { return }
        if !isNetworkAvailable && !item.streamURL.isFileURL {
            enterWaitingForNetwork()
            return
        }
        let detail = error.map { PlaybackLogSanitizer.errorSummary(domain: $0.domain, code: $0.code) }
        if didPlayCurrentAttempt {
            let rotated = item.isLive ? noteLiveDropBeforeReconnect(for: item) : false
            let reason = rotated
                ? "Stream dropped repeatedly — trying alternate path…"
                : (item.isLive ? "Live stream interrupted — reconnecting…" : "Connection dropped — resuming…")
            if !attemptReconnect(for: item, reason: reason) {
                failPlayback(message: "Playback stopped unexpectedly.", item: item, detail: detail)
            }
        } else {
            handleAttemptFailure(
                message: "Unable to play this stream with AVPlayer.",
                allowFallback: true,
                detail: detail
            )
        }
    }

    private func failPlayback(
        message: String,
        item: PlayableItem,
        detail: String? = nil,
        skipFailureProbe: Bool = false
    ) {
        if let detail { lastErrorDetail = sanitized(detail) }
        cancelStartupBudget()
        statusMessage = nil
        isReconnecting = false
        isWaitingForNetwork = false
        stopBothEngines()
        let safeMessage = sanitized(message)
        status = .failed(safeMessage)
        PlaybackLog.shared.log(
            "final failure message=\(safeMessage) item=\(item.id) url=\(activeURLLabel) "
            + "detail=\(detail == nil ? "none" : "present")"
        )
        guard !skipFailureProbe else { return }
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
            noteAttemptProgress()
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
                    guard let self else { return }
                    await self.loadAVMediaTracks(for: playerItem, attempt: myAttempt)
                }
            }
            if player.rate > 0 {
                markAVPlaybackStarted()
            }

        case .failed:
            let detail: String?
            if let logStatus, logStatus != 0 {
                detail = "HTTP \(logStatus)\(logComment.map { " · \($0)" } ?? "") (UA: \(activeUserAgentLabel))"
            } else if let err = error {
                detail = "\(err.domain) (\(err.code)) · UA: \(activeUserAgentLabel)"
            } else {
                detail = nil
            }
            let safeDetail = detail.map { sanitized($0) }
            if didPlayCurrentAttempt || isReconnecting {
                if !isNetworkAvailable && !item.streamURL.isFileURL {
                    enterWaitingForNetwork()
                    return
                }
                let rotated = item.isLive ? noteLiveDropBeforeReconnect(for: item) : false
                let reason = rotated
                    ? "Stream dropped repeatedly — trying alternate path…"
                    : (item.isLive ? "Stream interrupted — reconnecting…" : "Connection dropped — resuming…")
                if attemptReconnect(for: item, reason: reason) { return }
                failPlayback(message: "Playback stopped unexpectedly.", item: item, detail: safeDetail)
                return
            }
            handleAttemptFailure(
                message: "Unable to play this stream with AVPlayer.",
                allowFallback: true,
                detail: safeDetail
            )

        case .unknown:
            if status != .loading { status = .loading }

        @unknown default:
            break
        }
    }

    private func markAVPlaybackStarted() {
        guard !isWaitingForNetwork else { return }
        didPlayCurrentAttempt = true
        if currentAttemptPlayingStartedAt == nil {
            currentAttemptPlayingStartedAt = Date()
        }
        isReconnecting = false
        lastErrorDetail = nil
        statusMessage = nil
        cancelStartupBudget()
        noteAttemptProgress()
        avStallDetected = false
        avStallTask?.cancel()
        if status != .playing { status = .playing }
        if pendingVideoOutputVerification {
            pendingVideoOutputVerification = false
            captureVideoOutputBaselines()
            scheduleVideoOutputCheck(reason: "playback started after view move")
        }
        if let item = currentItem {
            scheduleStableReconnectReset(item: item)
        }
        scheduleRememberShapeAfterPlayback()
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

    private func handleAttemptFailure(message: String, allowFallback: Bool, detail: String? = nil) {
        guard let item = currentItem, !isAdvancingFallback else { return }
        guard isNetworkAvailable || item.streamURL.isFileURL else {
            enterWaitingForNetwork()
            return
        }
        if isReconnecting {
            if attemptReconnect(for: item, reason: "Reconnecting…") { return }
            failPlayback(message: message, item: item, detail: detail)
            return
        }
        noteRememberedShapeFailureIfNeeded()
        if allowFallback, tryAdvanceFallback(for: item) { return }

        if let detail { lastErrorDetail = sanitized(detail) }
        statusMessage = nil
        isReconnecting = false
        isWaitingForNetwork = false
        cancelStartupBudget()
        stopBothEngines()
        let safeMessage = sanitized(message)
        status = .failed(safeMessage)
        PlaybackLog.shared.log(
            "final failure message=\(safeMessage) item=\(item.id) url=\(activeURLLabel) "
            + "detail=\(detail == nil ? "none" : "present")"
        )
        let primaryURL = urlCandidates.first ?? item.streamURL
        runFailureProbe(for: item, url: primaryURL, userAgent: uaCandidates.first ?? nil)
    }

    private func tryAdvanceFallback(for item: PlayableItem) -> Bool {
        if urlAttemptIndex + 1 < urlCandidates.count {
            urlAttemptIndex += 1
            consecutiveShortDropsOnCurrentCandidate = 0
            let nextLabel = Self.redactedURLString(urlCandidates[urlAttemptIndex])
            status = .buffering
            statusMessage = sanitized("Trying alternate path: \(nextLabel)…")
            PlaybackLog.shared.log(
                "fallback step urlIndex=\(urlAttemptIndex) url=\(nextLabel) ua=\(activeUserAgentLabel)"
            )
            startCurrentAttempt(item: item)
            return true
        }
        if uaAttemptIndex + 1 < uaCandidates.count {
            uaAttemptIndex += 1
            urlAttemptIndex = 0
            consecutiveShortDropsOnCurrentCandidate = 0
            let nextUA = Self.userAgentLogLabel(uaCandidates[uaAttemptIndex])
            status = .buffering
            statusMessage = sanitized("Retrying stream shapes with UA: \(nextUA)…")
            PlaybackLog.shared.log(
                "fallback step ua=\(nextUA) urlIndex=0 url=\(Self.redactedURLString(item.streamURL))"
            )
            startCurrentAttempt(item: item)
            return true
        }
        return false
    }

    private func isRememberedShapeEligible(_ item: PlayableItem) -> Bool {
        item.kind != .catchup && !item.streamURL.isFileURL
    }

    private func applyRememberedShapeIfAvailable(for item: PlayableItem) {
        guard isRememberedShapeEligible(item) else {
            rememberedShape = nil
            return
        }
        guard let remembered = rememberedShapeProvider?(item.accountID, item.isLive) else {
            rememberedShape = nil
            return
        }
        rememberedShape = remembered
        urlCandidates = StreamShapeClassifier.orderedCandidates(urlCandidates, preferredShape: remembered.shape)
        if remembered.hasRememberedUserAgent {
            uaCandidates = StreamShapeClassifier.orderedUserAgents(
                uaCandidates,
                preferred: remembered.userAgent,
                explicitCustomUserAgent: item.userAgent
            )
        }
        let uaLog = remembered.hasRememberedUserAgent ? Self.userAgentLogLabel(remembered.userAgent) : "default"
        PlaybackLog.shared.log(
            "using remembered stream shape \(remembered.shape.label) "
            + "ua=\(uaLog) kind=\(item.isLive ? "live" : "vod") "
            + "failures=\(remembered.consecutiveFailures)"
        )
    }

    private func scheduleRememberShapeAfterPlayback() {
        rememberShapeTask?.cancel()
        let myAttempt = attemptID
        rememberShapeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.status == .playing, self.didPlayCurrentAttempt,
                  (self.hasSeenFirstPictureThisAttempt || self.hasObservedVLCTimeAdvance),
                  let item = self.currentItem else { return }
            self.recordCurrentAttemptShapeIfNeeded(for: item)
        }
    }

    private func recordCurrentAttemptShapeIfNeeded(for item: PlayableItem? = nil) {
        guard !didRememberShapeForAttempt, let item = item ?? currentItem,
              isRememberedShapeEligible(item) else { return }
        let url = activeAttemptURL ?? item.streamURL
        guard let shape = StreamShapeClassifier.classify(url) else { return }
        didRememberShapeForAttempt = true
        onStreamShapeSucceeded?(item.accountID, item.isLive, shape, activeAttemptUserAgent)
        PlaybackLog.shared.log(
            "remembered stream shape learned \(shape.label) "
            + "ua=\(Self.userAgentLogLabel(activeAttemptUserAgent)) kind=\(item.isLive ? "live" : "vod")"
        )
    }

    private func noteRememberedShapeFailureIfNeeded() {
        guard !didReportRememberedFailureForAttempt,
              let item = currentItem,
              isRememberedShapeEligible(item),
              let remembered = rememberedShape,
              !didPlayCurrentAttempt,
              let url = activeAttemptURL,
              let shape = StreamShapeClassifier.classify(url),
              shape == remembered.shape else { return }
        didReportRememberedFailureForAttempt = true
        onRememberedShapeFailed?(item.accountID, item.isLive, shape)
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
        let uaLabel = Self.userAgentLogLabel(userAgent)
        let myAttempt = attemptID
        let itemID = item.id
        let singleConnection = isSingleConnectionAccount
        let delay = singleConnection ? minimumConnectionSpacing : 0
        let redacted = Self.redactedURLString(url)
        probeTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == itemID else { return }
            if singleConnection && self.isPlaybackConnectionBusy {
                PlaybackLog.shared.log("probe skipped single-connection busy url=\(redacted)")
                return
            }
            let detail = await Self.probeHTTPStatus(url: url, userAgent: userAgent, uaLabel: uaLabel)
            guard !Task.isCancelled, self.attemptID == myAttempt,
                  self.currentItem?.id == itemID else { return }
            if singleConnection && self.isPlaybackConnectionBusy {
                PlaybackLog.shared.log("probe discarded single-connection became busy url=\(redacted)")
                return
            }
            if let detail {
                self.lastErrorDetail = self.sanitized(detail)
            }
            PlaybackLog.shared.log("probe finished url=\(redacted) result=\(detail == nil ? "none" : "detail")")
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
            let nsError = error as NSError
            return "Probe failed: \(PlaybackLogSanitizer.errorSummary(domain: nsError.domain, code: nsError.code)) (UA: \(uaLabel))"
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
        PlaybackLogSanitizer.redactedURL(url)
    }

    private nonisolated static let builtInUserAgents: Set<String> = [
        "IPTVSmartersPro",
        "TiviMate/4.7.0",
        "VLC/3.0.21 LibVLC/3.0.21",
        "Lavf/58.76.100",
        "okhttp/4.9.3"
    ]

    /// Only built-in candidate labels may appear in logs; custom per-account strings log as "custom".
    nonisolated static func userAgentLogLabel(_ userAgent: String?) -> String {
        guard let userAgent, !userAgent.isEmpty else { return "Default" }
        return builtInUserAgents.contains(userAgent) ? userAgent : "custom"
    }

    private func loadAVMediaTracks(for playerItem: AVPlayerItem, attempt: Int) async {
        guard attemptID == attempt, currentAVPlayerItem === playerItem, player.currentItem === playerItem else {
            return
        }
        let asset = playerItem.asset

        let loadedAudible = try? await asset.loadMediaSelectionGroup(for: .audible)
        guard !Task.isCancelled, attemptID == attempt,
              currentAVPlayerItem === playerItem, player.currentItem === playerItem else { return }
        if let group = loadedAudible {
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

        let loadedLegible = try? await asset.loadMediaSelectionGroup(for: .legible)
        guard !Task.isCancelled, attemptID == attempt,
              currentAVPlayerItem === playerItem, player.currentItem === playerItem else { return }
        if let group = loadedLegible {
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
            let observedItem = avPlayer.currentItem
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer,
                      let observedItem,
                      self.currentAVPlayerItem === observedItem,
                      self.player.currentItem === observedItem,
                      self.currentItem != nil else { return }
                if self.isWaitingForNetwork { return }
                if case .failed = self.status { return }
                switch control {
                case .playing:
                    self.markAVPlaybackStarted()
                    self.avStallDetected = false
                    self.avStallTask?.cancel()
                case .paused:
                    if self.status != .ended { self.status = .paused }
                case .waitingToPlayAtSpecifiedRate:
                    self.noteAttemptProgress()
                    if self.status != .paused && self.status != .ended {
                        self.status = .buffering
                    }
                    if self.didPlayCurrentAttempt, !self.avStallDetected, !self.isWaitingForNetwork,
                       let item = self.currentItem {
                        self.handleAVStall(item: item)
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    private func startPeriodicTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        let observedPlayer = player
        periodicTimeObserver = observedPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak observedPlayer] time in
            let observedItem = observedPlayer?.currentItem
            Task { @MainActor [weak self] in
                guard let self, self.activeBackend == .avPlayer,
                      let observedItem,
                      self.currentAVPlayerItem === observedItem,
                      self.player.currentItem === observedItem,
                      let playerItem = self.currentAVPlayerItem else { return }
                if self.isWaitingForNetwork { return }
                let sec = time.seconds
                if self.status == .buffering,
                   sec.isFinite, sec >= 0, abs(sec - self.currentTime) > 0.05 {
                    // Playback time advancing means pictures are flowing again.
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
                    self.tickVLCDiagnostics()
                } else if let item = self.player.currentItem {
                    self.tickAVDiagnostics(item: item)
                }
            }
        }
    }

    private func tickVLCDiagnostics() {
        let now = Date()
        let stats = self.vlcPlayer.media?.statistics
        if let stats {
            updateVLCByteActivity(readBytes: stats.readBytes, demuxReadBytes: stats.demuxReadBytes, now: now)
            if stats.displayedPictures > 0 {
                hasSeenFirstPictureThisAttempt = true
            }
        }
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
        if let stats {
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
    }

    private func updateVLCByteActivity(readBytes: UInt64, demuxReadBytes: UInt64, now: Date) {
        var delta: UInt64 = 0
        if let previous = lastVLCReadBytes, readBytes > previous {
            delta &+= readBytes - previous
        }
        if let previous = lastVLCDemuxReadBytes, demuxReadBytes > previous {
            delta &+= demuxReadBytes - previous
        }
        lastVLCReadBytes = readBytes
        lastVLCDemuxReadBytes = demuxReadBytes
        lastVLCByteDelta = delta
        guard delta > 0 else { return }
        lastVLCByteActivityDate = now
        vlcAttemptDidProgress = true
        noteAttemptProgress()
    }

    private func tickAVDiagnostics(item: AVPlayerItem) {
        var snap = StreamDiagnostics(uri: self.activeURLLabel)
        if avPlayerView.playerLayer.isReadyForDisplay {
            hasSeenFirstPictureThisAttempt = true
        }
        let bytes = avTransferredBytes()
        let loaded = avLoadedSeconds()
        var progressed = false
        if let previous = lastAVBytesTransferred, bytes > previous { progressed = true }
        if let previous = lastAVLoadedSeconds, loaded > previous + 0.05 { progressed = true }
        lastAVBytesTransferred = bytes
        lastAVLoadedSeconds = loaded
        if progressed {
            noteAttemptProgress()
            vlcAttemptDidProgress = true
        }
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

    private func detectVLCStall(playbackTime: TimeInterval?, now: Date) {
        guard activeBackend == .vlc, let item = currentItem else { return }
        if handlePreStallReset(playbackTime: playbackTime, now: now) { return }
        if case .failed = status {
            clearVLCStallState()
            return
        }
        let isInitialBuffer = status == .buffering && didPlayCurrentAttempt && !hasCompletedInitialVLCBuffer
        guard status == .playing || (status == .buffering && (vlcStallActive || isInitialBuffer)) else { return }
        // Only treat playback as stalled when VLC is actually in its playing state.
        guard vlcPlayer.state == .playing, vlcPlayer.isPlaying, vlcPlayer.rate > 0 else {
            if (vlcStallActive || isInitialBuffer), status == .buffering,
               vlcPlayer.state != .paused, vlcPlayer.state != .stopped, vlcPlayer.state != .error {
                handleVLCStallTimers(item: item, now: now)
                return
            }
            lastVLCAdvanceDate = now
            return
        }
        if handleVLCMediaAdvance(playbackTime: playbackTime, now: now) { return }
        // Run picture/byte based stall detection once this attempt has shown either a clock,
        // pictures, or an active buffering stall. Live streams whose `time` stays 0 still
        // detect genuine freezes and still exit `.buffering` instead of getting stuck.
        guard hasObservedVLCTimeAdvance || hasObservedVLCVideoAdvance || vlcStallActive || isInitialBuffer else { return }
        // Ignore the final seconds of VOD while audio drains after the last picture.
        if !item.isLive, let playbackTime, playbackTime > 0, duration > 0, playbackTime >= duration - 2 {
            lastVLCAdvanceDate = now
            return
        }
        handleVLCStallTimers(item: item, now: now)
    }

    private func handlePreStallReset(playbackTime: TimeInterval?, now: Date) -> Bool {
        if status == .paused || status == .loading || status == .ended || status == .idle || now < seekGraceUntil {
            lastVLCPlaybackPosition = playbackTime
            lastVLCAdvanceDate = now
            if status == .paused { clearVLCStallState() }
            return true
        }
        if now < videoOutputRecoveryUntil {
            lastVLCAdvanceDate = now
            return true
        }
        return false
    }

    private func handleVLCMediaAdvance(playbackTime: TimeInterval?, now: Date) -> Bool {
        let displayedPictures = vlcPlayer.media?.statistics.displayedPictures
        var advanced = false
        if let displayedPictures, displayedPictures > 0 {
            hasSeenFirstPictureThisAttempt = true
        }
        if let previous = lastVLCDisplayedPictures,
           let displayedPictures,
           displayedPictures != previous {
            lastVLCAdvanceDate = now
            if let playbackTime, playbackTime > 0 { hasObservedVLCTimeAdvance = true }
            hasObservedVLCVideoAdvance = true
            advanced = true
        }
        if let displayedPictures { lastVLCDisplayedPictures = displayedPictures }

        if let playbackTime, playbackTime >= 0 {
            if let previous = lastVLCPlaybackPosition {
                if abs(playbackTime - previous) > 0.05 {
                    lastVLCPlaybackPosition = playbackTime
                    lastVLCAdvanceDate = now
                    if playbackTime > 0 { hasObservedVLCTimeAdvance = true }
                    advanced = true
                }
            } else {
                lastVLCPlaybackPosition = playbackTime
                lastVLCAdvanceDate = now
            }
        }
        guard advanced else { return false }
        noteAttemptProgress()
        if !hasCompletedInitialVLCBuffer, didPlayCurrentAttempt,
           let startedAt = currentAttemptPlayingStartedAt,
           now.timeIntervalSince(startedAt) >= 3.0 {
            hasCompletedInitialVLCBuffer = true
            if status == .buffering && !vlcStallActive {
                status = .playing
                PlaybackLog.shared.log("initial buffer complete reason=media advance")
            }
        }
        recoverVLCStallIfNeeded(reason: "media advanced")
        lastVLCPlaybackPosition = playbackTime
        return true
    }

    private func handleVLCStallTimers(item: PlayableItem, now: Date) {
        if status == .playing, now.timeIntervalSince(lastVLCAdvanceDate) >= 3.0 {
            let seconds = now.timeIntervalSince(lastVLCAdvanceDate)
            PlaybackLog.shared.log(
                "buffering start reason=no picture/clock advance seconds=\(String(format: "%.1f", seconds)) status=playing"
            )
            beginVLCStall(reason: "no picture/clock advance", secondsWithoutPictures: seconds)
            status = .buffering
            return
        }
        let isInitialBuffer = status == .buffering && didPlayCurrentAttempt && !hasCompletedInitialVLCBuffer
        if isInitialBuffer {
            let lastFlow = max(lastVLCAdvanceDate, lastVLCByteActivityDate)
            let noFlowSeconds = now.timeIntervalSince(lastFlow)
            let graceExpired = currentAttemptPlayingStartedAt.map { now.timeIntervalSince($0) >= 6.0 } ?? true
            guard graceExpired, noFlowSeconds >= 15.0 else { return }
            let stats = vlcPlayer.media?.statistics
            let pictures = stats?.displayedPictures ?? 0
            let bytes = (stats?.readBytes ?? 0) &+ (stats?.demuxReadBytes ?? 0)
            let picturesDelta = pictures >= (vlcStallBaselinePictures ?? 0) ? pictures - (vlcStallBaselinePictures ?? 0) : 0
            let bytesDelta = bytes >= (vlcStallBaselineBytes ?? 0) ? bytes - (vlcStallBaselineBytes ?? 0) : 0
            PlaybackLog.shared.log(
                "initial buffering escalation no pictures/bytes for \(String(format: "%.1f", noFlowSeconds))s "
                + "picturesDelta=\(picturesDelta) bytesDelta=\(bytesDelta)"
            )
            clearVLCStallState()
            if !attemptReconnect(for: item, reason: "Playback stalled — reconnecting…") {
                failPlayback(message: "Playback stalled.", item: item)
            }
            return
        }
        guard vlcStallActive else { return }
        let lastFlow = max(lastVLCAdvanceDate, lastVLCByteActivityDate)
        let noFlowSeconds = now.timeIntervalSince(lastFlow)
        guard noFlowSeconds >= 15.0 else { return }
        let stats = vlcPlayer.media?.statistics
        let pictures = stats?.displayedPictures ?? 0
        let bytes = (stats?.readBytes ?? 0) &+ (stats?.demuxReadBytes ?? 0)
        let picturesDelta = pictures >= (vlcStallBaselinePictures ?? 0) ? pictures - (vlcStallBaselinePictures ?? 0) : 0
        let bytesDelta = bytes >= (vlcStallBaselineBytes ?? 0) ? bytes - (vlcStallBaselineBytes ?? 0) : 0
        PlaybackLog.shared.log(
            "stall escalation no pictures/bytes for \(String(format: "%.1f", noFlowSeconds))s "
            + "picturesDelta=\(picturesDelta) bytesDelta=\(bytesDelta)"
        )
        clearVLCStallState()
        if !attemptReconnect(for: item, reason: "Playback stalled — reconnecting…") {
            failPlayback(message: "Playback stalled.", item: item)
        }
    }

    private func beginVLCStall(reason: String, secondsWithoutPictures: TimeInterval) {
        guard !vlcStallActive else { return }
        vlcStallActive = true
        vlcStallStartedDate = Date()
        vlcStallCount += 1
        let stats = vlcPlayer.media?.statistics
        vlcStallBaselinePictures = stats?.displayedPictures
        vlcStallBaselineBytes = (stats?.readBytes ?? 0) &+ (stats?.demuxReadBytes ?? 0)
        PlaybackLog.shared.log(
            "stall detected reason=\(reason) seconds=\(String(format: "%.1f", secondsWithoutPictures)) "
            + "picturesDelta=0 bytesDelta=\(lastVLCByteDelta)"
        )
    }

    private func recoverVLCStallIfNeeded(reason: String) {
        guard vlcStallActive else { return }
        logVLCStallRecovered(reason: reason)
        clearVLCStallState()
        if status == .buffering { status = .playing }
    }

    private func logVLCStallRecovered(reason: String) {
        let stats = vlcPlayer.media?.statistics
        let pictures = stats?.displayedPictures ?? 0
        let bytes = (stats?.readBytes ?? 0) &+ (stats?.demuxReadBytes ?? 0)
        let picturesDelta = pictures >= (vlcStallBaselinePictures ?? 0) ? pictures - (vlcStallBaselinePictures ?? 0) : 0
        let bytesDelta = bytes >= (vlcStallBaselineBytes ?? 0) ? bytes - (vlcStallBaselineBytes ?? 0) : 0
        let seconds = vlcStallStartedDate.map { Date().timeIntervalSince($0) } ?? 0
        PlaybackLog.shared.log(
            "stall recovered reason=\(reason) seconds=\(String(format: "%.1f", seconds)) "
            + "picturesDelta=\(picturesDelta) bytesDelta=\(bytesDelta)"
        )
    }

    private func clearVLCStallState() {
        vlcStallActive = false
        vlcStallStartedDate = nil
        vlcStallBaselinePictures = nil
        vlcStallBaselineBytes = nil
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

    private static func vlcStateName(_ state: VLCMediaPlayerState) -> String {
        switch state {
        case .nothingSpecial: return "nothingSpecial"
        case .opening: return "opening"
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case .stopping: return "stopping"
        case .error: return "error"
        @unknown default: return "unknown"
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
        if available {
            handleNetworkPathSatisfied()
            return
        }
        guard !networkLostConfirmed else { return }
        guard networkPathSatisfied || networkLossTask == nil else { return }
        networkPathSatisfied = false
        isNetworkAvailable = true
        PlaybackLog.shared.log("network path unsatisfied — waiting 2s before treating as lost")
        networkLossTask?.cancel()
        networkLossTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, !self.networkPathSatisfied else { return }
            self.networkLossTask = nil
            self.networkLostConfirmed = true
            self.isNetworkAvailable = false
            PlaybackLog.shared.log("network lost confirmed after 2s")
            self.enterWaitingForNetwork()
        }
    }

    private func handleNetworkPathSatisfied() {
        networkLossTask?.cancel()
        networkLossTask = nil
        networkPathSatisfied = true
        isNetworkAvailable = true
        guard networkLostConfirmed else { return }
        networkLostConfirmed = false
        PlaybackLog.shared.log("network restored")
        handleNetworkRestored()
    }

    private func enterWaitingForNetwork() {
        guard let currentItem, !currentItem.streamURL.isFileURL else { return }
        switch status {
        case .idle, .failed, .ended, .paused:
            return
        default:
            break
        }
        cancelStartupBudget()
        isWaitingForNetwork = true
        if !currentItem.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        }
        reconnectTask?.cancel()
        watchdogTask?.cancel()
        connectionStartTask?.cancel()
        connectionStartTask = nil
        connectionStatusTask?.cancel()
        connectionStatusTask = nil
        isAttemptScheduled = false
        avStallTask?.cancel()
        isAdvancingFallback = false
        // Pause the draining engine so it cannot report `.playing` while we wait.
        if activeBackend == .vlc {
            vlcPlayer.pause()
        } else {
            player.pause()
        }
        status = .buffering
        statusMessage = "Waiting for network…"
        PlaybackLog.shared.log(
            "network interruption: waiting item=\(currentItem.kind.rawValue) status=\(status.logName) "
            + "url=\(Self.redactedURLString(currentItem.streamURL))"
        )
    }

    private func handleNetworkRestored() {
        guard isWaitingForNetwork, let item = currentItem else { return }
        isWaitingForNetwork = false
        guard !item.streamURL.isFileURL else { return }
        isReconnecting = false
        reconnectAttempt = 0
        statusMessage = nil
        if !item.isLive {
            currentResumeSeconds = currentResumeSeconds ?? (currentTime > 5 ? currentTime : nil)
        }
        PlaybackLog.shared.log("network restored: resuming item=\(item.kind.rawValue)")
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
        wasLivePlayingBeforeSleep = item.isLive && status.isActivePlayback
        PlaybackLog.shared.log(
            "sleep: willSleep kind=\(item.kind.rawValue) status=\(status.logName) wasActive=\(wasLivePlayingBeforeSleep)"
        )
        if status.isActivePlayback {
            pause()
        }
    }

    private func handleSystemDidWake() {
        let shouldCheckLive = wasLivePlayingBeforeSleep
        wasLivePlayingBeforeSleep = false
        guard shouldCheckLive, let item = currentItem, item.isLive else {
            if currentItem != nil { PlaybackLog.shared.log("wake: no live reload needed") }
            return
        }
        if isWaitingForNetwork {
            PlaybackLog.shared.log("wake: waiting for network — deferring reload to network restore")
            return
        }
        // A live TCP socket does not survive macOS sleep; always fetch a fresh live edge.
        PlaybackLog.shared.log(
            "wake: item=live status=\(status.logName) backend=\(activeBackend.rawValue) needsReload=true"
        )
        reload()
    }
}
