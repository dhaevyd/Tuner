import AVFoundation
import CoreMedia
import Foundation
import Observation
import VLCKit

struct RecordingExportResult: Sendable {
    let outputURL: URL
    let hasVideo: Bool
    let hasAudio: Bool
    let duration: TimeInterval
    let audioNote: String?
}

enum RecordingExportError: LocalizedError {
    case inputMissing(String)
    case inputEmpty(String)
    case stillBeingWritten(String)
    case mediaCreationFailed(String)
    case exportFailed(String)
    case timedOut
    case outputMissing(String)
    case validationFailed(String)
    case destinationFailed(String)

    var errorDescription: String? {
        switch self {
        case .inputMissing(let name):
            return "Input file not found: \(name)"
        case .inputEmpty(let name):
            return "Input file is empty: \(name)"
        case .stillBeingWritten(let name):
            return "Recording is still being written: \(name)"
        case .mediaCreationFailed(let name):
            return "VLCKit could not open \(name)"
        case .exportFailed(let reason):
            return "Export failed: \(reason)"
        case .timedOut:
            return "Export made no progress for 60 seconds"
        case .outputMissing(let name):
            return "Exporter produced no output file: \(name)"
        case .validationFailed(let reason):
            return "Validation failed: \(reason)"
        case .destinationFailed(let name):
            return "Could not move MP4 into place: \(name)"
        }
    }
}

/// Collects VLCKit state callbacks off the polling path. Callbacks can arrive
/// from libvlc's threads, so reads and writes are guarded by a lock.
private final class RecordingExportStateBridge: NSObject, VLCMediaPlayerDelegate {
    private let lock = NSLock()
    private var observedStates: [VLCMediaPlayerState] = []

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        lock.lock()
        observedStates.append(newState)
        lock.unlock()
    }

    func saw(_ states: [VLCMediaPlayerState]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return observedStates.contains { current in states.contains { $0 == current } }
    }

    func latestState() -> VLCMediaPlayerState? {
        lock.lock()
        defer { lock.unlock() }
        return observedStates.last
    }
}

@MainActor
enum MP4Exporter {
    static let audioCompatibilityNote =
        "Audio is MP2/AC-3: plays in VLC and IINA, may be silent in QuickTime."

    private static let unsafeSoutCharacters = CharacterSet(charactersIn: ",{}\"'\\ \t\r\n")
    private static let progressTimeout: TimeInterval = 60

    private struct RemuxInfo {
        var sourceAudioCodecs: [String]
        var sourceHadAudioTracks: Bool
    }

    private struct PollTracker {
        var hasPlayed = false
        var lastPosition = 0.0
        var lastTime: Int32 = -1
        var lastFileSize: Int64 = -1
        var lastReportedProgress = -1.0
        var lastActivityDate = Date()
        var lastState: VLCMediaPlayerState?
        var lastBridgeState: VLCMediaPlayerState?

        mutating func recordActivity(
            state: VLCMediaPlayerState,
            bridgeState: VLCMediaPlayerState?,
            position: Double,
            time: Int32,
            fileSize: Int64,
            bridgeSawPlayback: Bool
        ) -> Double? {
            if state != lastState || bridgeState != lastBridgeState {
                lastState = state
                lastBridgeState = bridgeState
                lastActivityDate = Date()
            }
            if bridgeSawPlayback || position > 0 || time > 0 {
                hasPlayed = true
            }
            if abs(position - lastPosition) >= 0.001 || time != lastTime || fileSize != lastFileSize {
                lastActivityDate = Date()
                lastPosition = position
                lastTime = time
                lastFileSize = fileSize
            }
            guard abs(position - lastReportedProgress) >= 0.005 else { return nil }
            lastReportedProgress = position
            return position
        }
    }

