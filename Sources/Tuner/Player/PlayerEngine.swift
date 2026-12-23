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

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        onStateChanged?(newState)
    }

    func mediaPlayerBufferingChanged(_ progress: Float) {
        onBufferingChanged?(progress)
    }
}

@Observable
@MainActor
final class PlayerEngine {
    let player = AVPlayer()
    let vlcPlayer: VLCMediaPlayer

    var preferredBackend: PlaybackBackend = .vlc
    var activeBackend: PlaybackBackend = .vlc
    var currentItem: PlayableItem?
    var status: PlaybackStatus = .idle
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

    private let vlcDelegateBridge = VLCDelegateBridge()
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    private nonisolated(unsafe) var periodicTimeObserver: Any?
    private nonisolated(unsafe) var diagnosticsTask: Task<Void, Never>?
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private var lastReportedSaveTime: Date = .distantPast
    private var urlCandidates: [URL] = []
    private var urlAttemptIndex = 0
    private var uaCandidates: [String?] = [nil]
    private var uaAttemptIndex = 0
    private var isAdvancingFallback = false
    private var probeTask: Task<Void, Never>?
    private var currentResumeSeconds: TimeInterval?
    private var vlcDidPlayCurrentAttempt = false

    init() {
        self.vlcPlayer = VLCMediaPlayer(options: [
            "--no-video-title-show",
            "--network-caching=1500",
            "--live-caching=1500",
            "--clock-jitter=0"
        ])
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

        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        observeAVPlayerState()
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

    func play(item: PlayableItem, backend: PlaybackBackend? = nil, resumeAt seconds: TimeInterval? = nil) {
        if let backend {
            preferredBackend = backend
        }
        activeBackend = preferredBackend
        urlCandidates = Self.expandedURLCandidates(for: item)
        urlAttemptIndex = 0
        uaCandidates = buildUserAgentCandidates(for: item, backend: activeBackend)
        uaAttemptIndex = 0
        currentResumeSeconds = seconds
        startCurrentAttempt(item: item)
    }

    func reload(withBackend override: PlaybackBackend? = nil) {
        guard let item = currentItem else { return }
        if let override {
            activeBackend = override
        } else {
            activeBackend = preferredBackend
        }
        urlCandidates = Self.expandedURLCandidates(for: item)
        urlAttemptIndex = 0
        uaCandidates = buildUserAgentCandidates(for: item, backend: activeBackend)
        uaAttemptIndex = 0
        currentResumeSeconds = item.isLive ? nil : currentTime
        startCurrentAttempt(item: item)
    }

    func stop() {
        reportProgressIfNeeded(force: true)
        stopBothEngines()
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
        activeURLLabel = "—"
    }

    func togglePlayPause() {
        guard currentItem != nil else { return }
        if activeBackend == .vlc {
            if vlcPlayer.isPlaying {
                vlcPlayer.pause()
                status = .paused
            } else {
                vlcPlayer.play()
                status = .playing
            }
        } else {
            if player.rate > 0 {
                player.pause()
                status = .paused
            } else {
                player.play()
                status = .playing
            }
        }
    }

    func toggleMute() {
        isMuted.toggle()
    }

    func seek(to seconds: TimeInterval) {
        guard isSeekable else { return }
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        if activeBackend == .vlc {
            vlcPlayer.time = VLCTime(int: Int32(clamped * 1000))
        } else {
            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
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
        diagnosticsTask?.cancel()
        isAdvancingFallback = false

        player.pause()
        player.replaceCurrentItem(with: nil)

        if vlcPlayer.isPlaying || vlcPlayer.state != .stopped {
            vlcPlayer.stop()
        }
        vlcPlayer.media = nil
    }

    private func startCurrentAttempt(item: PlayableItem) {
        reportProgressIfNeeded(force: true)
        stopBothEngines()

        guard !urlCandidates.isEmpty else {
            status = .failed("No valid stream URL available.")
            return
        }

        let targetURL = urlCandidates[min(urlAttemptIndex, urlCandidates.count - 1)]
        let chosenUA = uaAttemptIndex < uaCandidates.count ? uaCandidates[uaAttemptIndex] : nil

        currentItem = item
        status = .loading
        currentTime = 0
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
        vlcDidPlayCurrentAttempt = false

        if activeBackend == .vlc {
            startVLCPlayback(item: item, url: targetURL, userAgent: chosenUA)
        } else {
            startAVPlayback(item: item, url: targetURL, userAgent: chosenUA)
        }
        startDiagnosticsLoop()
    }

    // MARK: - VLCKit Playback

    private func startVLCPlayback(item: PlayableItem, url: URL, userAgent: String?) {
        guard let media = VLCMedia(url: url) else {
            handleAttemptFailure(message: "VLCKit could not create media for URL.", allowFallback: true)
            return
        }
        media.addOption(":network-caching=\(item.isLive ? 1500 : 2500)")
        media.addOption(":live-caching=1500")
        media.addOption(":http-reconnect")
        media.addOption(":http-forward-cookies")
        if let userAgent, !userAgent.isEmpty {
            media.addOption(":http-user-agent=\(userAgent)")
        }
        vlcPlayer.media = media
        vlcPlayer.audio?.isMuted = isMuted
        vlcPlayer.audio?.volume = Int32(volume * 100)
        vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
        vlcPlayer.play()
    }

    private func handleVLCStateChange(_ newState: VLCMediaPlayerState) {
        guard activeBackend == .vlc, let item = currentItem else { return }
        switch newState {
        case .opening:
            status = .loading
        case .playing:
            vlcDidPlayCurrentAttempt = true
            lastErrorDetail = nil
            status = .playing
            isSeekable = !item.isLive && vlcPlayer.isSeekable
            if let resume = currentResumeSeconds, resume > 5, isSeekable {
                currentResumeSeconds = nil
                vlcPlayer.time = VLCTime(int: Int32(resume * 1000))
            }
            refreshVLCTracks()
        case .paused:
            status = .paused
        case .error:
            handleAttemptFailure(message: "VLCKit could not play this stream.", allowFallback: true)
        case .stopped:
            if !vlcDidPlayCurrentAttempt && !isAdvancingFallback {
                if case .loading = status {
                    handleAttemptFailure(message: "Stream closed before playback started.", allowFallback: true)
                } else if case .buffering = status {
                    handleAttemptFailure(message: "Stream closed before playback started.", allowFallback: true)
                }
            }
        case .stopping, .nothingSpecial:
            break
        @unknown default:
            break
        }
    }

    private func refreshVLCTracks() {
        let aud = vlcPlayer.audioTracks
        audioTracks = aud.enumerated().map { idx, t in
            MediaTrackOption(id: "vlc-aud-\(t.trackId)", displayName: t.trackName, avOption: nil, vlcTrackIndex: idx)
        }
        selectedAudioTrackID = aud.first(where: { $0.isSelected }).map { "vlc-aud-\($0.trackId)" }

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
        playerItem.preferredForwardBufferDuration = item.isLive ? 4 : 10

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
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { continue }

                if self.activeBackend == .vlc {
                    if let ms = self.vlcPlayer.time.value?.doubleValue, ms >= 0 {
                        self.currentTime = ms / 1000
                    }
                    if let lenMs = self.vlcPlayer.media?.length.value?.doubleValue, lenMs > 0 {
                        self.duration = lenMs / 1000
                        if let item = self.currentItem, !item.isLive {
                            self.isSeekable = self.vlcPlayer.isSeekable
                        }
                    }
                    var snap = StreamDiagnostics(uri: self.activeURLLabel)
                    let size = self.vlcPlayer.videoSize
                    if size.width > 0 && size.height > 0 {
                        snap.resolution = "\(Int(size.width)) × \(Int(size.height))"
                    }
                    self.diagnostics = snap
                    self.reportProgressIfNeeded(force: false)
                } else if let item = self.player.currentItem {
                    var snap = StreamDiagnostics(uri: self.activeURLLabel)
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
    }

    private func reportProgressIfNeeded(force: Bool) {
        guard let item = currentItem, !item.isLive else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastReportedSaveTime) >= 5 else { return }
        lastReportedSaveTime = now
        onProgressUpdate?(item, currentTime, duration)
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
