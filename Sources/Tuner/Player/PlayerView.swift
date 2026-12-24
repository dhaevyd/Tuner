import AppKit
import AVFoundation
import SwiftUI
import TunerCore
import VLCKit

struct SharedVideoSurfaceView: NSViewRepresentable {
    let engine: PlayerEngine
    let surface: PlayerSurface
    let isOwner: Bool

    func makeNSView(context: Context) -> VideoSlotNSView {
        let view = VideoSlotNSView()
        engine.registerVideoSlot(view, for: surface)
        return view
    }

    func updateNSView(_ nsView: VideoSlotNSView, context: Context) {
        engine.refreshVideoSlot(nsView, for: surface, isOwner: isOwner)
    }

    static func dismantleNSView(_ nsView: VideoSlotNSView, coordinator: ()) {
        // Don't stop playback when a SwiftUI view unmounts; move the shared video view out first.
        nsView.engine?.unregisterVideoSlot(nsView)
        for sub in nsView.subviews {
            sub.removeFromSuperview()
        }
    }
}

final class VideoSlotNSView: NSView {
    weak var engine: PlayerEngine?
    var surface: PlayerSurface?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        engine?.videoSlotDidMoveToWindow(self)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for subview in subviews {
            if subview.frame != bounds {
                subview.frame = bounds
            }
            subview.needsDisplay = true
        }
        CATransaction.commit()
    }
}

final class PlayerContainerNSView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

