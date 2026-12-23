import AppKit
import AVFoundation
import SwiftUI
import TunerCore
import VLCKit

struct VLCVideoHostView: NSViewRepresentable {
    let vlcPlayer: VLCMediaPlayer
    let aspectRatio: AspectRatioMode

    func makeNSView(context: Context) -> VLCVideoView {
        let view = VLCVideoView()
        view.backColor = .black
        view.fillScreen = (aspectRatio == .fill)
        vlcPlayer.drawable = view
        vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
        return view
    }

    func updateNSView(_ nsView: VLCVideoView, context: Context) {
        if (vlcPlayer.drawable as? VLCVideoView) !== nsView {
            vlcPlayer.drawable = nsView
        }
        nsView.fillScreen = (aspectRatio == .fill)
        vlcPlayer.videoFitMode = aspectRatio.vlcFitMode
    }
}

struct AVPlayerLayerView: NSViewRepresentable {
    let player: AVPlayer
    let videoGravity: AVLayerVideoGravity

    func makeNSView(context: Context) -> PlayerContainerNSView {
        let view = PlayerContainerNSView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        return view
    }

    func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
        nsView.playerLayer.videoGravity = videoGravity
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
    let isCompact: Bool

    @State private var isHovering = false
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var showStats = false

    private var engine: PlayerEngine { state.playerEngine }

    var body: some View {
        ZStack {
            Color.black

            if let item = engine.currentItem {
                Group {
                    if engine.activeBackend == .vlc {
                        VLCVideoHostView(vlcPlayer: engine.vlcPlayer, aspectRatio: engine.aspectRatio)
                    } else {
                        AVPlayerLayerView(player: engine.player, videoGravity: engine.aspectRatio.videoGravity)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    toggleFullscreen()
                }
                .onTapGesture(count: 1) {
                    revealControls()
                }

                statusOverlay(for: item)

                if showControls || isHovering || isFailed {
                    hudOverlay(for: item)
                        .transition(.opacity.animation(.easeInOut(duration: 0.2)))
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
            case .active:
                isHovering = true
                revealControls()
            case .ended:
                isHovering = false
                scheduleHide()
            }
        }
        .onAppear { revealControls() }
    }

    private var isFailed: Bool {
        if case .failed = engine.status { return true }
        return false
    }

    @ViewBuilder
    private func statusOverlay(for item: PlayableItem) -> some View {
        switch engine.status {
        case .loading, .buffering:
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text(engine.status == .loading ? "Tuning \(item.title)…" : "Buffering…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(18)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))

        case .failed(let message):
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
                        engine.reload()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)

                    let altBackend: PlaybackBackend = engine.activeBackend == .vlc ? .avPlayer : .vlc
                    Button {
                        engine.reload(withBackend: altBackend)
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

        default:
            EmptyView()
        }
    }

    private func hudOverlay(for item: PlayableItem) -> some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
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
                } else if item.kind == .catchup {
                    Label("CATCH-UP", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.indigo.opacity(0.8), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.system(size: isCompact ? 12 : 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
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
                        showStats.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Stream Info")
                    .popover(isPresented: $showStats, arrowEdge: .bottom) {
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

                Button {
                    state.toggleMiniPlayer()
                } label: {
                    Image(systemName: state.isMiniPlayerPresented ? "rectangle.inset.filled.and.person.filled" : "pip.enter")
                        .font(.system(size: 14))
                }
                .buttonStyle(HUDIconButtonStyle())
                .help("Floating Mini-Player (⌘P)")

                if !isCompact {
                    Button {
                        toggleFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Toggle Fullscreen (F)")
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

            // Bottom transport bar
            VStack(spacing: 8) {
                if engine.isSeekable && engine.duration > 0 {
                    HStack(spacing: 8) {
                        Text(formatTime(engine.currentTime))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                        Slider(
                            value: Binding(
                                get: { engine.currentTime },
                                set: { engine.seek(to: $0) }
                            ),
                            in: 0...max(1, engine.duration)
                        )
                        .tint(.accentColor)
                        Text(formatTime(engine.duration))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }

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
                    }

                    Button {
                        engine.togglePlayPause()
                    } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16))
                    }
                    .buttonStyle(HUDIconButtonStyle())
                    .help("Play / Pause (Space)")

                    if item.isLive && !isCompact {
                        Button {
                            state.stepLiveChannel(by: 1)
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(HUDIconButtonStyle())
                        .help("Next Channel (↓)")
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
                        engine.reload()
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

    private func revealControls() {
        showControls = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, !isFailed, !showStats else { return }
            withAnimation { showControls = false }
        }
    }

    private func toggleFullscreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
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

private struct HUDIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.65 : 0.95))
            .frame(width: 28, height: 28)
            .background(.white.opacity(configuration.isPressed ? 0.22 : 0.08), in: Circle())
    }
}
