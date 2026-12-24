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

        var finished = false
        var exitStatus: Int32 = 1
        var lastPercent = -1

        Task { @MainActor in
            PlaybackLog.shared.log(
                "mp4 export started file=\(inputURL.lastPathComponent) output=\(outputURL.lastPathComponent)"
            )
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
                PlaybackLog.shared.log(
                    "mp4 export finished file=\(inputURL.lastPathComponent) output=\(outputURL.lastPathComponent) "
                    + "video=\(result.hasVideo) audio=\(result.hasAudio) "
                    + "duration=\(String(format: "%.2f", result.duration)) note=\(result.audioNote != nil)"
                )
                exitStatus = 0
            } catch is CancellationError {
                PlaybackLog.shared.log("mp4 export cancelled file=\(inputURL.lastPathComponent)")
                writeStandardOutput("EXPORT FAILED cancelled\n")
            } catch {
                let reason = MP4Exporter.shortReason(for: error).replacingOccurrences(of: "\n", with: " ")
                PlaybackLog.shared.log("mp4 export failed file=\(inputURL.lastPathComponent) reason=\(reason)")
                writeStandardOutput("EXPORT FAILED \(reason)\n")
            }
            finished = true
        }

        let deadline = Date().addingTimeInterval(90)
        while !finished && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if !finished {
            writeStandardOutput("EXPORT FAILED timed out\n")
            return 1
        }
        PlaybackLog.shared.flush()
        return exitStatus
    }

    private static func writeStandardOutput(_ string: String) {
        FileHandle.standardOutput.write(Data(string.utf8))
    }

    private static func writeStandardError(_ string: String) {
        FileHandle.standardError.write(Data(string.utf8))
    }
}
