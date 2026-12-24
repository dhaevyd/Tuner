import Foundation

/// Modifier keys relevant to playback shortcuts, independent of AppKit.
public struct PlaybackModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let shift = PlaybackModifiers(rawValue: 1 << 0)
    public static let command = PlaybackModifiers(rawValue: 1 << 1)
    public static let control = PlaybackModifiers(rawValue: 1 << 2)
    public static let option = PlaybackModifiers(rawValue: 1 << 3)
}

/// Keys that can participate in playback shortcuts.
public enum PlaybackKey: Hashable, Sendable {
    case space
    case letterK
    case leftArrow
    case rightArrow
    case letterJ
    case letterL
    case digit(Int)
    case home
    case upArrow
    case downArrow
    case equal
    case minus
    case letterM
    case letterF
    case escape
    case letterP
    case letterN
    case backspace
    case rightBracket
    case leftBracket
    case backslash
    case letterC
    case letterA
    case letterZ
    case letterR
    case letterI
    case other(String)
}

public enum PlaybackAction: Equatable, Sendable {
    case togglePlayPause
    case seekRelative(TimeInterval)
    case seekToFraction(Double)
    case seekToStart
    case liveNotSeekable
    case channelStep(Int)
    case volumeDelta(Float)
    case toggleMute
    case toggleFullscreen
    case exitFullscreen
    case toggleMiniPlayer
    case nextEpisode
    case previousEpisode
    case previousChannel
    case stepPlaybackRate(Int)
    case resetPlaybackRate
    case cycleSubtitles
    case cycleAudio
    case cycleAspectRatio
    case toggleRecording
    case toggleStreamInfo

    /// Key repeat is only sensible for continuous adjustments (volume and seeking).
    public var allowsRepeat: Bool {
        switch self {
        case .volumeDelta, .seekRelative:
            return true
        default:
            return false
        }
    }
}

public enum PlaybackKeyResolution: Equatable, Sendable {
    /// Leave the event for AppKit / the responder chain (menus, sheets, text input, command shortcuts).
    case passThrough
    /// Swallow the event without performing an action (prevents the system beep).
    case consume
    case action(PlaybackAction)
}

public struct PlaybackShortcut: Identifiable, Hashable, Sendable {
    public let id: String
    public let group: String
    public let action: String
    public let keys: String

    public init(group: String, action: String, keys: String) {
        self.group = group
        self.action = action
        self.keys = keys
        self.id = "\(group)|\(action)|\(keys)"
    }
}

public enum PlaybackKeyboard {
    /// Pure key-to-action mapping: (key, modifiers, item kind) -> resolution.
    public static func resolve(
        key: PlaybackKey,
        modifiers: PlaybackModifiers,
        itemKind: ChannelKind?
    ) -> PlaybackKeyResolution {
        if modifiers.contains(.command) || modifiers.contains(.control) || modifiers.contains(.option) {
            return .passThrough
        }
        let shift = modifiers.contains(.shift)
        let isLive = itemKind == .live

        switch key {
        case .space, .letterK:
            return .action(.togglePlayPause)
        case .leftArrow, .rightArrow, .letterJ, .letterL, .digit, .home:
            return resolveSeek(key: key, shift: shift, isLive: isLive)
        case .upArrow, .downArrow, .equal, .minus:
            return resolveVolumeOrChannel(key: key, shift: shift, isLive: isLive)
        case .letterN, .backspace, .letterR:
            return resolveLiveOrEpisodeKey(key: key, shift: shift, isLive: isLive)
        case .rightBracket, .leftBracket, .backslash:
            return resolveSpeedKey(key: key, isLive: isLive)
        case .letterM: return .action(.toggleMute)
        case .letterF: return .action(.toggleFullscreen)
        case .escape: return .action(.exitFullscreen)
        case .letterP: return .action(.toggleMiniPlayer)
        case .letterC: return .action(.cycleSubtitles)
        case .letterA: return .action(.cycleAudio)
        case .letterZ: return .action(.cycleAspectRatio)
        case .letterI: return .action(.toggleStreamInfo)
        case .other: return .passThrough
        }
    }

    private static func resolveSeek(key: PlaybackKey, shift: Bool, isLive: Bool) -> PlaybackKeyResolution {
        if isLive { return .action(.liveNotSeekable) }
        switch key {
        case .leftArrow: return .action(.seekRelative(shift ? -60 : -10))
        case .rightArrow: return .action(.seekRelative(shift ? 60 : 10))
        case .letterJ: return .action(.seekRelative(-30))
        case .letterL: return .action(.seekRelative(30))
        case .digit(let digit):
            guard (0...9).contains(digit) else { return .passThrough }
            return .action(.seekToFraction(Double(digit) * 0.1))
        case .home:
            return .action(.seekToStart)
        default:
            return .passThrough
        }
    }

