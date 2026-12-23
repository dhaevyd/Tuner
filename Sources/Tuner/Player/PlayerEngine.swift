import AVFoundation
import CoreMedia
import Foundation
import Observation
import TunerCore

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
}

struct MediaTrackOption: Identifiable, Hashable {
    let id: String
    let displayName: String
    let option: AVMediaSelectionOption?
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

@Observable
@MainActor
final class PlayerEngine {
    let player = AVPlayer()

    var currentItem: PlayableItem?
    var status: PlaybackStatus = .idle
    var isMuted: Bool = false {
        didSet { player.isMuted = isMuted }
    }
    var volume: Float = 1.0 {
        didSet {
            let clamped = max(0, min(1, volume))
            if clamped != volume { volume = clamped }
            player.volume = clamped
            if clamped > 0 && isMuted {
                isMuted = false
            }
        }
    }
    var aspectRatio: AspectRatioMode = .fit
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var isSeekable: Bool = false

    var audioTracks: [MediaTrackOption] = []
    var subtitleTracks: [MediaTrackOption] = []
    var selectedAudioTrackID: String?
    var selectedSubtitleTrackID: String?
    var diagnostics = StreamDiagnostics()
    var showExternalFallbackSuggestion = false

    var onProgressUpdate: ((PlayableItem, TimeInterval, TimeInterval) -> Void)?
    var onPlaybackEnded: ((PlayableItem) -> Void)?

    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    private nonisolated(unsafe) var periodicTimeObserver: Any?
    private nonisolated(unsafe) var diagnosticsTask: Task<Void, Never>?
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private var lastReportedSaveTime: Date = .distantPast
    private var retryCount = 0
    private let maxRetries = 2

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        observePlayerState()
        startPeriodicTimeObserver()
    }

