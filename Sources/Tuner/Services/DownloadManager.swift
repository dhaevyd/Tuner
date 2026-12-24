import AppKit
import Foundation
import Observation
import TunerCore

enum DownloadStatus: String, Codable, Sendable, Equatable {
    case downloading
    case completed
    case failed
    case cancelled
}

struct DownloadEntry: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let item: PlayableItem
    var status: DownloadStatus
    var bytesWritten: Int64
    var expectedBytes: Int64
    var localFilePath: String?
    var createdAt: Date
    var errorMessage: String?

    var progress: Double {
        guard expectedBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesWritten) / Double(expectedBytes)))
    }

    var localFileURL: URL? {
        guard let localFilePath else { return nil }
        let url = URL(fileURLWithPath: localFilePath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

struct RecordingEntry: Identifiable, Codable, Sendable, Equatable {
    var id: UUID = UUID()
    let title: String
    let channelName: String
    let localFilePath: String
    let createdAt: Date
    let durationSeconds: TimeInterval
    let fileSizeBytes: Int64
    var exportedMP4Path: String? = nil
    var exportedMP4CreatedAt: Date? = nil
    var exportedMP4Note: String? = nil
    var exportedMP4FileSizeBytes: Int64? = nil

    var localFileURL: URL? {
        let url = URL(fileURLWithPath: localFilePath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Existing metadata always decodes; a missing MP4 on disk is treated as not exported.
    var exportedMP4URL: URL? {
        guard let exportedMP4Path else { return nil }
        let url = URL(fileURLWithPath: exportedMP4Path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Size of the currently available file: original TS, else MP4 (live or recorded), else last TS size.
    var displayedFileSizeBytes: Int64 {
        if let url = localFileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value {
            return size
        }
        if let url = exportedMP4URL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value {
            return size
        }
        if exportedMP4URL != nil, let stored = exportedMP4FileSizeBytes {
            return stored
        }
        return fileSizeBytes
    }
}

enum RecordingLimit: Identifiable, Hashable {
    case minutes(Int)
    case entireProgramme(remainingSeconds: TimeInterval, title: String)
    case untilStopped

    var id: String {
        switch self {
        case .minutes(let m): return "min-\(m)"
        case .entireProgramme: return "programme"
        case .untilStopped: return "unlimited"
        }
    }

    var label: String {
        switch self {
        case .minutes(30): return "30 Minutes"
        case .minutes(60): return "1 Hour"
        case .minutes(120): return "2 Hours"
        case .minutes(let m): return "\(m) Minutes"
        case .entireProgramme(_, let title): return "Entire Programme (\(title))"
        case .untilStopped: return "Until Stopped"
        }
    }

    var seconds: TimeInterval? {
        switch self {
        case .minutes(let m): return TimeInterval(m * 60)
        case .entireProgramme(let rem, _): return max(60, rem)
        case .untilStopped: return nil
        }
    }
}

@Observable
@MainActor
final class DownloadManager: NSObject {
    var downloads: [DownloadEntry] = []
    var recordings: [RecordingEntry] = []

    let downloadsDirectory: URL
    let recordingsDirectory: URL

    @ObservationIgnored private let metadataDirectory: URL
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private var activeTasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var taskIDToEntryID: [Int: String] = [:]
    @ObservationIgnored private var expectedSizeCache: [URL: Int64] = [:]
    @ObservationIgnored private var activeProbeSessions: [ObjectIdentifier: URLSession] = [:]
    /// Set by AppState; returns false while a single-connection account is playing/pending.
    @ObservationIgnored var isStreamProbeAllowed: ((UUID) -> Bool)?
    @ObservationIgnored private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()
    @ObservationIgnored private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    override init() {
        let fm = FileManager.default
        let moviesDir = fm.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let tunerRoot = moviesDir.appendingPathComponent("Tuner", isDirectory: true)
        self.downloadsDirectory = tunerRoot.appendingPathComponent("Downloads", isDirectory: true)
        self.recordingsDirectory = tunerRoot.appendingPathComponent("Recordings", isDirectory: true)

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        self.metadataDirectory = appSupport.appendingPathComponent("Tuner", isDirectory: true)

        try? fm.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)

        super.init()

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        loadState()
    }

    var activeDownloadCount: Int {
        downloads.filter { $0.status == .downloading }.count
    }

    func downloadEntry(for itemID: String) -> DownloadEntry? {
        downloads.first(where: { $0.id == itemID })
    }

    func completedLocalURL(for itemID: String) -> URL? {
        guard let entry = downloadEntry(for: itemID), entry.status == .completed else { return nil }
        return entry.localFileURL
    }

    func cancelActiveProbes() {
        let sessions = activeProbeSessions.values
        activeProbeSessions.removeAll()
        for session in sessions {
            session.invalidateAndCancel()
        }
    }

    private func probeAllowed(accountID: UUID) -> Bool {
        isStreamProbeAllowed?(accountID) ?? true
    }

    /// Probes expected download size in bytes using HTTP HEAD (with Range fallback).
    func probeExpectedSize(for item: PlayableItem) async -> Int64? {
        let url = item.streamURL
        if let cached = expectedSizeCache[url] {
            return cached
        }
        guard probeAllowed(accountID: item.accountID) else { return nil }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        let probeSession = URLSession(configuration: config)
        let key = ObjectIdentifier(probeSession)
        activeProbeSessions[key] = probeSession
        defer {
            activeProbeSessions.removeValue(forKey: key)
            probeSession.invalidateAndCancel()
        }

        // 1. Try HEAD first
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        if let ua = item.userAgent, !ua.isEmpty {
            headReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let (_, resp) = try? await probeSession.data(for: headReq),
           let http = resp as? HTTPURLResponse,
           (200...299).contains(http.statusCode),
           http.expectedContentLength > 0 {
            guard probeAllowed(accountID: item.accountID) else { return nil }
            expectedSizeCache[url] = http.expectedContentLength
            return http.expectedContentLength
        }

        guard probeAllowed(accountID: item.accountID) else { return nil }
        // 2. Fallback: 1-byte Range GET to read Content-Range: bytes 0-0/<total>
        var rangeReq = URLRequest(url: url)
        rangeReq.httpMethod = "GET"
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        if let ua = item.userAgent, !ua.isEmpty {
            rangeReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let (_, resp) = try? await probeSession.data(for: rangeReq),
           let http = resp as? HTTPURLResponse {
            guard probeAllowed(accountID: item.accountID) else { return nil }
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let totalStr = contentRange.split(separator: "/").last,
               let total = Int64(totalStr), total > 0 {
                expectedSizeCache[url] = total
                return total
            }
            if http.expectedContentLength > 1 {
                expectedSizeCache[url] = http.expectedContentLength
                return http.expectedContentLength
            }
        }

        return nil
    }

    func startDownload(item: PlayableItem, expectedBytes: Int64? = nil) {
        if let existing = activeTasks[item.id] {
            existing.resume()
            return
        }

        let knownSize = expectedBytes ?? expectedSizeCache[item.streamURL] ?? 0
        let entry = DownloadEntry(
            id: item.id,
            item: item,
            status: .downloading,
            bytesWritten: 0,
            expectedBytes: knownSize,
            localFilePath: nil,
            createdAt: Date(),
            errorMessage: nil
        )
        if let idx = downloads.firstIndex(where: { $0.id == item.id }) {
            downloads[idx] = entry
        } else {
            downloads.insert(entry, at: 0)
        }
        saveDownloads()

        var request = URLRequest(url: item.streamURL)
        if let ua = item.userAgent, !ua.isEmpty {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        let task = session.downloadTask(with: request)
        activeTasks[item.id] = task
        taskIDToEntryID[task.taskIdentifier] = item.id
        task.resume()
    }

    func cancelDownload(id: String) {
        if let task = activeTasks.removeValue(forKey: id) {
            taskIDToEntryID.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        if let idx = downloads.firstIndex(where: { $0.id == id }) {
            downloads[idx].status = .cancelled
            saveDownloads()
        }
    }

    func deleteDownload(id: String) {
        cancelDownload(id: id)
        if let entry = downloads.first(where: { $0.id == id }), let path = entry.localFilePath {
            try? FileManager.default.removeItem(atPath: path)
        }
        downloads.removeAll { $0.id == id }
        saveDownloads()
    }

    @discardableResult
    func registerRecording(fileURL: URL, title: String, channelName: String, durationSeconds: TimeInterval) -> RecordingEntry {
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let entry = RecordingEntry(
            title: title,
            channelName: channelName,
            localFilePath: fileURL.path,
            createdAt: Date(),
            durationSeconds: durationSeconds,
            fileSizeBytes: size
        )
        recordings.insert(entry, at: 0)
        saveRecordings()
        return entry
    }

    func recording(withID id: UUID) -> RecordingEntry? {
        recordings.first(where: { $0.id == id })
    }

    func markRecordingExported(id: UUID, mp4URL: URL, note: String?) {
        guard let idx = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[idx].exportedMP4Path = mp4URL.path
        recordings[idx].exportedMP4CreatedAt = Date()
        recordings[idx].exportedMP4Note = note
        let attrs = try? FileManager.default.attributesOfItem(atPath: mp4URL.path)
        recordings[idx].exportedMP4FileSizeBytes = (attrs?[.size] as? NSNumber)?.int64Value
        saveRecordings()
    }

    /// Deletes the original `.ts` only when the validated MP4 has every required track and exists.
    func deleteRecordingSourceFile(
        id: UUID,
        exportHasVideo: Bool,
        exportHasAudio: Bool,
        sourceHadVideoTracks: Bool
    ) {
        guard let idx = recordings.firstIndex(where: { $0.id == id }) else { return }
        guard exportHasVideo || exportHasAudio else { return }
        guard !sourceHadVideoTracks || exportHasVideo else { return }
        let path = recordings[idx].localFilePath
        let mp4Path = recordings[idx].exportedMP4Path
        guard let mp4Path, mp4Path != path, recordings[idx].exportedMP4URL != nil else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    func suggestedMP4URL(for recording: RecordingEntry) -> URL {
        let sourceURL = URL(fileURLWithPath: recording.localFilePath)
        let directory = sourceURL.deletingLastPathComponent()
        let baseName = Self.mp4BaseName(
            channelName: recording.channelName,
            title: recording.title,
            createdAt: recording.createdAt
        )
        var candidate = directory.appendingPathComponent("\(baseName).mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) (\(suffix)).mp4")
            suffix += 1
        }
        return candidate
    }

    static func mp4BaseName(channelName: String, title: String, createdAt: Date) -> String {
        let channel = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        var titlePart = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !channel.isEmpty {
            let boundaryCharacters: Set<Character> = [" ", "-", ":", "·", "–", "—", "|", "/", ","]
            for separator in ["\(channel) · ", "\(channel) - ", "\(channel): ", channel] {
                guard titlePart.hasPrefix(separator) else { continue }
                let remainder = titlePart.dropFirst(separator.count)
                if separator == channel, let first = remainder.first, !boundaryCharacters.contains(first) {
                    continue
                }
                titlePart = String(remainder).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let datePart = dateFormatter.string(from: createdAt)

        let raw: String
        if channel.isEmpty {
            raw = titlePart.isEmpty ? "Recording - \(datePart)" : titlePart
        } else if titlePart.isEmpty {
            raw = "\(channel) - \(datePart)"
        } else {
            raw = "\(channel) - \(titlePart)"
        }
        return sanitizeFileName(raw)
    }

    private static func sanitizeFileName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?*\"<>|")
            .union(.newlines)
            .union(.controlCharacters)
        let scalars = raw.unicodeScalars.map { scalar -> Character in
            forbidden.contains(scalar) ? "-" : Character(String(scalar))
        }
        var result = String(scalars)
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix(".") {
            result.removeFirst()
        }
        if result.utf8.count > 200 {
            var truncated = ""
            var byteCount = 0
            for character in result {
                let characterBytes = String(character).utf8.count
                if byteCount + characterBytes > 200 { break }
                truncated.append(character)
                byteCount += characterBytes
            }
            result = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result.isEmpty ? "Recording" : result
    }

    func deleteRecording(id: UUID) {
        if let rec = recordings.first(where: { $0.id == id }) {
            if let mp4Path = rec.exportedMP4Path, mp4Path != rec.localFilePath {
                try? FileManager.default.removeItem(atPath: mp4Path)
            }
            try? FileManager.default.removeItem(atPath: rec.localFilePath)
        }
        recordings.removeAll { $0.id == id }
        saveRecordings()
    }

    func revealInFinder(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    // MARK: - Persistence

    private var downloadsMetaURL: URL { metadataDirectory.appendingPathComponent("downloads.json") }
    private var recordingsMetaURL: URL { metadataDirectory.appendingPathComponent("recordings.json") }

    private func loadState() {
        if let data = try? Data(contentsOf: downloadsMetaURL),
           var loaded = try? decoder.decode([DownloadEntry].self, from: data) {
            // Any download that was in-progress when the app closed is marked cancelled so user can retry.
            for idx in loaded.indices where loaded[idx].status == .downloading {
                loaded[idx].status = .cancelled
            }
            downloads = loaded
        }
        if let data = try? Data(contentsOf: recordingsMetaURL),
           let loaded = try? decoder.decode([RecordingEntry].self, from: data) {
            recordings = loaded
        }
    }

    private func saveDownloads() {
        guard let data = try? encoder.encode(downloads) else { return }
        try? data.write(to: downloadsMetaURL, options: .atomic)
    }

    private func saveRecordings() {
        guard let data = try? encoder.encode(recordings) else { return }
        try? data.write(to: recordingsMetaURL, options: .atomic)
    }

    private func destinationURL(for item: PlayableItem) -> URL {
        let safeName = item.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = item.containerExtension?.nilIfBlank ?? (item.streamURL.pathExtension.isEmpty ? "mp4" : item.streamURL.pathExtension)
        var candidate = downloadsDirectory.appendingPathComponent("\(safeName.isEmpty ? "Tuner-Video" : safeName).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = downloadsDirectory.appendingPathComponent("\(safeName) (\(suffix)).\(ext)")
            suffix += 1
        }
        return candidate
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self,
                  let entryID = self.taskIDToEntryID[taskID],
                  let idx = self.downloads.firstIndex(where: { $0.id == entryID }) else { return }
            self.downloads[idx].bytesWritten = totalBytesWritten
            if totalBytesExpectedToWrite > 0 {
                self.downloads[idx].expectedBytes = totalBytesExpectedToWrite
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        // Move out of URLSession's ephemeral temp location synchronously before returning.
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("tuner-dl-\(UUID().uuidString)")
        try? FileManager.default.moveItem(at: location, to: tempCopy)

        Task { @MainActor [weak self] in
            guard let self,
                  let entryID = self.taskIDToEntryID.removeValue(forKey: taskID),
                  let idx = self.downloads.firstIndex(where: { $0.id == entryID }) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            self.activeTasks.removeValue(forKey: entryID)
            let dest = self.destinationURL(for: self.downloads[idx].item)
            do {
                try FileManager.default.moveItem(at: tempCopy, to: dest)
                let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? self.downloads[idx].bytesWritten
                self.downloads[idx].localFilePath = dest.path
                self.downloads[idx].bytesWritten = size
                self.downloads[idx].expectedBytes = max(self.downloads[idx].expectedBytes, size)
                self.downloads[idx].status = .completed
                self.downloads[idx].errorMessage = nil
            } catch {
                try? FileManager.default.removeItem(at: tempCopy)
                self.downloads[idx].status = .failed
                self.downloads[idx].errorMessage = error.localizedDescription
            }
            self.saveDownloads()
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        let taskID = task.taskIdentifier
        let nsError = error as NSError
        Task { @MainActor [weak self] in
            guard let self,
                  let entryID = self.taskIDToEntryID.removeValue(forKey: taskID),
                  let idx = self.downloads.firstIndex(where: { $0.id == entryID }) else { return }
            self.activeTasks.removeValue(forKey: entryID)
            if nsError.code == NSURLErrorCancelled {
                self.downloads[idx].status = .cancelled
            } else {
                self.downloads[idx].status = .failed
                self.downloads[idx].errorMessage = error.localizedDescription
            }
            self.saveDownloads()
        }
    }
}
