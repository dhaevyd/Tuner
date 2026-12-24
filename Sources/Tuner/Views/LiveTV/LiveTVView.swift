import SwiftUI
import TunerCore

struct LiveTVView: View {
    @Environment(AppState.self) private var state
    @State private var activeSchedule: [EPGProgram] = []
    @State private var isLoadingSchedule = false

    private var favoritesOnlyBinding: Binding<Bool> {
        Binding(
            get: { state.showFavoritesOnly },
            set: { state.showFavoritesOnly = $0 }
        )
    }

    var body: some View {
        HSplitView {
            channelListPane
                .frame(minWidth: 270, idealWidth: 320, maxWidth: 420)

            playerAndSchedulePane
                .frame(minWidth: 520)
        }
    }

    private var channelListPane: some View {
        let channels = state.displayedLiveChannels

        return VStack(spacing: 0) {
            HStack {
                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Toggle(isOn: favoritesOnlyBinding) {
                    Image(systemName: state.showFavoritesOnly ? "star.fill" : "star")
                        .foregroundStyle(state.showFavoritesOnly ? .yellow : .secondary)
                }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .help("Favorites only")
                Text("\(channels.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if channels.isEmpty {
                switch state.catalogSectionState(for: .channels) {
                case .loading:
                    CatalogLoadingView(
                        status: state.syncStatusText,
                        stages: state.syncStageStates
                    )
                case .failed(let message):
                    EmptyStateView(
                        systemImage: "exclamationmark.triangle",
                        title: "Couldn't Load Channels",
                        message: message,
                        actionTitle: "Retry",
                        action: { Task { await state.syncActiveAccount(includeEPG: false) } }
                    )
                case .ready, .empty:
                    EmptyStateView(
                        systemImage: "tv.slash",
                        title: state.liveChannels.isEmpty ? "No Channels Loaded" : "No Matching Channels",
                        message: state.liveChannels.isEmpty
                            ? "Refresh your Xtream Codes account to fetch live channels."
                            : "Try clearing your search or category filter.",
                        actionTitle: state.liveChannels.isEmpty ? "Sync Now" : nil,
                        action: state.liveChannels.isEmpty ? { Task { await state.syncActiveAccount() } } : nil
                    )
                }
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(channels) { channel in
                            LiveChannelRow(channel: channel)
                                .id(channel.id)
                                .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                                .listRowBackground(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isSelected(channel) ? Color.accentColor.opacity(0.22) : Color.clear)
                                        .padding(.horizontal, 4)
                                )
                        }
                    }
                    .listStyle(.plain)
                    .onAppear {
                        scrollToSelectedChannel(proxy: proxy)
                    }
                    .onChange(of: state.selectedLiveChannelID) { _, _ in
                        scrollToSelectedChannel(proxy: proxy)
                    }
                }
            }
        }
        .background(Color.black.opacity(0.18))
    }

    private func scrollToSelectedChannel(proxy: ScrollViewProxy) {
        guard let id = state.selectedLiveChannelID ?? state.playerEngine.currentItem?.liveChannel?.id else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(id, anchor: .center)
            }
        }
    }

    private var playerAndSchedulePane: some View {
        VStack(spacing: 0) {
            PlayerStageView(isCompact: false, surface: .inline)
                .frame(minHeight: 320, maxHeight: .infinity)
                .layoutPriority(1)

            if let channel = state.selectedLiveChannel ?? state.playerEngine.currentItem?.liveChannel {
                Divider()
                scheduleDrawer(for: channel)
                    .frame(height: 190)
                    .task(id: channel.id) {
                        isLoadingSchedule = true
                        activeSchedule = await state.loadFullChannelSchedule(for: channel)
                        isLoadingSchedule = false
                    }
            }
        }
    }

    private func scheduleDrawer(for channel: LiveChannel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                CachedImageView(
                    url: channel.logoURL,
                    fallbackText: channel.initials,
                    cornerRadius: 6,
                    targetSize: CGSize(width: 28, height: 28)
                )
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(channel.name)
                        .font(.subheadline.weight(.semibold))
                    Text(channel.categoryName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if channel.hasArchive {
                    Label("\(channel.archiveDays)d Catch-up", systemImage: "clock.arrow.circlepath")
                        .font(.caption2)
                        .foregroundStyle(.indigo)
                }
                if isLoadingSchedule {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            if activeSchedule.isEmpty && !isLoadingSchedule {
                Text("No EPG schedule reported for this channel.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .frame(maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(activeSchedule.prefix(24)) { program in
                            programCard(program, channel: channel)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
        .background(Color.black.opacity(0.28))
    }

    private func programCard(_ program: EPGProgram, channel: LiveChannel) -> some View {
        let now = Date()
        let live = program.isLive(at: now)
        let catchupEligible = program.hasEnded(at: now) && (program.hasArchive || channel.hasArchive)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if live {
                    Text("ON NOW")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.red, in: Capsule())
                } else if catchupEligible {
                    Label("WATCH", systemImage: "play.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.indigo, in: Capsule())
                }
                Text(timeRange(program))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Text(program.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)

            if let desc = program.description {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Spacer(minLength: 0)
            }

            if live {
                ProgressView(value: program.progress(at: now))
                    .tint(.accentColor)
            }
        }
        .padding(10)
        .frame(width: 220, height: 112, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(live ? Color.accentColor.opacity(0.16) : Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(live ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.08))
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if live {
                state.playLiveChannel(channel)
            } else if catchupEligible {
                state.playCatchup(channel: channel, program: program)
            }
        }
    }

    private var headerTitle: String {
        if let catID = state.selectedLiveCategoryID,
           let name = state.liveCategoryName(for: catID) {
            return name
        }
        return "All Channels"
    }

    private func isSelected(_ channel: LiveChannel) -> Bool {
        state.selectedLiveChannelID == channel.id || state.playerEngine.currentItem?.id == channel.id
    }

    private func timeRange(_ program: EPGProgram) -> String {
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        return "\(fmt.string(from: program.start))–\(fmt.string(from: program.end))"
    }
}

private struct LiveChannelRow: View {
    @Environment(AppState.self) private var state
    let channel: LiveChannel

    var body: some View {
        let nowNext = state.nowNext(for: channel)
        let selected = state.selectedLiveChannelID == channel.id || state.playerEngine.currentItem?.id == channel.id
        let isFavorite = state.isFavorite(channel.id)

        HStack(spacing: 10) {
            if state.settings.showChannelNumbers, let num = channel.channelNumber {
                Text("\(num)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: 28, alignment: .trailing)
            }

            CachedImageView(
                url: channel.logoURL,
                fallbackText: channel.initials,
                cornerRadius: 6,
                targetSize: CGSize(width: 38, height: 38)
            )
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(channel.name)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                    if channel.hasArchive {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 9))
                            .foregroundStyle(.indigo)
                            .help("Catch-up archive (\(channel.archiveDays)d)")
                    }
                }

                if let now = nowNext.now {
                    Text(now.title)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.12))
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: geo.size.width * now.progress())
                        }
                    }
                    .frame(height: 2.5)
                } else {
                    Text(channel.categoryName)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button {
                state.toggleFavorite(channel.id)
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(isFavorite ? .yellow : .secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            state.playLiveChannel(channel)
        }
        .contextMenu {
            Button {
                state.playLiveChannel(channel)
            } label: {
                Label("Play", systemImage: "play.fill")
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
                    isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFavorite ? "star.slash" : "star"
                )
            }
            PlaylistContextMenu(item: channel.asPlayableItem())
        }
    }
}