    static func export(
        sourceURL: URL,
        destinationURL: URL,
        expectedSourceDuration: TimeInterval?,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> RecordingExportResult {
        let fm = FileManager.default
        let sourceName = sourceURL.lastPathComponent
        let destinationName = destinationURL.lastPathComponent

        try await verifySourceFile(sourceURL)

        let stagingURL = stagingURL(for: destinationURL)
        try? fm.removeItem(at: stagingURL)

        let remuxInfo: RemuxInfo
        do {
            remuxInfo = try await remux(
                sourceURL: sourceURL,
                stagingURL: stagingURL,
                sourceName: sourceName,
                progress: progress
            )
            try await waitForFileToSettle(at: stagingURL)
            try await releaseDelay()
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw error
        }

        guard fm.fileExists(atPath: stagingURL.path), fileSizeAt(stagingURL) > 0 else {
            try? fm.removeItem(at: stagingURL)
            throw RecordingExportError.outputMissing(destinationName)
        }

        let validation: RecordingExportValidationOutcome
        do {
            validation = try await RecordingMP4Validator.validate(
                outputURL: stagingURL,
                displayName: destinationName,
                expectedSourceDuration: expectedSourceDuration,
                sourceAudioCodecs: remuxInfo.sourceAudioCodecs,
                sourceHadAudioTracks: remuxInfo.sourceHadAudioTracks
            )
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw error
        }

        if Task.isCancelled {
            try? fm.removeItem(at: stagingURL)
            throw CancellationError()
        }

        try moveIntoPlace(from: stagingURL, to: destinationURL)
        logValidation(
            destinationName: destinationName,
            validation: validation,
            sourceAudioCodecs: remuxInfo.sourceAudioCodecs
        )

        return RecordingExportResult(
            outputURL: destinationURL,
            hasVideo: validation.hasVideo,
            hasAudio: validation.hasAudio,
            duration: validation.duration,
            audioNote: validation.audioNote
        )
    }

    static func shortReason(for error: Error) -> String {
        if let exportError = error as? RecordingExportError {
            return exportError.errorDescription ?? "Export failed"
        }
        if error is CancellationError {
            return "Cancelled"
        }
        return error.localizedDescription
    }

    // MARK: - Source Check

    private static func verifySourceFile(_ sourceURL: URL) async throws {
        let fm = FileManager.default
        let name = sourceURL.lastPathComponent
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw RecordingExportError.inputMissing(name)
        }
        let first = try? fm.attributesOfItem(atPath: sourceURL.path)
        let firstSize = (first?[.size] as? NSNumber)?.int64Value ?? 0
        guard firstSize > 0 else {
            throw RecordingExportError.inputEmpty(name)
        }
        let firstMtime = first?[.modificationDate] as? Date

        // A live recording grows while VLC writes it. A finished recording has
        // a stable size and modification date, so reject a changing file.
        try await Task.sleep(nanoseconds: 350_000_000)
        if Task.isCancelled { throw CancellationError() }
        let second = try? fm.attributesOfItem(atPath: sourceURL.path)
        let secondSize = (second?[.size] as? NSNumber)?.int64Value ?? 0
        let secondMtime = second?[.modificationDate] as? Date
        if secondSize != firstSize || secondMtime != firstMtime {
            throw RecordingExportError.stillBeingWritten(name)
        }
    }

    // MARK: - VLC Remux