    deinit {
        diagnosticsTask?.cancel()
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

    func play(item: PlayableItem, resumeAt seconds: TimeInterval? = nil) {
        retryCount = 0
        startPlayback(item: item, resumeAt: seconds)
    }

    func reload() {
        guard let item = currentItem else { return }
        retryCount = 0
        startPlayback(item: item, resumeAt: item.isLive ? nil : currentTime)
    }

    func stop() {
        reportProgressIfNeeded(force: true)
        cleanupItemObservers()
        diagnosticsTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentItem = nil
        status = .idle
        currentTime = 0
        duration = 0
        isSeekable = false
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = nil
        selectedSubtitleTrackID = nil
        diagnostics = StreamDiagnostics()
        showExternalFallbackSuggestion = false
    }

    func togglePlayPause() {
        guard currentItem != nil else { return }
        if player.rate > 0 {
            player.pause()
            status = .paused
        } else {
            player.play()
            status = .playing
        }
    }

    func toggleMute() {
        isMuted.toggle()
    }

    func seek(to seconds: TimeInterval) {
        guard isSeekable else { return }
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
    }

    func skip(by delta: TimeInterval) {
        guard isSeekable else { return }
        seek(to: currentTime + delta)
    }

    func cycleAspectRatio() {
        let all = AspectRatioMode.allCases
        if let idx = all.firstIndex(of: aspectRatio) {
            aspectRatio = all[(idx + 1) % all.count]
        }
    }

    func selectAudioTrack(_ track: MediaTrackOption) {
        guard let item = player.currentItem, let group = audibleGroup else { return }
        item.select(track.option, in: group)
        selectedAudioTrackID = track.id
    }

    func selectSubtitleTrack(_ track: MediaTrackOption) {
        guard let item = player.currentItem, let group = legibleGroup else { return }
        item.select(track.option, in: group)
        selectedSubtitleTrackID = track.id
    }

    // MARK: - Private

    private func startPlayback(item: PlayableItem, resumeAt seconds: TimeInterval?) {
        reportProgressIfNeeded(force: true)
        cleanupItemObservers()

        currentItem = item
        status = .loading
        currentTime = 0
        duration = 0
        isSeekable = false
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = nil
        selectedSubtitleTrackID = nil
        diagnostics = StreamDiagnostics(uri: item.streamURL.absoluteString)
        showExternalFallbackSuggestion = item.isLikelyUnsupportedByAVPlayer

        var options: [String: Any] = [:]
        if !item.httpHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = item.httpHeaders
        }

        let asset = AVURLAsset(url: item.streamURL, options: options)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = item.isLive ? 4 : 10

        statusObservation = playerItem.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let itemStatus = observed.status
            let errorMessage = observed.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleItemStatus(itemStatus, errorMessage: errorMessage, resumeAt: seconds, item: item)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let finished = self.currentItem else { return }
                if finished.isLive {
                    self.attemptRetryOrFail(message: "Live stream ended unexpectedly.")
                } else {
                    self.status = .paused
                    self.onPlaybackEnded?(finished)
                }
            }
        }

        player.replaceCurrentItem(with: playerItem)
        player.play()
        startDiagnosticsLoop()
    }

    private func handleItemStatus(
        _ itemStatus: AVPlayerItem.Status,
        errorMessage: String?,
        resumeAt: TimeInterval?,
        item: PlayableItem
    ) {
        switch itemStatus {
        case .readyToPlay:
            if let playerItem = player.currentItem {
                let dur = playerItem.duration.seconds
                if dur.isFinite && dur > 0 {
                    duration = dur
                    isSeekable = !item.isLive
                } else {
                    duration = 0
                    isSeekable = false
                }
                if let resumeAt, resumeAt > 5, isSeekable {
                    seek(to: resumeAt)
                }
                Task { [weak self] in
                    await self?.loadMediaTracks(for: playerItem)
                }
            }
            if player.rate > 0 {
                status = .playing
            }

        case .failed:
            let msg = errorMessage ?? "Unable to play this stream with AVPlayer."
            attemptRetryOrFail(message: msg)

        case .unknown:
            status = .loading

        @unknown default:
            break
        }
    }

    private func attemptRetryOrFail(message: String) {
        guard let item = currentItem else {
            status = .failed(message)
            return
        }
        if item.isLive && retryCount < maxRetries && !item.isLikelyUnsupportedByAVPlayer {
            retryCount += 1
            status = .buffering
            let delaySeconds = UInt64(retryCount) * 1_500_000_000
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delaySeconds)
                guard let self, self.currentItem?.id == item.id else { return }
                self.startPlayback(item: item, resumeAt: nil)
            }
        } else {
            showExternalFallbackSuggestion = true
            status = .failed(message)
        }
    }

    private func loadMediaTracks(for playerItem: AVPlayerItem) async {
        let asset = playerItem.asset

        if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
            audibleGroup = group
            let current = playerItem.currentMediaSelection.selectedMediaOption(in: group)
            audioTracks = group.options.enumerated().map { idx, opt in
                MediaTrackOption(id: "aud-\(idx)-\(opt.displayName)", displayName: opt.displayName, option: opt)
            }
            selectedAudioTrackID = audioTracks.first(where: { $0.option == current })?.id ?? audioTracks.first?.id
        } else {
            audibleGroup = nil
            audioTracks = []
        }

        if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
            legibleGroup = group
            let current = playerItem.currentMediaSelection.selectedMediaOption(in: group)
            var options: [MediaTrackOption] = [
                MediaTrackOption(id: "sub-off", displayName: "Off", option: nil)
            ]
            options.append(contentsOf: group.options.enumerated().map { idx, opt in
                MediaTrackOption(id: "sub-\(idx)-\(opt.displayName)", displayName: opt.displayName, option: opt)
            })
            subtitleTracks = options
            selectedSubtitleTrackID = current.flatMap { sel in
                options.first(where: { $0.option == sel })?.id
            } ?? "sub-off"
        } else {
            legibleGroup = nil
            subtitleTracks = []
        }
    }

    private func observePlayerState() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] avPlayer, _ in
            let control = avPlayer.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.currentItem != nil else { return }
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
                guard let self, let playerItem = self.player.currentItem else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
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
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled, let item = self.player.currentItem else { continue }
                var snap = StreamDiagnostics(uri: (item.asset as? AVURLAsset)?.url.absoluteString ?? "")
                let size = item.presentationSize
                if size.width > 0 && size.height > 0 {
                    snap.resolution = "\(Int(size.width)) × \(Int(size.height))"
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

    private func reportProgressIfNeeded(force: Bool) {
        guard let item = currentItem, !item.isLive else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastReportedSaveTime) >= 5 else { return }
        lastReportedSaveTime = now
        onProgressUpdate?(item, currentTime, duration)
    }

    private func cleanupItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
