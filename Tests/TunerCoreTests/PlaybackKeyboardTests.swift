import XCTest
@testable import TunerCore

final class PlaybackKeyboardTests: XCTestCase {
    private func resolve(
        _ key: PlaybackKey,
        _ modifiers: PlaybackModifiers = [],
        kind: ChannelKind? = .movie
    ) -> PlaybackKeyResolution {
        PlaybackKeyboard.resolve(key: key, modifiers: modifiers, itemKind: kind)
    }

    func testPlayPauseKeys() {
        XCTAssertEqual(resolve(.space), .action(.togglePlayPause))
        XCTAssertEqual(resolve(.letterK), .action(.togglePlayPause))
        XCTAssertEqual(resolve(.space, kind: .live), .action(.togglePlayPause))
    }

    func testSeekingAndShiftSeekingOnVOD() {
        XCTAssertEqual(resolve(.leftArrow), .action(.seekRelative(-10)))
        XCTAssertEqual(resolve(.rightArrow), .action(.seekRelative(10)))
        XCTAssertEqual(resolve(.leftArrow, .shift), .action(.seekRelative(-60)))
        XCTAssertEqual(resolve(.rightArrow, .shift), .action(.seekRelative(60)))
        XCTAssertEqual(resolve(.letterJ), .action(.seekRelative(-30)))
        XCTAssertEqual(resolve(.letterL), .action(.seekRelative(30)))
    }

    func testSeekingOnLiveShowsLiveIndicator() {
        XCTAssertEqual(resolve(.leftArrow, kind: .live), .action(.liveNotSeekable))
        XCTAssertEqual(resolve(.rightArrow, kind: .live), .action(.liveNotSeekable))
        XCTAssertEqual(resolve(.letterJ, kind: .live), .action(.liveNotSeekable))
        XCTAssertEqual(resolve(.letterL, kind: .live), .action(.liveNotSeekable))
        XCTAssertEqual(resolve(.digit(5), kind: .live), .action(.liveNotSeekable))
        XCTAssertEqual(resolve(.home, kind: .live), .action(.liveNotSeekable))
    }

    func testJumpToPercentAndHome() {
        XCTAssertEqual(resolve(.digit(0)), .action(.seekToFraction(0)))
        XCTAssertEqual(resolve(.digit(5)), .action(.seekToFraction(0.5)))
        XCTAssertEqual(resolve(.digit(9)), .action(.seekToFraction(0.9)))
        XCTAssertEqual(resolve(.home), .action(.seekToStart))
    }

    func testVerticalKeysDependOnItemKind() {
        XCTAssertEqual(resolve(.upArrow, kind: .live), .action(.channelStep(-1)))
        XCTAssertEqual(resolve(.downArrow, kind: .live), .action(.channelStep(1)))
        XCTAssertEqual(resolve(.upArrow, kind: .movie), .action(.volumeDelta(0.05)))
        XCTAssertEqual(resolve(.downArrow, kind: .series), .action(.volumeDelta(-0.05)))
        XCTAssertEqual(resolve(.upArrow, .shift, kind: .live), .action(.volumeDelta(0.05)))
        XCTAssertEqual(resolve(.downArrow, .shift, kind: .live), .action(.volumeDelta(-0.05)))
        XCTAssertEqual(resolve(.equal, kind: .live), .action(.volumeDelta(0.05)))
        XCTAssertEqual(resolve(.minus, kind: .movie), .action(.volumeDelta(-0.05)))
    }

    func testSurfaceAndToggleKeys() {
        XCTAssertEqual(resolve(.letterM), .action(.toggleMute))
        XCTAssertEqual(resolve(.letterF), .action(.toggleFullscreen))
        XCTAssertEqual(resolve(.escape), .action(.exitFullscreen))
        XCTAssertEqual(resolve(.letterP), .action(.toggleMiniPlayer))
        XCTAssertEqual(resolve(.letterI), .action(.toggleStreamInfo))
        XCTAssertEqual(resolve(.letterC), .action(.cycleSubtitles))
        XCTAssertEqual(resolve(.letterA), .action(.cycleAudio))
        XCTAssertEqual(resolve(.letterZ), .action(.cycleAspectRatio))
    }

    func testEpisodeAndChannelKeys() {
        XCTAssertEqual(resolve(.letterN, kind: .series), .action(.nextEpisode))
        XCTAssertEqual(resolve(.letterN, .shift, kind: .series), .action(.previousEpisode))
        XCTAssertEqual(resolve(.letterN, kind: .live), .action(.channelStep(1)))
        XCTAssertEqual(resolve(.letterN, .shift, kind: .live), .action(.channelStep(-1)))
        XCTAssertEqual(resolve(.backspace, kind: .live), .action(.previousChannel))
        XCTAssertEqual(resolve(.backspace, kind: .movie), .consume)
    }

    func testSpeedKeysAreVODOnly() {
        XCTAssertEqual(resolve(.rightBracket, kind: .movie), .action(.stepPlaybackRate(1)))
        XCTAssertEqual(resolve(.leftBracket, kind: .series), .action(.stepPlaybackRate(-1)))
        XCTAssertEqual(resolve(.backslash, kind: .movie), .action(.resetPlaybackRate))
        XCTAssertEqual(resolve(.rightBracket, kind: .live), .consume)
        XCTAssertEqual(resolve(.leftBracket, kind: .live), .consume)
        XCTAssertEqual(resolve(.backslash, kind: .live), .consume)
    }

    func testRecordingOnlyOnLive() {
        XCTAssertEqual(resolve(.letterR, kind: .live), .action(.toggleRecording))
        XCTAssertEqual(resolve(.letterR, kind: .movie), .consume)
    }

    func testCommandControlOptionPassThrough() {
        for modifier in [PlaybackModifiers.command, .control, .option] {
            XCTAssertEqual(resolve(.space, modifier), .passThrough)
            XCTAssertEqual(resolve(.letterF, modifier), .passThrough)
            XCTAssertEqual(resolve(.escape, modifier), .passThrough)
        }
        XCTAssertEqual(resolve(.space, [.shift, .command]), .passThrough)
    }

    func testUnknownPlainKeyIsConsumedWithoutBeep() {
        XCTAssertEqual(resolve(.other("q")), .consume)
    }

    func testRepeatRules() {
        XCTAssertTrue(PlaybackAction.volumeDelta(0.05).allowsRepeat)
        XCTAssertTrue(PlaybackAction.seekRelative(-10).allowsRepeat)
        XCTAssertFalse(PlaybackAction.togglePlayPause.allowsRepeat)
        XCTAssertFalse(PlaybackAction.toggleMute.allowsRepeat)
        XCTAssertFalse(PlaybackAction.toggleFullscreen.allowsRepeat)
    }

    func testShortcutTableIsPopulatedAndComplete() {
        let table = PlaybackKeyboard.shortcutTable
        XCTAssertGreaterThanOrEqual(table.count, 20)
        XCTAssertTrue(table.contains { $0.keys.contains("Space") })
        XCTAssertTrue(table.contains { $0.action == "Start / Stop Recording (VLCKit)" && $0.keys == "R" })
        XCTAssertEqual(Set(table.map(\.id)).count, table.count)
        XCTAssertFalse(PlaybackKeyboard.shortcutGroups.isEmpty)
    }
}