struct PlayerStageView: View {
    @Environment(AppState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isCompact: Bool
    var surface: PlayerSurface = .inline

    @State private var lastHoverLocation: CGPoint?
    @State private var showControls = true
    @State private var centerControlsHovered = false
    @State private var hideTask: Task<Void, Never>?
    @State private var pendingSingleTapTask: Task<Void, Never>?
    @State private var tapFeedbackIcon: String?
    @State private var tapFeedbackTask: Task<Void, Never>?
    @State private var showRecordPopover = false
    @State private var isScrubbing = false
    @State private var hasPlaybackStarted = false

    private var engine: PlayerEngine { state.playerEngine }
    private var isSurfaceOwner: Bool {
        state.activePlayerSurface == surface
    }
    private var shouldDisplayHUD: Bool {
        showControls || isFailed || state.isStreamInfoPopoverPresented || showRecordPopover || isScrubbing || !engine.isPlaying
    }

    var body: some View {
        ZStack {
            Color.black

            if let item = engine.currentItem {
                SharedVideoSurfaceView(
                    engine: engine,
                    surface: surface,
                    isOwner: isSurfaceOwner
                )

                // Dedicated tap overlay so VLCKit's NSView subviews never swallow single/double clicks.
                if isSurfaceOwner && !isFailed {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            state.releaseTextInputFocus()
                            pendingSingleTapTask?.cancel()
                            pendingSingleTapTask = nil
                            if surface == .miniPlayer {
                                state.returnToPlayingSection()
                            } else {
                                toggleFullscreen()
                            }
                        }
                        .onTapGesture(count: 1) {
                            state.releaseTextInputFocus()
                            handleSingleTapOnVideo()
                        }
                }

                // Larger VOD transport controls stay centered for quick access,
                // while the compact controls remain available in the HUD.
                if isSurfaceOwner && !item.isLive && !isCompact && !isFailed && engine.status != .ended {
                    HStack(spacing: 24) {
                        Button {
                            engine.skip(by: -10)
                            revealControls()
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 26, weight: .semibold))
                                .frame(width: 64, height: 64)
                        }
                        .disabled(!engine.isSeekable)
                        .opacity(engine.isSeekable ? 1 : 0.4)
                        .help("Back 10 seconds")

                        Button {
                            state.togglePlayback()
                            revealControls()
                        } label: {
                            Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 32, weight: .semibold))
                                .frame(width: 76, height: 76)
                        }
                        .help("Play / Pause (Space)")

                        Button {
                            engine.skip(by: 10)
                            revealControls()
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 26, weight: .semibold))
                                .frame(width: 64, height: 64)
                        }
                        .disabled(!engine.isSeekable)
                        .opacity(engine.isSeekable ? 1 : 0.4)
                        .help("Forward 10 seconds")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .background(.black.opacity(0.58), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .overlay {
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .onHover { isHovering in
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    centerControlsHovered = isHovering
                                }
                            }
                            .allowsHitTesting(true)
                    }
                    .opacity(centerControlsHovered ? 1 : 0)
                    .allowsHitTesting(centerControlsHovered)
                    .animation(.easeInOut(duration: 0.18), value: centerControlsHovered)
                }

                if isSurfaceOwner, let feedbackIcon = tapFeedbackIcon {
                    Image(systemName: feedbackIcon)
                        .font(.system(size: isCompact ? 22 : 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: isCompact ? 50 : 68, height: isCompact ? 50 : 68)
                        .background(.black.opacity(0.55), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }

                if isSurfaceOwner, let osd = engine.osdMessage {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: osd.icon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(osd.text)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.72), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                        .padding(.top, 56)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    .id(osd.id)
                }

                if isSurfaceOwner, !isCompact {
                    UpNextOverlay(item: item, bottomPadding: shouldDisplayHUD ? 86 : 22)
                }

                if isSurfaceOwner {
                    PlayerLoadingOverlay(
                        item: item,
                        isLoading: isPlaybackLoading,
                        isCompact: isCompact,
                        status: engine.status,
                        statusMessage: engine.statusMessage
                    )
                    statusOverlay(for: item)

                    if shouldDisplayHUD {
                        hudOverlay(for: item)
                            .transition(.opacity.animation(.easeInOut(duration: 0.2)))
                    }
                } else if surface == .inline {
                    if state.isMiniPlayerPresented {
                        VStack(spacing: 12) {
                            Image(systemName: "pip.fill")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("Playing in Picture-in-Picture")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Button("Return to Window") {
                                state.toggleMiniPlayer()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "play.tv")
                                .font(.system(size: 46, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("Select a channel or title to start watching")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "play.tv")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Select a channel or title to start watching")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let movedEnough: Bool
                if let previous = lastHoverLocation {
                    let dx = location.x - previous.x
                    let dy = location.y - previous.y
                    movedEnough = (dx * dx + dy * dy) > 6.25
                } else {
                    movedEnough = true
                }
                if movedEnough {
                    lastHoverLocation = location
                    revealControls()
                }
            case .ended:
                lastHoverLocation = nil
                scheduleHide(delaySeconds: 1.0)
            }
        }
        .onAppear {
            hasPlaybackStarted = isStartedStatus(engine.status)
            revealControls()
        }
        .onDisappear {
            hideTask?.cancel()
            pendingSingleTapTask?.cancel()
            tapFeedbackTask?.cancel()
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: engine.osdMessage)
        .onChange(of: engine.currentItem?.id) { _, _ in
            hasPlaybackStarted = isStartedStatus(engine.status)
        }
        .onChange(of: engine.status) { _, newStatus in
            if isStartedStatus(newStatus) {
                hasPlaybackStarted = true
            }
            if newStatus == .playing {
                scheduleHide()
            } else {
                hideTask?.cancel()
                showControls = true
            }
        }
        .onChange(of: state.isStreamInfoPopoverPresented) { _, presented in
            if !presented && engine.isPlaying {
                scheduleHide()
            }
        }
        .onChange(of: isScrubbing) { _, scrubbing in
            if !scrubbing && engine.isPlaying {
                scheduleHide()
            }
        }
        .onChange(of: showRecordPopover) { _, showing in
            if showing {
                hideTask?.cancel()
            } else if engine.isPlaying {
                scheduleHide()
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = engine.status { return true }
        return false
    }

    private var isPlaybackLoading: Bool {
        engine.status == .loading || engine.status == .buffering
    }

    private func isStartedStatus(_ status: PlaybackStatus) -> Bool {
        switch status {
        case .playing, .paused, .ended:
            return true
        case .idle, .loading, .buffering, .failed:
            return false
        }
    }

    @ViewBuilder
    private func statusOverlay(for item: PlayableItem) -> some View {
        switch engine.status {
        case .loading, .buffering:
            EmptyView()

        case .ended:
            PlaybackEndedOverlay(item: item)

        case .failed(let message):
            if isCompact {
                VStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.yellow)
                    Text("Playback Error")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Button {
                        state.reloadPlayback()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(12)
                .frame(maxWidth: 230)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14)))
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.yellow)
                    Text("Playback Error")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    if let detail = engine.lastErrorDetail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                            .frame(maxWidth: 460)
                    }
                    if item.isLikelyUnsupportedByAVPlayer {
                        Text("Raw MPEG-TS/MKV streams play best in an external player (IINA, VLC, or mpv), or switch Xtream format to HLS (.m3u8) in Settings.")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    HStack(spacing: 10) {
                        Button {
                            state.reloadPlayback()
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)

                        let altBackend: PlaybackBackend = engine.activeBackend == .vlc ? .avPlayer : .vlc
                        Button {
                            state.reloadPlayback(withBackend: altBackend)
                        } label: {
                            Label("Try \(altBackend.shortName)", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            state.openInExternalPlayer(item)
                        } label: {
                            Label("Open in External Player", systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.bordered)

                        if item.isLive && item.streamURL.path.lowercased().hasSuffix(".m3u8") {
                            Button {
                                state.openAsMPEGTSInExternalPlayer(item)
                            } label: {
                                Label("Try .ts Externally", systemImage: "film.stack")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(22)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.14)))
            }

        default:
            EmptyView()
        }
    }

    private func hudOverlay(for item: PlayableItem) -> some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                if surface != .miniPlayer {
                    Button {
                        handleBackAction(for: item)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help(backButtonHelp(for: item))
                }

                if item.isLive {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(.red)
                            .frame(width: 7, height: 7)
                        Text("LIVE")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: Capsule())

                    if engine.isRecording {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(.red)
                                .frame(width: 7, height: 7)
                            Text("REC \(formatTime(engine.recordingElapsedSeconds))")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.red.opacity(0.75), in: Capsule())
                    }
                } else if item.kind == .catchup {
                    Label("CATCH-UP", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.indigo.opacity(0.8), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.system(size: isCompact ? 12 : 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if !isCompact, let badge = engine.resolutionBadge {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(badge == "4K" ? .black : .white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    badge == "4K" ? Color.yellow : Color.white.opacity(0.18),
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                    }
                    if let subtitle = liveOrItemSubtitle(for: item) {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }

                Spacer()

                if !isCompact {
                    Button {
                        state.isStreamInfoPopoverPresented.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Stream Info (I)")
                    .popover(
                        isPresented: Binding(
                            get: { isSurfaceOwner && state.isStreamInfoPopoverPresented },
                            set: { newValue in
                                if isSurfaceOwner { state.isStreamInfoPopoverPresented = newValue }
                            }
                        ),
                        arrowEdge: .bottom
                    ) {
                        statsPopover
                    }

                    Button {
                        state.openInExternalPlayer(item)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Open in External Player (IINA / VLC / mpv)")
                }

                if surface == .miniPlayer {
                    Button {
                        state.returnToPlayingSection()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Return to App")

                    Button {
                        state.stopPlayback()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Stop Playback")
                } else {
                    Button {
                        state.toggleMiniPlayer()
                    } label: {
                        Image(systemName: state.isMiniPlayerPresented ? "pip.exit" : "pip.enter")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help(state.isMiniPlayerPresented ? "Close Picture-in-Picture (⌘P)" : "Picture-in-Picture (⌘P)")

                    if !isCompact {
                        Button {
                            toggleFullscreen()
                        } label: {
                            Image(systemName: state.isPlayerFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .help(state.isPlayerFullscreen ? "Exit Fullscreen (F / Esc)" : "Video Fullscreen (F)")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 22)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0.72), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            Spacer()

            if hasPlaybackStarted {
                // Bottom transport bar
                VStack(spacing: 8) {
                PlaybackScrubberRow(engine: engine, isScrubbing: $isScrubbing)

                HStack(spacing: 12) {
                    if item.isLive && !isCompact {
                        Button {
                            state.stepLiveChannel(by: -1)
                        } label: {
                            Image(systemName: "backward.end.fill")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .help("Previous Channel (↑)")
                    } else if item.kind == .series && !isCompact {
                        let prevEp = state.previousEpisodeForCurrentPlayback()
                        Button {
                            if let prevEp { state.playNextEpisode(prevEp) }
                        } label: {
                            Image(systemName: "backward.end.fill")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .disabled(prevEp == nil)
                        .opacity(prevEp == nil ? 0.35 : 1.0)
                        .help(prevEp.map { "Previous Episode: \($0.codeLabel)" } ?? "No Previous Episode")
                    }

                    Button {
                        state.togglePlayback()
                    } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Play / Pause (Space)")

                    Button {
                        state.stopPlayback()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Stop Playback")

                    if item.isLive && !isCompact {
                        recordTransportControl(for: item)
                    }

                    if item.isLive && !isCompact {
                        Button {
                            state.stepLiveChannel(by: 1)
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .help("Next Channel (↓)")
                    } else if item.kind == .series && !isCompact {
                        let nextEp = state.nextEpisodeForCurrentPlayback()
                        Button {
                            if let nextEp { state.playNextEpisode(nextEp) }
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .disabled(nextEp == nil)
                        .opacity(nextEp == nil ? 0.35 : 1.0)
                        .help(nextEp.map { "Next Episode: \($0.codeLabel)" } ?? "No Next Episode")

                        if engine.isSeekable {
                            Button { engine.skip(by: -10) } label: {
                                Image(systemName: "gobackward.10").font(.system(size: 14))
                            }
                            .buttonStyle(HUDIconButtonStyle())
                            Button { engine.skip(by: 10) } label: {
                                Image(systemName: "goforward.10").font(.system(size: 14))
                            }
                            .buttonStyle(HUDIconButtonStyle())
                        }
                    } else if engine.isSeekable && !isCompact {
                        Button { engine.skip(by: -10) } label: {
                            Image(systemName: "gobackward.10").font(.system(size: 14))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        Button { engine.skip(by: 10) } label: {
                            Image(systemName: "goforward.10").font(.system(size: 14))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                    }

                    Button {
                        state.reloadPlayback()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Reload Stream")

                    // Volume
                    HStack(spacing: 6) {
                        Button {
                            engine.toggleMute()
                        } label: {
                            Image(systemName: volumeIcon)
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .help("Mute (M)")

                        if !isCompact {
                            Slider(
                                value: Binding(
                                    get: { engine.isMuted ? 0 : Double(engine.volume) },
                                    set: { engine.volume = Float($0) }
                                ),
                                in: 0...1
                            )
                            .frame(width: 78)
                            .tint(.white)
                        }
                    }

                    Spacer()

                    if !isCompact {
                        // Audio & Subtitle tracks
                        if engine.audioTracks.count > 1 {
                            Menu {
                                ForEach(engine.audioTracks) { track in
                                    Button {
                                        engine.selectAudioTrack(track)
                                    } label: {
                                        if track.id == engine.selectedAudioTrackID {
                                            Label(track.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(track.displayName)
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "waveform")
                                    .font(.system(size: 13))
                            }
                            .menuStyle(.borderlessButton)
                            .foregroundStyle(.white)
                            .frame(width: 28)
                            .help("Audio Track")
                        }

                        if engine.subtitleTracks.count > 1 {
                            Menu {
                                ForEach(engine.subtitleTracks) { track in
                                    Button {
                                        engine.selectSubtitleTrack(track)
                                    } label: {
                                        if track.id == engine.selectedSubtitleTrackID {
                                            Label(track.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(track.displayName)
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "captions.bubble")
                                    .font(.system(size: 13))
                            }
                            .menuStyle(.borderlessButton)
                            .foregroundStyle(.white)
                            .frame(width: 28)
                            .help("Subtitles")
                        }

                        if !item.isLive {
                            Menu {
                                ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                                    Button {
                                        engine.setPlaybackRate(rate)
                                    } label: {
                                        let label = rate == 1.0 ? "Normal (1×)" : "\(String(format: "%.2g", rate))×"
                                        if abs(engine.playbackRate - rate) < 0.01 {
                                            Label(label, systemImage: "checkmark")
                                        } else {
                                            Text(label)
                                        }
                                    }
                                }
                            } label: {
                                Text(engine.playbackRate == 1.0 ? "1×" : "\(String(format: "%.2g", engine.playbackRate))×")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("Playback Speed")
                        }

                        Button {
                            engine.cycleAspectRatio()
                        } label: {
                            Text(engine.aspectRatio.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help("Aspect Ratio")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .padding(.top, 24)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.78)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            }
        }
    }

    @ViewBuilder
    private func recordTransportControl(for item: PlayableItem) -> some View {
        let isVLC = engine.activeBackend == .vlc
        Button {
            if engine.isRecording {
                engine.stopRecording()
            } else if isVLC {
                showRecordPopover.toggle()
            }
        } label: {
            if engine.isRecording {
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10))
                    Text(recordingLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.red.opacity(0.82), in: Capsule())
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isVLC ? Color.red : Color.red.opacity(0.4))
                        .frame(width: 8, height: 8)
                    Text("REC")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(isVLC ? .white : .white.opacity(0.45))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.white.opacity(0.10), in: Capsule())
            }
        }
        .buttonStyle(.plain)
        .disabled(!isVLC && !engine.isRecording)
        .help(!isVLC
              ? "Recording requires the VLCKit playback engine"
              : (engine.isRecording ? "Stop Recording (R)" : "Record Live TV (R)"))
        .popover(isPresented: $showRecordPopover, arrowEdge: .top) {
            recordLimitPopover(for: item)
        }
    }

    private var recordingLabel: String {
        let elapsed = formatTime(engine.recordingElapsedSeconds)
        if let limit = engine.recordingLimitSeconds {
            return "REC \(elapsed) / \(formatTime(limit))"
        }
        return "REC \(elapsed)"
    }

    private func recordLimitPopover(for item: PlayableItem) -> some View {
        let nowProgram = item.liveChannel.flatMap { state.nowNext(for: $0).now }
        let remainingProg = nowProgram.map { max(60, $0.end.timeIntervalSinceNow) }

        return VStack(alignment: .leading, spacing: 8) {
            Text("Record Live TV")
                .font(.headline)
            Text("Choose how long to record:")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()

            recordLimitButton(.minutes(30))
            recordLimitButton(.minutes(60))
            recordLimitButton(.minutes(120))
            if let prog = nowProgram, let rem = remainingProg {
                recordLimitButton(.entireProgramme(remainingSeconds: rem, title: prog.title))
            } else {
                HStack {
                    Image(systemName: "record.circle")
                        .foregroundStyle(.secondary.opacity(0.5))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Entire Programme")
                            .foregroundStyle(.secondary)
                        Text("EPG not available")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
                .padding(.vertical, 3)
                .disabled(true)
            }
            Divider()
            recordLimitButton(.untilStopped)
        }
        .padding(14)
        .frame(width: 260)
    }

    private func recordLimitButton(_ limit: RecordingLimit) -> some View {
        Button {
            showRecordPopover = false
            state.startLiveRecording(limit: limit)
        } label: {
            HStack {
                Image(systemName: "record.circle")
                    .foregroundStyle(.red)
                Text(limit.label)
                    .lineLimit(1)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
    }

    private var statsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stream Diagnostics")
                .font(.headline)
            Divider()
            statRow("Engine", engine.activeBackend.shortName)
            statRow("Resolution", engine.diagnostics.resolution)
            statRow("Indicated Bitrate", engine.diagnostics.indicatedBitrateMbps)
            statRow("Observed Bitrate", engine.diagnostics.observedBitrateMbps)
            statRow("Dropped Frames", "\(engine.diagnostics.droppedFrames)")
            statRow("Stalls", "\(engine.diagnostics.stalls)")
            if let ext = engine.currentItem?.containerExtension {
                statRow("Container", ext.uppercased())
            }
            statRow("User-Agent", engine.activeUserAgentLabel)
            statRow("URL", engine.activeURLLabel)
            Divider()
            Button {
                PlaybackLog.shared.copyToClipboard()
            } label: {
                Label("Copy Playback Log", systemImage: "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 260)
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
        }
    }

    private var volumeIcon: String {
        if engine.isMuted || engine.volume == 0 { return "speaker.slash.fill" }
        if engine.volume < 0.4 { return "speaker.wave.1.fill" }
        if engine.volume < 0.75 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func liveOrItemSubtitle(for item: PlayableItem) -> String? {
        if let channel = item.liveChannel, let now = state.nowNext(for: channel).now {
            return "Now: \(now.title)"
        }
        return item.subtitle.nilIfBlank
    }

    private func handleSingleTapOnVideo() {
        pendingSingleTapTask?.cancel()
        pendingSingleTapTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            switch engine.status {
            case .playing:
                state.togglePlayback()
                showTapFeedback(icon: "pause.fill")
                revealControls()
            case .paused:
                state.togglePlayback()
                showTapFeedback(icon: "play.fill")
                revealControls()
            case .buffering where engine.isMidStreamBuffering:
                // Mid-stream buffering can be paused by the user.
                state.togglePlayback()
                showTapFeedback(icon: "pause.fill")
                revealControls()
            case .loading, .buffering:
                // Initial loading: togglePlayback posts the Loading… OSD; do not flash play.fill.
                state.togglePlayback()
                revealControls()
            default:
                revealControls()
            }
        }
    }

    private func showTapFeedback(icon: String) {
        tapFeedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.14)) {
            tapFeedbackIcon = icon
        }
        tapFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                tapFeedbackIcon = nil
            }
        }
    }

    private func revealControls() {
        if !showControls {
            withAnimation(.easeInOut(duration: 0.18)) {
                showControls = true
            }
        }
        scheduleHide()
    }

    private func scheduleHide(delaySeconds: Double = 3.0) {
        hideTask?.cancel()
        guard engine.isPlaying else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled, engine.isPlaying, !isFailed, !state.isStreamInfoPopoverPresented, !showRecordPopover, !isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                showControls = false
            }
            if surface == .fullscreen {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
    }

    private func toggleFullscreen() {
        state.togglePlayerFullscreen()
    }

    private func handleBackAction(for item: PlayableItem) {
        if state.isPlayerFullscreen {
            state.exitPlayerFullscreen()
        } else if item.kind == .movie || item.kind == .series {
            state.closeInlineVODPlayer()
        } else {
            state.stopPlayback()
        }
    }

    private func backButtonHelp(for item: PlayableItem) -> String {
        if state.isPlayerFullscreen { return "Exit Fullscreen (Esc)" }
        switch item.kind {
        case .movie: return "Back to Movies"
        case .series: return "Back to Series"
        case .live, .catchup: return "Stop & Close Video"
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

private struct PlayerLoadingOverlay: View {
    let item: PlayableItem
    let isLoading: Bool
    let isCompact: Bool
    let status: PlaybackStatus
    let statusMessage: String?

    @State private var isVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct TaskKey: Equatable {
        let itemID: String
        let isLoading: Bool
    }

    private var taskKey: TaskKey {
        TaskKey(itemID: item.id, isLoading: isLoading)
    }

    private var statusLine: String {
        if let statusMessage, !statusMessage.isEmpty {
            return statusMessage
        }
        return status == .loading ? "Tuning \(item.title)…" : "Buffering…"
    }

    var body: some View {
        content
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(false)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isVisible)
            .task(id: taskKey) {
                if !isLoading {
                    isVisible = false
                    return
                }
                isVisible = false
                do {
                    try await Task.sleep(nanoseconds: 300_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                isVisible = true
            }
    }

    @ViewBuilder
    private var content: some View {
        if isCompact {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                artworkBackdrop
                Color.black.opacity(0.32)

                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: 420)
                }
                .padding(18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var artworkBackdrop: some View {
        if item.isLive || item.kind == .catchup {
            CachedImageView(
                url: item.artworkURL,
                fallbackText: String(item.title.prefix(2)).uppercased(),
                contentMode: .fit,
                cornerRadius: 12,
                targetSize: CGSize(width: 200, height: 120)
            )
            .frame(width: 180, height: 110)
            .opacity(0.45)
            .blur(radius: 5)
        } else if let artworkURL = item.artworkURL {
            GeometryReader { geometry in
                CachedImageView(
                    url: artworkURL,
                    fallbackText: item.title,
                    contentMode: .fill,
                    cornerRadius: 0,
                    targetSize: geometry.size
                )
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .blur(radius: 28)
                .opacity(0.38)
            }
        }
    }
}

private struct PlaybackScrubberRow: View {
    let engine: PlayerEngine
    @Binding var isScrubbing: Bool
    @State private var scrubTime: TimeInterval = 0

    var body: some View {
        if engine.isSeekable && engine.duration > 0 {
            HStack(spacing: 8) {
                Text(formatTime(isScrubbing ? scrubTime : engine.currentTime))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(minWidth: 42, alignment: .trailing)
                Slider(
                    value: Binding(
                        get: { isScrubbing ? scrubTime : min(engine.duration, max(0, engine.currentTime)) },
                        set: { newVal in
                            scrubTime = newVal
                            if !isScrubbing {
                                engine.seek(to: newVal)
                            }
                        }
                    ),
                    in: 0...max(1, engine.duration),
                    onEditingChanged: { editing in
                        if editing {
                            scrubTime = engine.currentTime
                            isScrubbing = true
                        } else {
                            engine.seek(to: scrubTime)
                            isScrubbing = false
                        }
                    }
                )
                .tint(.accentColor)
                Text(formatTime(engine.duration))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(minWidth: 42, alignment: .leading)
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

private struct UpNextOverlay: View {
    @Environment(AppState.self) private var state
    let item: PlayableItem
    let bottomPadding: CGFloat
    private var engine: PlayerEngine { state.playerEngine }

    var body: some View {
        if let nextEp = upcomingNextEpisode(for: item) {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    upNextCard(episode: nextEp, remaining: max(0, engine.duration - engine.currentTime))
                        .padding(.trailing, 18)
                        .padding(.bottom, bottomPadding)
                }
            }
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }

    private func upcomingNextEpisode(for item: PlayableItem) -> VODEpisode? {
        guard state.settings.autoPlayNextEpisode,
              item.kind == .series,
              state.dismissedUpNextEpisodeID != item.id,
              engine.duration > 60,
              engine.currentTime >= engine.duration - 25 else {
            return nil
        }
        return state.nextEpisodeForCurrentPlayback()
    }

    private func upNextCard(episode: VODEpisode, remaining: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("UP NEXT IN \(max(1, Int(remaining.rounded())))s")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    if let currentID = engine.currentItem?.id {
                        state.dismissUpNext(forEpisodeID: currentID)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text("\(episode.codeLabel) · \(episode.title)")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)

            HStack(spacing: 8) {
                Button {
                    state.playNextEpisode(episode)
                } label: {
                    Label("Play Next", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Cancel") {
                    if let currentID = engine.currentItem?.id {
                        state.dismissUpNext(forEpisodeID: currentID)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 270)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 16, y: 8)
    }
}

private struct PlaybackEndedOverlay: View {
    @Environment(AppState.self) private var state
    let item: PlayableItem
    private var engine: PlayerEngine { state.playerEngine }

    var body: some View {
        if !isUpNextShowing {
            VStack(spacing: 12) {
                Button {
                    state.togglePlayback()
                } label: {
                    Label("Replay", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(22)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.14)))
        }
    }

    private var isUpNextShowing: Bool {
        guard state.settings.autoPlayNextEpisode,
              item.kind == .series,
              state.dismissedUpNextEpisodeID != item.id,
              engine.duration > 60,
              engine.currentTime >= engine.duration - 25 else {
            return false
        }
        return state.nextEpisodeForCurrentPlayback() != nil
    }
}

private struct HUDIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.65 : 0.95))
            .frame(width: 28, height: 28)
            .background(.white.opacity(configuration.isPressed ? 0.22 : 0.08), in: Circle())
    }
}