    private static func remux(
        sourceURL: URL,
        stagingURL: URL,
        sourceName: String,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> RemuxInfo {
        guard let media = VLCMedia(url: sourceURL) else {
            throw RecordingExportError.mediaCreationFailed(sourceName)
        }
        media.addOption(":sout=#std{access=file,mux=mp4,dst=\(stagingURL.path)}")
        media.addOption(":sout-all")
        media.addOption(":no-sout-display")
        media.addOption(":no-video-title-show")

        let player = VLCMediaPlayer(options: [
            "--no-video-title-show",
            "--no-sout-display"
        ])
        let bridge = RecordingExportStateBridge()
        player.delegate = bridge
        player.media = media
        player.play()
        defer {
            player.stop()
            player.delegate = nil
            player.media = nil
        }

        var info = try await poll(
            player: player,
            bridge: bridge,
            sourceName: sourceName,
            stagingURL: stagingURL,
            progress: progress
        )
        if info.sourceAudioCodecs.isEmpty || !info.sourceHadAudioTracks {
            let mediaAudioTracks = media.audioTracks
            if !mediaAudioTracks.isEmpty {
                info = RemuxInfo(
                    sourceAudioCodecs: mediaAudioTracks.map { track in
                        let name = track.codecName()
                        return name.isEmpty ? Self.fourCCLabel(track.codec) : name
                    },
                    sourceHadAudioTracks: true
                )
            }
        }
        return info
    }

    private static func fourCCLabel(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8(code & 0xff),
            UInt8((code >> 8) & 0xff),
            UInt8((code >> 16) & 0xff),
            UInt8((code >> 24) & 0xff)
        ]
        let label = String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return label.isEmpty ? "codec=\(code)" : label
    }

    private static func poll(
        player: VLCMediaPlayer,
        bridge: RecordingExportStateBridge,
        sourceName: String,
        stagingURL: URL,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> RemuxInfo {
        var tracker = PollTracker()
        var sourceAudioCodecs: [String] = []
        var sourceHadAudioTracks = false

        while true {
            if Task.isCancelled { throw CancellationError() }

            let state = player.state
            if state == .error {
                throw RecordingExportError.exportFailed("VLC reported an error while exporting \(sourceName)")
            }
            if !sourceHadAudioTracks {
                let tracks = player.audioTracks
                if !tracks.isEmpty {
                    sourceHadAudioTracks = true
                    sourceAudioCodecs = tracks.map { track in
                        let name = track.codecName()
                        return name.isEmpty ? "codec=\(track.codec)" : name
                    }
                }
            }

            let rawPosition = player.position
            let position = rawPosition.isFinite ? min(1.0, max(0.0, rawPosition)) : 0.0
            let reported = tracker.recordActivity(
                state: state,
                bridgeState: bridge.latestState(),
                position: position,
                time: player.time.intValue,
                fileSize: fileSizeAt(stagingURL),
                bridgeSawPlayback: bridge.saw([.playing, .paused, .stopping])
            )
            if let reported {
                progress(reported)
            }

            if state == .stopped {
                if tracker.hasPlayed { break }
                let finishedEarly = try await shouldFinishStoppedEarly(
                    player: player,
                    bridge: bridge,
                    stagingURL: stagingURL,
                    sourceName: sourceName
                )
                if finishedEarly { break }
                continue
            }

            if Date().timeIntervalSince(tracker.lastActivityDate) > progressTimeout {
                throw RecordingExportError.timedOut
            }

            try await Task.sleep(nanoseconds: 100_000_000)
        }

        progress(1.0)
        return RemuxInfo(
            sourceAudioCodecs: sourceAudioCodecs,
            sourceHadAudioTracks: sourceHadAudioTracks
        )
    }

    private static func shouldFinishStoppedEarly(
        player: VLCMediaPlayer,
        bridge: RecordingExportStateBridge,
        stagingURL: URL,
        sourceName: String
    ) async throws -> Bool {
        // Before play() really starts, VLCKit can briefly report .stopped until
        // the input moves to .opening. Only a stop after .opening is an early end.
        guard bridge.saw([.opening]) else { return false }
        try await Task.sleep(nanoseconds: 300_000_000)
        if Task.isCancelled { throw CancellationError() }
        guard player.state == .stopped else { return false }
        if fileSizeAt(stagingURL) > 0 { return true }
        throw RecordingExportError.exportFailed("VLC stopped before playing \(sourceName)")
    }

    // MARK: - Staging & Timing

    private static func stagingURL(for destinationURL: URL) -> URL {
        let directory = destinationURL.deletingLastPathComponent()
        let fileName = "tuner-export-\(UUID().uuidString).mp4.part"
        if directory.path.rangeOfCharacter(from: unsafeSoutCharacters) == nil {
            return directory.appendingPathComponent(fileName)
        }
        // The sout destination is embedded in a VLC option string where commas,
        // braces, quotes and spaces are special. Stage in a path with none of them.
        return URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(fileName)
    }

    private static func fileSizeAt(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return -1 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? -1
    }

    private static func waitForFileToSettle(at url: URL) async throws {
        var previous = fileSizeAt(url)
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { throw CancellationError() }
            let current = fileSizeAt(url)
            if current != previous {
                previous = current
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= 0.25 {
                return
            }
        }
    }

    private static func releaseDelay() async throws {
        // Let libvlc finish tearing down the stream output / muxer after stop.
        try await Task.sleep(nanoseconds: 150_000_000)
        if Task.isCancelled { throw CancellationError() }
    }

    private static func moveIntoPlace(from stagingURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let destinationDirectory = destinationURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: stagingURL, to: destinationURL)
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw RecordingExportError.destinationFailed(destinationURL.lastPathComponent)
        }
    }

    private static func logValidation(
        destinationName: String,
        validation: RecordingExportValidationOutcome,
        sourceAudioCodecs: [String]
    ) {
        PlaybackLog.shared.log(
            "mp4 export validation file=\(destinationName) video=\(validation.hasVideo) "
            + "audio=\(validation.hasAudio) duration=\(String(format: "%.2f", validation.duration)) "
            + "sourceAudioCodecs=\(sourceAudioCodecs.joined(separator: "|")) "
            + "outputAudioCodecs=\(validation.outputAudioCodecs.joined(separator: "|")) "
            + "note=\(validation.audioNote != nil)"
        )
    }
}

