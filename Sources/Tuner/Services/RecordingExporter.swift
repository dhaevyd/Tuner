import AVFoundation
import CoreMedia
import Foundation
import Observation
import VLCKit

struct RecordingExportResult: Sendable {
    let outputURL: URL
    let hasVideo: Bool
    let hasAudio: Bool
    let sourceHadVideoTracks: Bool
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
    case insufficientSpace(String)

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
        case .destinationFailed(let reason):
            return "Destination error: \(reason)"
        case .insufficientSpace(let reason):
            return "Not enough disk space: \(reason)"
        }
    }
}

/// Thread-safe registry of active staging files so app termination and CLI signal handlers
/// can remove `.mp4.part` files synchronously before the process exits.
final class ExportStagingRegistry: @unchecked Sendable {
    static let shared = ExportStagingRegistry()
    private let lock = NSLock()
    private var urls: Set<URL> = []

    func register(_ url: URL) {
        lock.lock()
        urls.insert(url)
        lock.unlock()
    }

    func unregister(_ url: URL) {
        lock.lock()
        urls.remove(url)
        lock.unlock()
    }

    func removeAllFiles() {
        lock.lock()
        let active = urls
        urls.removeAll()
        lock.unlock()
        for url in active {
            try? FileManager.default.removeItem(at: url)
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

private enum MP4ExportFileSupport {
    static let unsafeSoutCharacters = CharacterSet(charactersIn: ",{}\"'\\ \t\r\n")

    @discardableResult
    static func verifySourceFile(_ sourceURL: URL) async throws -> Int64 {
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
        return firstSize
    }

    static func ensureDestinationDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw RecordingExportError.destinationFailed(
                "cannot create directory \(directory.path): \(error.localizedDescription)"
            )
        }
        guard fm.isWritableFile(atPath: directory.path) else {
            throw RecordingExportError.destinationFailed(
                "destination directory is not writable: \(directory.path)"
            )
        }
    }

    static func checkDiskSpace(
        sourceSize: Int64,
        stagingURL: URL,
        destinationURL: URL
    ) throws {
        let required = max(1, Int64((Double(sourceSize) * 1.1).rounded(.up)))
        let directories = [
            stagingURL.deletingLastPathComponent(),
            destinationURL.deletingLastPathComponent()
        ]
        var checked: Set<String> = []
        for directory in directories {
            let key = directory.standardizedFileURL.path
            if checked.contains(key) { continue }
            checked.insert(key)
            guard let available = availableCapacity(for: directory) else { continue }
            if available < required {
                let needed = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
                let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
                throw RecordingExportError.insufficientSpace(
                    "need ~\(needed) free at \(directory.path) but only \(free) is available"
                )
            }
        }
    }

    static func availableCapacity(for directory: URL) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func stagingURL(for destinationURL: URL) -> URL {
        let directory = destinationURL.deletingLastPathComponent()
        let fileName = "tuner-export-\(UUID().uuidString).mp4.part"
        if directory.path.rangeOfCharacter(from: unsafeSoutCharacters) == nil {
            return directory.appendingPathComponent(fileName)
        }
        // The sout destination is embedded in a VLC option string where commas,
        // braces, quotes and spaces are special. Stage in a path with none of them.
        return URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(fileName)
    }

    static func fileSizeAt(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return -1 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? -1
    }

    static func waitForFileToSettle(at url: URL) async throws {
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

    static func releaseDelay() async throws {
        // Let libvlc finish tearing down the stream output / muxer after stop.
        try await Task.sleep(nanoseconds: 150_000_000)
        if Task.isCancelled { throw CancellationError() }
    }

    static func sameVolume(_ firstURL: URL, _ secondURL: URL) -> Bool {
        let firstVolume = try? firstURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        let secondVolume = try? secondURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        guard let firstVolume, let secondVolume else { return false }
        if let firstObject = firstVolume as? NSObject, let secondObject = secondVolume as? NSObject {
            return firstObject.isEqual(secondObject)
        }
        return "\(firstVolume)" == "\(secondVolume)"
    }

    /// Replaces `destinationURL` atomically via a sibling temp file on the destination volume.
    /// An existing destination is never removed until the replacement item is ready.
    static func moveIntoPlace(from stagingURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let destinationDirectory = destinationURL.deletingLastPathComponent()
        let siblingTempURL = destinationDirectory.appendingPathComponent(".tuner-export-\(UUID().uuidString).tmp")
        ExportStagingRegistry.shared.register(siblingTempURL)
        defer { ExportStagingRegistry.shared.unregister(siblingTempURL) }
        do {
            try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            if sameVolume(stagingURL, destinationDirectory) {
                try fm.moveItem(at: stagingURL, to: siblingTempURL)
            } else {
                try fm.copyItem(at: stagingURL, to: siblingTempURL)
                try? fm.removeItem(at: stagingURL)
            }
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: siblingTempURL)
            } else {
                do {
                    try fm.moveItem(at: siblingTempURL, to: destinationURL)
                } catch {
                    if fm.fileExists(atPath: destinationURL.path) {
                        _ = try fm.replaceItemAt(destinationURL, withItemAt: siblingTempURL)
                    } else {
                        throw error
                    }
                }
            }
        } catch {
            try? fm.removeItem(at: siblingTempURL)
            throw RecordingExportError.destinationFailed(
                "could not install \(destinationURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }
}

enum MP4Exporter {
    static let audioCompatibilityNote =
        "Audio is MP2/AC-3: plays in VLC and IINA, may be silent in QuickTime."

    private static let progressTimeout: TimeInterval = 60

    private struct RemuxInfo {
        var sourceAudioCodecs: [String]
        var sourceHadAudioTracks: Bool
        var sourceHadVideoTracks: Bool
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
            progress: Double,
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
            guard abs(progress - lastReportedProgress) >= 0.005 else { return nil }
            lastReportedProgress = progress
            return progress
        }
    }

    static func export(
        sourceURL: URL,
        destinationURL: URL,
        expectedSourceDuration: TimeInterval?,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> RecordingExportResult {
        let work = Task.detached(priority: .utility) {
            try await runExport(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                expectedSourceDuration: expectedSourceDuration,
                progress: progress
            )
        }
        return try await withTaskCancellationHandler(
            operation: { try await work.value },
            onCancel: { work.cancel() }
        )
    }

    /// Synchronously removes every active staging `.mp4.part` file.
    static func cleanupActiveStagingFiles() {
        ExportStagingRegistry.shared.removeAllFiles()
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

    private static func runExport(
        sourceURL: URL,
        destinationURL: URL,
        expectedSourceDuration: TimeInterval?,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> RecordingExportResult {
        let fm = FileManager.default
        let sourceName = sourceURL.lastPathComponent
        let destinationName = destinationURL.lastPathComponent

        let sourceSize = try await MP4ExportFileSupport.verifySourceFile(sourceURL)

        // Create/validate the destination directory before VLC opens the staging file so
        // unwritable or nested-missing destinations fail fast with a clear error.
        let destinationDirectory = destinationURL.deletingLastPathComponent()
        try MP4ExportFileSupport.ensureDestinationDirectory(destinationDirectory)

        let stagingURL = MP4ExportFileSupport.stagingURL(for: destinationURL)
        try MP4ExportFileSupport.checkDiskSpace(sourceSize: sourceSize, stagingURL: stagingURL, destinationURL: destinationURL)

        try? fm.removeItem(at: stagingURL)
        ExportStagingRegistry.shared.register(stagingURL)
        var stagingMoved = false
        defer {
            if !stagingMoved {
                try? fm.removeItem(at: stagingURL)
            }
            ExportStagingRegistry.shared.unregister(stagingURL)
        }

        let remuxInfo = try await remux(
            sourceURL: sourceURL,
            stagingURL: stagingURL,
            sourceName: sourceName,
            sourceSize: sourceSize,
            progress: progress
        )
        try await MP4ExportFileSupport.waitForFileToSettle(at: stagingURL)
        try await MP4ExportFileSupport.releaseDelay()

        guard fm.fileExists(atPath: stagingURL.path), MP4ExportFileSupport.fileSizeAt(stagingURL) > 0 else {
            throw RecordingExportError.outputMissing(destinationName)
        }

        let validation = try await RecordingMP4Validator.validate(
            outputURL: stagingURL,
            displayName: destinationName,
            expectedSourceDuration: expectedSourceDuration,
            sourceAudioCodecs: remuxInfo.sourceAudioCodecs,
            sourceHadAudioTracks: remuxInfo.sourceHadAudioTracks,
            sourceHadVideoTracks: remuxInfo.sourceHadVideoTracks
        )

        if Task.isCancelled {
            throw CancellationError()
        }

        try MP4ExportFileSupport.moveIntoPlace(from: stagingURL, to: destinationURL)
        stagingMoved = true
        await MainActor.run {
            PlaybackLog.shared.log(
                "mp4 export validation file=\(destinationName) video=\(validation.hasVideo) "
                + "audio=\(validation.hasAudio) duration=\(String(format: "%.2f", validation.duration)) "
                + "sourceAudioCodecs=\(remuxInfo.sourceAudioCodecs.joined(separator: "|")) "
                + "outputAudioCodecs=\(validation.outputAudioCodecs.joined(separator: "|")) "
                + "note=\(validation.audioNote != nil)"
            )
        }

        return RecordingExportResult(
            outputURL: destinationURL,
            hasVideo: validation.hasVideo,
            hasAudio: validation.hasAudio,
            sourceHadVideoTracks: remuxInfo.sourceHadVideoTracks,
            duration: validation.duration,
            audioNote: validation.audioNote
        )
    }

    // MARK: - Source & Destination Checks

    // MARK: - VLC Remux

    private static func remux(
        sourceURL: URL,
        stagingURL: URL,
        sourceName: String,
        sourceSize: Int64,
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
            sourceSize: sourceSize,
            progress: progress
        )
        if !info.sourceHadVideoTracks, !media.videoTracks.isEmpty {
            info.sourceHadVideoTracks = true
        }
        if info.sourceAudioCodecs.isEmpty || !info.sourceHadAudioTracks {
            let mediaAudioTracks = media.audioTracks
            if !mediaAudioTracks.isEmpty {
                info.sourceAudioCodecs = mediaAudioTracks.map { track in
                    let name = track.codecName()
                    return name.isEmpty ? Self.fourCCLabel(track.codec) : name
                }
                info.sourceHadAudioTracks = true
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
        sourceSize: Int64,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> RemuxInfo {
        var tracker = PollTracker()
        var sourceAudioCodecs: [String] = []
        var sourceHadAudioTracks = false
        var sourceHadVideoTracks = false

        while true {
            if Task.isCancelled { throw CancellationError() }

            let state = player.state
            if state == .error {
                throw RecordingExportError.exportFailed("VLC reported an error while exporting \(sourceName)")
            }
            if !sourceHadVideoTracks {
                let videoTracks = player.videoTracks
                if !videoTracks.isEmpty {
                    sourceHadVideoTracks = true
                }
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
            let stagingSize = MP4ExportFileSupport.fileSizeAt(stagingURL)
            let effectiveProgress: Double
            if position > 0 {
                effectiveProgress = position
            } else if sourceSize > 0, stagingSize > 0 {
                effectiveProgress = min(0.95, max(0.0, Double(stagingSize) / Double(sourceSize)))
            } else {
                effectiveProgress = 0
            }
            let reported = tracker.recordActivity(
                state: state,
                bridgeState: bridge.latestState(),
                position: position,
                progress: effectiveProgress,
                time: player.time.intValue,
                fileSize: stagingSize,
                bridgeSawPlayback: bridge.saw([.playing, .paused, .stopping])
            )
            if let reported {
                await MainActor.run { progress(reported) }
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
            }

            if Date().timeIntervalSince(tracker.lastActivityDate) > progressTimeout {
                throw RecordingExportError.timedOut
            }

            try await Task.sleep(nanoseconds: 100_000_000)
        }

        await MainActor.run { progress(1.0) }
        return RemuxInfo(
            sourceAudioCodecs: sourceAudioCodecs,
            sourceHadAudioTracks: sourceHadAudioTracks,
            sourceHadVideoTracks: sourceHadVideoTracks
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
        if MP4ExportFileSupport.fileSizeAt(stagingURL) > 0 { return true }
        throw RecordingExportError.exportFailed("VLC stopped before playing \(sourceName)")
    }

    // MARK: - Staging & Timing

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
    /// Reads the live setting at completion time instead of snapshotting at enqueue time.
    @ObservationIgnored var deleteOriginalPreference: (() -> Bool)?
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

    /// Cancels queued/active work and synchronously removes active staging files on app quit.
    func cancelAllForTermination() {
        queue.removeAll()
        activeTask?.cancel()
        activeTask = nil
        activeJob = nil
        states.removeAll()
        MP4Exporter.cleanupActiveStagingFiles()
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
            guard downloadManager.recording(withID: recordingID) != nil else {
                try? FileManager.default.removeItem(at: result.outputURL)
                PlaybackLog.shared.log("mp4 export discarded file=\(destinationName) reason=recording-removed")
                finishJob()
                return
            }
            downloadManager.markRecordingExported(id: recordingID, mp4URL: result.outputURL, note: result.audioNote)
            let shouldDeleteOriginal: Bool
            if job.isAutomatic {
                shouldDeleteOriginal = deleteOriginalPreference?() ?? job.deleteOriginalOnSuccess
            } else {
                shouldDeleteOriginal = job.deleteOriginalOnSuccess
            }
            if shouldDeleteOriginal {
                downloadManager.deleteRecordingSourceFile(
                    id: recordingID,
                    exportHasVideo: result.hasVideo,
                    exportHasAudio: result.hasAudio,
                    sourceHadVideoTracks: result.sourceHadVideoTracks
                )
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