    private static func resolveVolumeOrChannel(key: PlaybackKey, shift: Bool, isLive: Bool) -> PlaybackKeyResolution {
        switch key {
        case .equal: return .action(.volumeDelta(0.05))
        case .minus: return .action(.volumeDelta(-0.05))
        case .upArrow:
            if shift { return .action(.volumeDelta(0.05)) }
            return isLive ? .action(.channelStep(-1)) : .action(.volumeDelta(0.05))
        case .downArrow:
            if shift { return .action(.volumeDelta(-0.05)) }
            return isLive ? .action(.channelStep(1)) : .action(.volumeDelta(-0.05))
        default:
            return .passThrough
        }
    }

    private static func resolveLiveOrEpisodeKey(key: PlaybackKey, shift: Bool, isLive: Bool) -> PlaybackKeyResolution {
        switch key {
        case .letterN:
            if isLive { return .action(.channelStep(shift ? -1 : 1)) }
            return .action(shift ? .previousEpisode : .nextEpisode)
        case .backspace:
            return isLive ? .action(.previousChannel) : .passThrough
        case .letterR:
            return isLive ? .action(.toggleRecording) : .passThrough
        default:
            return .passThrough
        }
    }

    private static func resolveSpeedKey(key: PlaybackKey, isLive: Bool) -> PlaybackKeyResolution {
        if isLive { return .passThrough }
        switch key {
        case .rightBracket: return .action(.stepPlaybackRate(1))
        case .leftBracket: return .action(.stepPlaybackRate(-1))
        case .backslash: return .action(.resetPlaybackRate)
        default: return .passThrough
        }
    }

    /// Single source of truth for the Keyboard Shortcuts window, Settings, and README.
    public static let shortcutTable: [PlaybackShortcut] = [
        .init(group: "Playback", action: "Play / Pause (Retry if failed, Replay if ended)", keys: "Space / K"),
        .init(group: "Playback", action: "Stop Playback", keys: "⌘."),
        .init(group: "Playback", action: "Floating Mini-Player", keys: "P / ⌘P"),
        .init(group: "Playback", action: "Video Fullscreen", keys: "F"),
        .init(group: "Playback", action: "Exit Fullscreen", keys: "Esc"),
        .init(group: "Playback", action: "Stream Info", keys: "I"),

        .init(group: "Seeking (Movies & Episodes)", action: "Seek −10s / +10s", keys: "← / →"),
        .init(group: "Seeking (Movies & Episodes)", action: "Seek −60s / +60s", keys: "⇧← / ⇧→"),
        .init(group: "Seeking (Movies & Episodes)", action: "Seek −30s / +30s", keys: "J / L"),
        .init(group: "Seeking (Movies & Episodes)", action: "Jump to 0%–90%", keys: "0–9"),
        .init(group: "Seeking (Movies & Episodes)", action: "Jump to Start", keys: "Home"),
        .init(group: "Seeking (Movies & Episodes)", action: "Playback Speed Up / Down", keys: "] / [ (or > / <, . / ,)"),
        .init(group: "Seeking (Movies & Episodes)", action: "Reset Playback Speed (1×)", keys: "\\"),

        .init(group: "Audio & Video", action: "Volume +5% / −5%", keys: "= / + / −, ⇧↑ / ⇧↓"),
        .init(group: "Audio & Video", action: "Volume +5% / −5% (Movies & Episodes)", keys: "↑ / ↓"),
        .init(group: "Audio & Video", action: "Mute / Unmute", keys: "M"),
        .init(group: "Audio & Video", action: "Cycle Subtitles (including Off)", keys: "C"),
        .init(group: "Audio & Video", action: "Cycle Audio Tracks", keys: "A"),
        .init(group: "Audio & Video", action: "Cycle Aspect Ratio", keys: "Z / ⇧⌘A"),

        .init(group: "Live TV", action: "Previous / Next Channel", keys: "↑ / ↓, N / ⇧N"),
        .init(group: "Live TV", action: "Previous Live Channel", keys: "Delete"),
        .init(group: "Live TV", action: "Start / Stop Recording (VLCKit)", keys: "R"),

        .init(group: "Episodes", action: "Next / Previous Episode", keys: "N / ⇧N"),

        .init(group: "App", action: "Refresh Active Account", keys: "⌘R"),
        .init(group: "App", action: "Add Xtream Account", keys: "⌘N"),
        .init(group: "App", action: "Open in External Player", keys: "⇧⌘O"),
        .init(group: "App", action: "Switch Section", keys: "⌘1 – ⌘7")
    ]

    public static var shortcutGroups: [(group: String, shortcuts: [PlaybackShortcut])] {
        var order: [String] = []
        var buckets: [String: [PlaybackShortcut]] = [:]
        for shortcut in shortcutTable {
            if buckets[shortcut.group] == nil {
                order.append(shortcut.group)
                buckets[shortcut.group] = []
            }
            buckets[shortcut.group]?.append(shortcut)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }
}
