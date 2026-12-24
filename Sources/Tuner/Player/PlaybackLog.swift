import AppKit
import Foundation
import TunerCore

/// In-memory ring buffer plus an append-only log at ~/Library/Logs/Tuner/playback.log.
/// File writes (and rotation) happen off the main thread. Never log raw credentials or URLs.
@MainActor
final class PlaybackLog {
    static let shared = PlaybackLog()

    private let maxEntries = 500
    private let maxFileSize = 1_000_000
    private var loggingEnabled = true
    private var entries: [String] = []
    /// Current account credentials for masking only; never written anywhere.
    private var maskedSecrets: [String] = []
    private let writeQueue = DispatchQueue(label: "com.tuner.playback-log", qos: .utility)
    private let formatter: DateFormatter

    let logFileURL: URL
    private var rotatedFileURL: URL { logFileURL.deletingLastPathComponent().appendingPathComponent("playback.log.1") }

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let logsDirectory = home.appendingPathComponent("Library/Logs/Tuner", isDirectory: true)
        self.logFileURL = logsDirectory.appendingPathComponent("playback.log")

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.formatter = formatter

    }

    /// Updates the credentials that are masked out of every subsequent log line.
    func setMaskedSecrets(_ secrets: [String]) {
        maskedSecrets = secrets.filter { !$0.isEmpty }
    }

    /// Allows standalone CLI runs to skip writing into the GUI app's playback.log.
    func setLoggingEnabled(_ enabled: Bool) {
        loggingEnabled = enabled
    }

    func log(_ event: String) {
        guard loggingEnabled else { return }
        let safeEvent = PlaybackLogSanitizer.sanitize(event, secrets: maskedSecrets)
        let line = "\(formatter.string(from: Date())) \(safeEvent)"
        entries.append(line)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }

        let fileURL = self.logFileURL
        let rotatedURL = self.rotatedFileURL
        let maxSize = self.maxFileSize
        writeQueue.async {
            Self.append(line, to: fileURL, rotated: rotatedURL, maxSize: maxSize)
        }
    }

    nonisolated private static func append(_ line: String, to fileURL: URL, rotated rotatedURL: URL, maxSize: Int) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let attributes = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue >= maxSize {
            try? fm.removeItem(at: rotatedURL)
            try? fm.moveItem(at: fileURL, to: rotatedURL)
        }

        let data = Data((line + "\n").utf8)
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: data)
            return
        }
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Logging must never affect playback.
        }
    }

    func snapshot() -> String {
        entries.joined(separator: "\n")
    }

    /// Blocks until queued file writes finish (used before a command-line mode exits).
    func flush() {
        writeQueue.sync {}
    }

    func copyToClipboard() {
        let text = snapshot()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func revealLogInFinder() {
        let fileURL = self.logFileURL
        writeQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }
            DispatchQueue.main.async {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }
        }
    }
}