// MARK: - Export Queue Manager

enum RecordingExportState: Equatable {
    case queued
    case exporting(progress: Double)
    case failed(String)
}

enum RecordingExportEvent {
    case started(String)
    case finished(title: String, result: RecordingExportResult)
    case failed(title: String, reason: String)
    case cancelled(title: String)
}

@Observable
@MainActor
final class RecordingExportManager {
    private(set) var states: [UUID: RecordingExportState] = [:]

    @ObservationIgnored private let downloadManager: DownloadManager
    @ObservationIgnored var onEvent: ((RecordingExportEvent) -> Void)?
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var activeJob: Job?
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    private struct Job {
        let recordingID: UUID
        let overwriteExisting: Bool
        let deleteOriginalOnSuccess: Bool
        let isAutomatic: Bool
    }

    init(downloadManager: DownloadManager) {
        self.downloadManager = downloadManager
    }

    func state(for recordingID: UUID) -> RecordingExportState? {
        states[recordingID]
    }

    func enqueue(
        recordingID: UUID,
        overwriteExisting: Bool,
        deleteOriginalOnSuccess: Bool,
        isAutomatic: Bool
    ) {
        if activeJob?.recordingID == recordingID { return }
        if queue.contains(where: { $0.recordingID == recordingID }) { return }
        if case .exporting = states[recordingID] { return }
        guard let recording = downloadManager.recording(withID: recordingID) else { return }
        guard recording.localFileURL != nil else {
            states[recordingID] = .failed("Recording file not found on disk.")
            onEvent?(.failed(title: recording.title, reason: "Recording file not found on disk."))
            return
        }
        states[recordingID] = .queued
        queue.append(Job(
            recordingID: recordingID,
            overwriteExisting: overwriteExisting,
            deleteOriginalOnSuccess: deleteOriginalOnSuccess,
            isAutomatic: isAutomatic
        ))
        startNextIfNeeded()
    }

