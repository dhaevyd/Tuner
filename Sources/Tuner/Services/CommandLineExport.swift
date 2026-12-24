import Foundation

@MainActor
enum CommandLineExport {
    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2 else {
            writeStandardError("Usage: Tuner --export-mp4 <input.ts> <output.mp4>\n")
            return 1
        }
        let inputURL = URL(fileURLWithPath: arguments[0])
        let outputURL = URL(fileURLWithPath: arguments[1])

        // Do not append standalone CLI runs to the GUI app's playback.log.
        PlaybackLog.shared.setLoggingEnabled(false)

        var sources: [DispatchSourceSignal] = []
        let signalQueue = DispatchQueue(label: "com.tuner.export-signals")
        for (signalNumber, signalName) in [(SIGINT, "SIGINT"), (SIGTERM, "SIGTERM")] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: signalQueue)
            source.setEventHandler {
                MP4Exporter.cleanupActiveStagingFiles()
                writeStandardOutput("EXPORT FAILED cancelled by \(signalName)\n")
                exit(128 + signalNumber)
            }
            source.resume()
            sources.append(source)
        }

        var finished = false
        var exitStatus: Int32 = 1
        var lastPercent = -1

        Task { @MainActor in
            do {
                let result = try await MP4Exporter.export(
                    sourceURL: inputURL,
                    destinationURL: outputURL,
                    expectedSourceDuration: nil,
                    progress: { progress in
                        let percent = Int((progress * 100).rounded(.down))
                        if percent != lastPercent {
                            lastPercent = percent
                            writeStandardOutput("PROGRESS \(percent)%\n")
                        }
                    }
                )
                writeStandardOutput(
                    "EXPORT OK video=\(result.hasVideo) audio=\(result.hasAudio) "
                    + "duration=\(String(format: "%.3f", result.duration))\n"
                )
                if let note = result.audioNote {
                    writeStandardOutput("NOTE \(note)\n")
                }
                exitStatus = 0
            } catch is CancellationError {
                writeStandardOutput("EXPORT FAILED cancelled\n")
            } catch {
                let reason = MP4Exporter.shortReason(for: error).replacingOccurrences(of: "\n", with: " ")
                writeStandardOutput("EXPORT FAILED \(reason)\n")
            }
            finished = true
        }

        while !finished {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        PlaybackLog.shared.flush()
        return exitStatus
    }

    nonisolated private static func writeStandardOutput(_ string: String) {
        FileHandle.standardOutput.write(Data(string.utf8))
    }

    nonisolated private static func writeStandardError(_ string: String) {
        FileHandle.standardError.write(Data(string.utf8))
    }
}
