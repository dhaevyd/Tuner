import Foundation

/// Where the currently loaded item is being drawn. Exactly one surface owns the video.
enum PlayerPresentation: Equatable, Sendable {
    case none
    case inline
    case miniPlayer
    case fullscreen
}

/// Transient on-screen message posted by the playback engine.
struct OSDMessage: Equatable, Identifiable, Sendable {
    let id: Int
    let icon: String
    let text: String
}

extension PlaybackStatus {
    /// True while the engine is actively playing or trying to play (loading/buffering).
    var isActivePlayback: Bool {
        switch self {
        case .playing, .loading, .buffering:
            return true
        case .idle, .paused, .ended, .failed:
            return false
        }
    }
}