    func cancel(recordingID: UUID) {
        if let idx = queue.firstIndex(where: { $0.recordingID == recordingID }) {
            queue.remove(at: idx)
            let recording = downloadManager.recording(withID: recordingID)
            let title = recording?.title ?? "Recording"
            let fileName = recording.map { URL(fileURLWithPath: $0.localFilePath).lastPathComponent } ?? "unknown"
            states.removeValue(forKey: recordingID)
            PlaybackLog.shared.log("mp4 export cancelled queued=true file=\(fileName)")
            onEvent?(.cancelled(title: title))
            return
        }
        if activeJob?.recordingID == recordingID {
            activeTask?.cancel()
        }
    }

    private func startNextIfNeeded() {
        guard activeJob == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        guard let recording = downloadManager.recording(withID: job.recordingID),
              let sourceURL = recording.localFileURL else {
            let title = downloadManager.recording(withID: job.recordingID)?.title ?? "Recording"
            states.removeValue(forKey: job.recordingID)
            onEvent?(.failed(title: title, reason: "Recording file not found on disk."))
            startNextIfNeeded()
            return
        }

        let destinationURL: URL
        if job.overwriteExisting, let existing = recording.exportedMP4URL {
            destinationURL = existing
        } else {
            destinationURL = downloadManager.suggestedMP4URL(for: recording)
        }
        let title = recording.title
        let recordingID = job.recordingID
        let sourceName = sourceURL.lastPathComponent
        let destinationName = destinationURL.lastPathComponent

        activeJob = job
        states[recordingID] = .exporting(progress: 0)
        onEvent?(.started(title))
        PlaybackLog.shared.log(
            "mp4 export started file=\(sourceName) output=\(destinationName) auto=\(job.isAutomatic)"
        )

        let expectedDuration = recording.durationSeconds > 0 ? recording.durationSeconds : nil
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(job: job, sourceURL: sourceURL, destinationURL: destinationURL, expectedDuration: expectedDuration)
        }
    }

    private func run(
        job: Job,
        sourceURL: URL,
        destinationURL: URL,
        expectedDuration: TimeInterval?
    ) async {
        let recordingID = job.recordingID
        let title = downloadManager.recording(withID: recordingID)?.title ?? "Recording"
        let sourceName = sourceURL.lastPathComponent
        let destinationName = destinationURL.lastPathComponent
        do {
            let result = try await MP4Exporter.export(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                expectedSourceDuration: expectedDuration,
                progress: { [weak self] progress in
                    self?.states[recordingID] = .exporting(progress: progress)
                }
            )
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: result.outputURL)
                throw CancellationError()
            }
            guard downloadManager.recording(withID: recordingID) != nil else {
                try? FileManager.default.removeItem(at: result.outputURL)
                PlaybackLog.shared.log("mp4 export discarded file=\(destinationName) reason=recording-removed")
                finishJob()
                return
            }
            downloadManager.markRecordingExported(id: recordingID, mp4URL: result.outputURL, note: result.audioNote)
            if job.deleteOriginalOnSuccess {
                downloadManager.deleteRecordingSourceFile(id: recordingID)
            }
            PlaybackLog.shared.log(
                "mp4 export finished file=\(sourceName) output=\(destinationName) "
                + "video=\(result.hasVideo) audio=\(result.hasAudio) "
                + "duration=\(String(format: "%.2f", result.duration)) note=\(result.audioNote != nil)"
            )
            states.removeValue(forKey: recordingID)
            onEvent?(.finished(title: title, result: result))
        } catch is CancellationError {
            PlaybackLog.shared.log("mp4 export cancelled file=\(sourceName)")
            states.removeValue(forKey: recordingID)
            onEvent?(.cancelled(title: title))
        } catch {
            let reason = MP4Exporter.shortReason(for: error)
            PlaybackLog.shared.log("mp4 export failed file=\(sourceName) reason=\(reason)")
            states[recordingID] = .failed(reason)
            onEvent?(.failed(title: title, reason: reason))
        }
        finishJob()
    }

    private func finishJob() {
        activeTask = nil
        activeJob = nil
        startNextIfNeeded()
    }
}
