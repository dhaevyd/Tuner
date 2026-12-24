import SwiftUI
import TunerCore

struct TVGuideView: View {
    @Environment(AppState.self) private var state
    @State private var selectedProgram: (LiveChannel, EPGProgram)?
    @State private var hourOffset: Int = 0

    private let pixelsPerMinute: CGFloat = 3.2
    private let rowHeight: CGFloat = 58
    private let channelColumnWidth: CGFloat = 210
    private let windowHours = 6

    private var windowStart: Date {
        let cal = Calendar.current
        let now = Date()
        let hourStart = cal.dateInterval(of: .hour, for: now)?.start ?? now
        return hourStart.addingTimeInterval(TimeInterval((hourOffset - 1) * 3600))
    }

    private var windowEnd: Date {
        windowStart.addingTimeInterval(TimeInterval(windowHours * 3600))
    }

    private var timelineWidth: CGFloat {
        CGFloat(windowHours * 60) * pixelsPerMinute
    }

    private var guideChannels: [LiveChannel] {
        Array(state.filteredLiveChannels.prefix(120))
    }

    var body: some View {
        VStack(spacing: 0) {
            guideToolbar
            Divider()

            if state.epgDatabase.isEmpty {
                if state.isCatalogLoading || state.isSyncing || state.isSyncingEPG {
                    CatalogLoadingView(
                        status: state.syncStatusText,
                        stages: state.syncStageStates
                    )
                } else {
                    EmptyStateView(
                        systemImage: "calendar.badge.exclamationmark",
                        title: "No XMLTV Guide Loaded",
                        message: "Full timeline guide uses your Xtream server's xmltv.php endpoint. You can also view instant per-channel schedules inside Live TV.",
                        actionTitle: "Download XMLTV",
                        action: { state.startEPGSync() }
                    )
                }
            } else {
                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: 0) {
                        // Pinned channel column
                        VStack(spacing: 0) {
                            Color.clear.frame(width: channelColumnWidth, height: 34)
                            ForEach(guideChannels) { channel in
                                channelCell(channel)
                            }
                        }
                        .frame(width: channelColumnWidth)
                        .background(Color.black.opacity(0.32))

                        Divider()

                        // Scrollable timeline grid
                        ScrollView(.horizontal, showsIndicators: true) {
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    timeAxisHeader
                                    ForEach(guideChannels) { channel in
                                        programmeRow(for: channel)
                                    }
                                }
                                nowLine
                            }
                            .frame(width: timelineWidth)
                        }
                    }
                }
            }
        }
        .popover(
            isPresented: Binding(
                get: { selectedProgram != nil },
                set: { if !$0 { selectedProgram = nil } }
            )
        ) {
            if let (channel, program) = selectedProgram {
                programDetailPopover(channel: channel, program: program)
            }
        }
    }

    private var guideToolbar: some View {
        HStack(spacing: 12) {
            Text("TV Guide")
                .font(.title3.weight(.semibold))
            Text("\(state.epgDatabase.totalProgramCount) programmes")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                hourOffset -= 3
            } label: {
                Image(systemName: "chevron.left")
            }
            Button("Now") {
                hourOffset = 0
            }
            Button {
                hourOffset += 3
            } label: {
                Image(systemName: "chevron.right")
            }
            Button {
                state.startEPGSync()
            } label: {
                Label("Refresh EPG", systemImage: "arrow.clockwise")
            }
            .disabled(state.isSyncingEPG)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var timeAxisHeader: some View {
        HStack(spacing: 0) {
            ForEach(0..<(windowHours * 2), id: \.self) { slot in
                let slotDate = windowStart.addingTimeInterval(TimeInterval(slot * 1800))
                Text(formatSlot(slotDate))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 30 * pixelsPerMinute, alignment: .leading)
                    .padding(.leading, 8)
            }
        }
        .frame(height: 34)
        .background(Color.white.opacity(0.04))
    }

    private func channelCell(_ channel: LiveChannel) -> some View {
        HStack(spacing: 8) {
            CachedImageView(url: channel.logoURL, fallbackText: channel.initials, cornerRadius: 5)
                .frame(width: 32, height: 32)
            Text(channel.name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
            Spacer(minLength: 0)
            if state.isFavorite(channel.id) {
                Image(systemName: "star.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.yellow)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: channelColumnWidth, height: rowHeight)
        .overlay(Divider(), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture {
            state.selectedSection = .liveTV
            state.playLiveChannel(channel)
        }
        .contextMenu {
            Button {
                state.selectedSection = .liveTV
                state.playLiveChannel(channel)
            } label: {
                Label("Watch Live", systemImage: "play.fill")
            }
            Button {
                state.openInExternalPlayer(channel.asPlayableItem())
            } label: {
                Label("Open in External Player", systemImage: "arrow.up.right.square")
            }
            Divider()
            Button {
                state.toggleFavorite(channel.id)
            } label: {
                Label(
                    state.isFavorite(channel.id) ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: state.isFavorite(channel.id) ? "star.slash" : "star"
                )
            }
            PlaylistContextMenu(item: channel.asPlayableItem())
        }
    }

    private func programmeRow(for channel: LiveChannel) -> some View {
        let items = state.epgDatabase.programs(for: channel, from: windowStart, to: windowEnd)

        return ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color.clear)
                .frame(width: timelineWidth, height: rowHeight)
                .overlay(Divider(), alignment: .bottom)

            ForEach(items) { program in
                let clampedStart = max(program.start, windowStart)
                let clampedEnd = min(program.end, windowEnd)
                let x = CGFloat(clampedStart.timeIntervalSince(windowStart) / 60) * pixelsPerMinute
                let width = max(24, CGFloat(clampedEnd.timeIntervalSince(clampedStart) / 60) * pixelsPerMinute - 3)
                let live = program.isLive()

                VStack(alignment: .leading, spacing: 2) {
                    Text(program.title)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    if let sub = program.subtitle ?? program.description {
                        Text(sub)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(width: width, height: rowHeight - 8, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(live ? Color.accentColor.opacity(0.28) : Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(live ? Color.accentColor.opacity(0.6) : Color.white.opacity(0.08))
                )
                .offset(x: x + 1)
                .contentShape(Rectangle())
                .onTapGesture {
                    selectedProgram = (channel, program)
                }
            }
        }
        .frame(width: timelineWidth, height: rowHeight)
    }

    @ViewBuilder
    private var nowLine: some View {
        let now = Date()
        if now >= windowStart && now <= windowEnd {
            let x = CGFloat(now.timeIntervalSince(windowStart) / 60) * pixelsPerMinute
            Rectangle()
                .fill(Color.red)
                .frame(width: 2)
                .offset(x: x)
        }
    }

    private func programDetailPopover(channel: LiveChannel, program: EPGProgram) -> some View {
        let now = Date()
        let live = program.isLive(at: now)
        let catchup = program.hasEnded(at: now) && (program.hasArchive || channel.hasArchive)

        return VStack(alignment: .leading, spacing: 10) {
            Text(channel.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(program.title)
                .font(.headline)
            Text(formatRange(program))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            if let desc = program.description {
                Text(desc)
                    .font(.callout)
                    .foregroundStyle(.primary.opacity(0.88))
            }
            HStack {
                if live {
                    Button {
                        selectedProgram = nil
                        state.selectedSection = .liveTV
                        state.playLiveChannel(channel)
                    } label: {
                        Label("Watch Live", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                } else if catchup {
                    Button {
                        selectedProgram = nil
                        state.playCatchup(channel: channel, program: program)
                    } label: {
                        Label("Play Catch-up", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
                Button("Close") { selectedProgram = nil }
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 320)
    }

    private func formatSlot(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        return fmt.string(from: date)
    }

    private func formatRange(_ program: EPGProgram) -> String {
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        return "\(fmt.string(from: program.start)) – \(fmt.string(from: program.end)) (\(program.durationMinutes) min)"
    }
}
