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
    var lastErrorDetail: String?
    var activeUserAgentLabel: String = "Native AVPlayer"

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
    private var uaCandidates: [String?] = [nil]
    private var uaAttemptIndex = 0
    private var probeTask: Task<Void, Never>?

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
        uaCandidates = buildUserAgentCandidates(for: item)
        uaAttemptIndex = 0
        startPlayback(item: item, resumeAt: seconds)
    }

    func reload() {
        guard let item = currentItem else { return }
        retryCount = 0
        uaCandidates = buildUserAgentCandidates(for: item)
        uaAttemptIndex = 0
        startPlayback(item: item, resumeAt: item.isLive ? nil : currentTime)
    }

    func stop() {
        reportProgressIfNeeded(force: true)
        cleanupItemObservers()
        diagnosticsTask?.cancel()
        probeTask?.cancel()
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
        lastErrorDetail = nil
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
        probeTask?.cancel()

        // Release the previous stream immediately so single-connection Xtream panels don't return 403.
        player.pause()
        player.replaceCurrentItem(with: nil)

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
        lastErrorDetail = nil

        let chosenUA = uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil
        activeUserAgentLabel = chosenUA ?? "Native AVPlayer"

        var options: [String: Any] = [:]
        var headers = item.httpHeaders
        headers.removeValue(forKey: "User-Agent")
        if let chosenUA, !chosenUA.isEmpty {
            headers["User-Agent"] = chosenUA
        }
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }

        let asset = AVURLAsset(url: item.streamURL, options: options)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = item.isLive ? 4 : 10

        statusObservation = playerItem.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            let itemStatus = observed.status
            let error = observed.error as NSError?
            let logComment = observed.errorLog()?.events.last?.errorComment
            let logStatus = observed.errorLog()?.events.last?.errorStatusCode
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleItemStatus(
                    itemStatus,
                    error: error,
                    logStatus: logStatus,
                    logComment: logComment,
                    resumeAt: seconds,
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
                guard let self, let finished = self.currentItem else { return }
                if finished.isLive {
                    self.attemptRetryOrFail(message: "Live stream ended unexpectedly.", isPermissionError: false, resumeAt: nil)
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
        error: NSError?,
        logStatus: Int?,
        logComment: String?,
        resumeAt: TimeInterval?,
        item: PlayableItem
    ) {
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
            let msg = error?.localizedDescription ?? "Unable to play this stream with AVPlayer."
            let underlying = error?.userInfo[NSUnderlyingErrorKey] as? NSError
            let isPerm = (error?.code == NSURLErrorNoPermissionsToReadFile)
                || (underlying?.code == NSURLErrorNoPermissionsToReadFile)
                || (logStatus == 403 || logStatus == 401)
                || msg.lowercased().contains("permission")
            if let logStatus, logStatus != 0 {
                lastErrorDetail = "HTTP \(logStatus)\(logComment.map { " · \($0)" } ?? "") (UA: \(activeUserAgentLabel))"
            } else if let err = error {
                lastErrorDetail = "\(err.domain) (\(err.code)) · UA: \(activeUserAgentLabel)"
            }
            attemptRetryOrFail(message: msg, isPermissionError: isPerm, resumeAt: resumeAt)

        case .unknown:
            status = .loading

        @unknown default:
            break
        }
    }

    private func attemptRetryOrFail(message: String, isPermissionError: Bool, resumeAt: TimeInterval?) {
        guard let item = currentItem else {
            status = .failed(message)
            return
        }

        // On 403 / permission errors, automatically cycle through common IPTV User-Agents before giving up.
        if isPermissionError && uaAttemptIndex + 1 < uaCandidates.count {
            uaAttemptIndex += 1
            let nextUA = uaCandidates[uaAttemptIndex] ?? "Native AVPlayer"
            status = .buffering
            lastErrorDetail = "Permission denied with \(activeUserAgentLabel) — trying \(nextUA)…"
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let self, self.currentItem?.id == item.id else { return }
                self.startPlayback(item: item, resumeAt: resumeAt)
            }
            return
        }

        if item.isLive && !isPermissionError && retryCount < maxRetries && !item.isLikelyUnsupportedByAVPlayer {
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
            runFailureProbe(for: item, userAgent: uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil)
        }
    }

    private func buildUserAgentCandidates(for item: PlayableItem) -> [String?] {
        var result: [String?] = []
        let cleanedItemUA = item.userAgent?.nilIfBlank
        if let ua = cleanedItemUA, ua != "Tuner/1.0 (macOS)" {
            result.append(ua)
        }
        let defaults: [String?] = [
            nil,
            "IPTVSmartersPro",
            "VLC/3.0.21 LibVLC/3.0.21",
            "okhttp/4.9.3"
        ]
        for candidate in defaults {
            if !result.contains(where: { $0 == candidate }) {
                result.append(candidate)
            }
        }
        return result
    }

    private func runFailureProbe(for item: PlayableItem, userAgent: String?) {
        probeTask?.cancel()
        let url = item.streamURL
        let uaLabel = userAgent ?? "Native AVPlayer"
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
            let hint: String
            switch http.statusCode {
            case 401:
                hint = " — Credentials rejected."
            case 403:
                hint = " — Server denied access (IP/geo lock, blocked User-Agent, HLS disabled, or active connection limit)."
            case 404:
                hint = " — Stream endpoint not found (try .ts format)."
            case 458:
                hint = " — Provider reports max connections reached."
            case 502, 503, 504:
                hint = " — Provider upstream offline."
            case 520...526:
                hint = " — Cloudflare/origin error."
            default:
                hint = ""
            }
            return "HTTP \(http.statusCode)\(server)\(contentType) · UA: \(uaLabel)\(hint)"
        } catch {
            return nil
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
