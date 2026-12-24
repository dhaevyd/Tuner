import AVFoundation
import CoreMedia
import Foundation

struct RecordingExportValidationOutcome {
    let hasVideo: Bool
    let hasAudio: Bool
    let duration: TimeInterval
    let audioNote: String?
    let outputAudioCodecs: [String]
}

@MainActor
enum RecordingMP4Validator {
    private struct LoadedAsset {
        let isPlayable: Bool
        let duration: CMTime
        let video: [AVAssetTrack]
        let audio: [AVAssetTrack]
    }

    static func validate(
        outputURL: URL,
        displayName: String,
        expectedSourceDuration: TimeInterval?,
        sourceAudioCodecs: [String],
        sourceHadAudioTracks: Bool
    ) async throws -> RecordingExportValidationOutcome {
        let fileName = displayName
        // The staging file ends in .mp4.part; tell AVFoundation the container.
        let asset = AVURLAsset(
            url: outputURL,
            options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"]
        )

        let loaded: LoadedAsset
        do {
            loaded = LoadedAsset(
                isPlayable: try await asset.load(.isPlayable),
                duration: try await asset.load(.duration),
                video: try await asset.loadTracks(withMediaType: .video),
                audio: try await asset.loadTracks(withMediaType: .audio)
            )
        } catch {
            throw RecordingExportError.validationFailed("\(fileName) is not a readable media asset")
        }

        guard loaded.isPlayable else {
            throw RecordingExportError.validationFailed("\(fileName) is not playable")
        }
        let seconds = loaded.duration.seconds
        guard seconds.isFinite, seconds > 0 else {
            throw RecordingExportError.validationFailed("\(fileName) has no positive duration")
        }
        guard !loaded.video.isEmpty || !loaded.audio.isEmpty else {
            throw RecordingExportError.validationFailed("\(fileName) has no video or audio tracks")
        }
        try checkExpectedDuration(actual: seconds, expected: expectedSourceDuration, fileName: fileName)

        let hasVideo = await anyPlayable(loaded.video)
        let hasAudio = await anyPlayable(loaded.audio)
        let outputCodecs = await audioCodecLabels(for: loaded.audio)

        return RecordingExportValidationOutcome(
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            duration: seconds,
            audioNote: audioNote(
                hasPlayableAudio: hasAudio,
                audioTrackCount: loaded.audio.count,
                sourceAudioCodecs: sourceAudioCodecs,
                sourceHadAudioTracks: sourceHadAudioTracks,
                outputCodecs: outputCodecs
            ),
            outputAudioCodecs: outputCodecs
        )
    }

    private static func checkExpectedDuration(
        actual: TimeInterval,
        expected: TimeInterval?,
        fileName: String
    ) throws {
        guard let expected, expected > 0 else { return }
        let tolerance = max(3.0, expected * 0.05)
        guard abs(actual - expected) <= tolerance else {
            throw RecordingExportError.validationFailed(
                "duration \(String(format: "%.1f", actual))s differs from source "
                + "\(String(format: "%.1f", expected))s"
            )
        }
    }

    private static func audioCodecLabels(for tracks: [AVAssetTrack]) async -> [String] {
        var labels: [String] = []
        for track in tracks {
            let descriptions = (try? await track.load(.formatDescriptions)) ?? []
            for description in descriptions {
                let subType = CMFormatDescriptionGetMediaSubType(description)
                let chars: [UInt8] = [
                    UInt8((subType >> 24) & 0xff),
                    UInt8((subType >> 16) & 0xff),
                    UInt8((subType >> 8) & 0xff),
                    UInt8(subType & 0xff)
                ]
                labels.append(String(bytes: chars, encoding: .ascii) ?? "\(subType)")
            }
        }
        return labels
    }

    private static func audioNote(
        hasPlayableAudio: Bool,
        audioTrackCount: Int,
        sourceAudioCodecs: [String],
        sourceHadAudioTracks: Bool,
        outputCodecs: [String]
    ) -> String? {
        let labels = (sourceAudioCodecs + outputCodecs).map { $0.lowercased() }
        let looksMP2OrAC3 = labels.contains { label in
            label.contains("mpga") || label.contains("mp2") || label.contains(".mp2")
                || label.contains("a52") || label.contains("ac-3") || label.contains("ac3")
                || label.contains("eac3") || label.contains("ec-3")
        }
        let sourceHadAudio = sourceHadAudioTracks || !sourceAudioCodecs.isEmpty
            || audioTrackCount > 0 || !outputCodecs.isEmpty
        let unplayableAudio = !hasPlayableAudio && sourceHadAudio
        return (looksMP2OrAC3 || unplayableAudio) ? MP4Exporter.audioCompatibilityNote : nil
    }

    private static func anyPlayable(_ tracks: [AVAssetTrack]) async -> Bool {
        guard !tracks.isEmpty else { return false }
        for track in tracks {
            if let playable = try? await track.load(.isPlayable), playable {
                return true
            }
        }
        return false
    }
}
