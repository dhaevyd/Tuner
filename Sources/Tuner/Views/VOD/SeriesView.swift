import SwiftUI
import TunerCore

struct SeriesView: View {
    @Environment(AppState.self) private var state
    @State private var selectedSeries: VODSeries?
    @State private var playerSeason: Int = 1
    @State private var isLoadingDrawerEpisodes = false

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 18)
    ]

    var body: some View {
        @Bindable var bindable = state

        VStack(spacing: 0) {
            if state.isShowingSeriesPlayer && state.playerEngine.currentItem?.kind == .series {
                HSplitView {
                    seriesListPane
                        .frame(minWidth: 270, idealWidth: 320, maxWidth: 420)

                    VStack(spacing: 0) {
                        PlayerStageView(isCompact: false, surface: .inline)
                            .frame(minHeight: 320, maxHeight: .infinity)
                            .layoutPriority(1)

                        if let activeSeries = state.activeSeries {
                            Divider()
                            seriesEpisodesDrawer(for: activeSeries)
                                .frame(height: 196)
                                .task(id: activeSeries.id) {
                                    if state.activeSeriesDetails?.series.id != activeSeries.id {
                                        isLoadingDrawerEpisodes = true
                                        if let loaded = try? await state.fetchSeriesDetails(for: activeSeries) {
                                            state.activeSeriesDetails = loaded
                                            if let playingID = state.playerEngine.currentItem?.id,
                                               let matchEp = loaded.allEpisodes.first(where: { $0.id == playingID }) {
                                                playerSeason = matchEp.seasonNumber
                                            } else if let first = loaded.sortedSeasonNumbers.first {
                                                playerSeason = first
                                            }
                                        }
                                        isLoadingDrawerEpisodes = false
                                    } else if let details = state.activeSeriesDetails,
                                              let playingID = state.playerEngine.currentItem?.id,
                                              let matchEp = details.allEpisodes.first(where: { $0.id == playingID }) {
                                        playerSeason = matchEp.seasonNumber
                                    }
                                }
                        }
                    }
                    .frame(minWidth: 520)
                }
            } else {
                HStack {
                    Text(headerTitle)
                        .font(.title3.weight(.semibold))
                    Text("\(state.filteredSeries.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Sort", selection: $bindable.vodSortOrder) {
                        ForEach(VODSortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                Divider()

                if state.filteredSeries.isEmpty {
                    EmptyStateView(
                        systemImage: "rectangle.stack.badge.play",
                        title: state.series.isEmpty ? "No Series Found" : "No Matching Series",
                        message: state.series.isEmpty
                            ? "Refresh your Xtream account to load series."
                            : "Try a different search or category."
                    )
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if state.searchQuery.isEmpty && state.selectedSeriesCategoryID == nil && !state.continueWatchingEpisodes.isEmpty {
                                continueWatchingSection
                            }

                            LazyVGrid(columns: columns, spacing: 22) {
                                ForEach(state.filteredSeries) { show in
                                    seriesCard(show)
                                        .onTapGesture { selectedSeries = show }
                                }
                            }
                        }
                        .padding(20)
                    }
                }
            }
        }
        .overlay {
            if let show = selectedSeries {
                ZStack {
                    Color.black.opacity(0.58)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { selectedSeries = nil }

                    SeriesDetailSheet(series: show, onDismiss: { selectedSeries = nil })
                        .environment(state)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.65), radius: 28, y: 12)
                }
                .transition(.opacity)
                .onExitCommand { selectedSeries = nil }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: selectedSeries?.id)
    }

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Continue Watching")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(state.continueWatchingEpisodes.prefix(12), id: \.entry.id) { pair in
                        ZStack(alignment: .bottomLeading) {
                            CachedImageView(
                                url: pair.entry.item.artworkURL ?? pair.series?.coverURL,
                                fallbackText: pair.entry.item.title,
                                contentMode: .fill,
                                cornerRadius: 10
                            )
                            .frame(width: 220, height: 122)
                            .clipped()

                            LinearGradient(
                                colors: [.clear, .black.opacity(0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.white)
                                    Text(pair.entry.item.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                }
                                ProgressView(value: pair.entry.progress)
                                    .tint(.accentColor)
                            }
                            .padding(10)
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let show = pair.series {
                                state.activeSeries = show
                            }
                            state.playItem(pair.entry.item, resume: true)
                        }
                    }
                }
            }
        }
    }

    private func seriesCard(_ show: VODSeries) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                CachedImageView(
                    url: show.coverURL,
                    fallbackText: show.name,
                    contentMode: .fill,
                    cornerRadius: 10
                )
                .aspectRatio(2 / 3, contentMode: .fit)

                if let rating = show.rating, rating > 0 {
                    Text(String(format: "★ %.1f", rating))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(6)
                }
            }
            if let resumeEntry = state.bestResumableEpisode(for: show.id) {
                ProgressView(value: resumeEntry.progress)
                    .tint(.accentColor)
            }
            Text(show.name)
                .font(.callout.weight(.medium))
                .lineLimit(2)
            if let genre = show.genre {
                Text(genre)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }

    private var headerTitle: String {
        if let catID = state.selectedSeriesCategoryID,
           let name = state.seriesCategories.first(where: { $0.id == catID })?.name {
            return name
        }
        return "Series"
    }

    private var seriesListPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    state.closeInlineVODPlayer()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .help("Back to Series Grid")

                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text("\(state.filteredSeries.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            List {
                ForEach(state.filteredSeries) { show in
                    seriesListRow(show)
                        .contentShape(Rectangle())
                        .contextMenu {
                            if let resumeEntry = state.bestResumableEpisode(for: show.id) {
                                Button {
                                    state.activeSeries = show
                                    state.playItem(resumeEntry.item, resume: true)
                                } label: {
                                    Label("Resume \(resumeEntry.item.title)", systemImage: "play.fill")
                                }
                            }
                            Button {
                                selectedSeries = show
                            } label: {
                                Label("View Seasons & Details", systemImage: "info.circle")
                            }
                            Divider()
                            Button {
                                state.toggleFavorite(show.id)
                            } label: {
                                Label(
                                    state.isFavorite(show.id) ? "Remove from Favorites" : "Add to Favorites",
                                    systemImage: state.isFavorite(show.id) ? "star.slash" : "star"
                                )
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(state.activeSeries?.id == show.id ? Color.accentColor.opacity(0.22) : Color.clear)
                                .padding(.horizontal, 4)
                        )
                }
            }
            .listStyle(.plain)
        }
        .background(Color.black.opacity(0.18))
    }

    private func seriesListRow(_ show: VODSeries) -> some View {
        let selected = state.activeSeries?.id == show.id
        let resumeEntry = state.bestResumableEpisode(for: show.id)

        return HStack(spacing: 10) {
            CachedImageView(url: show.coverURL, fallbackText: show.name, contentMode: .fill, cornerRadius: 5)
                .frame(width: 32, height: 46)

            VStack(alignment: .leading, spacing: 2) {
                Text(show.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let rating = show.rating, rating > 0 {
                        Text(String(format: "★ %.1f", rating))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.yellow)
                    }
                    if let genre = show.genre {
                        Text(genre)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if let resumeEntry {
                    ProgressView(value: resumeEntry.progress)
                        .tint(.accentColor)
                }
            }

            Spacer(minLength: 4)

            Button {
                state.toggleFavorite(show.id)
            } label: {
                Image(systemName: state.isFavorite(show.id) ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(state.isFavorite(show.id) ? .yellow : .secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            if state.activeSeries?.id != show.id {
                // Changing the series ends the previous episode before loading
                // the new show's season and episode list.
                state.stopPlayback()
                state.activeSeries = show
                state.activeSeriesDetails = nil
            }
            selectedSeries = show
        }
    }

    private func seriesEpisodesDrawer(for series: VODSeries) -> some View {
        let details = state.activeSeriesDetails?.series.id == series.id ? state.activeSeriesDetails : nil
        let seasons = details?.sortedSeasonNumbers ?? []
        let episodes = details?.seasons[playerSeason] ?? []

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                CachedImageView(url: series.coverURL, fallbackText: series.name, contentMode: .fill, cornerRadius: 6)
                    .frame(width: 24, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(series.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(series.categoryName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if !seasons.isEmpty {
                    Picker("Season", selection: $playerSeason) {
                        ForEach(seasons, id: \.self) { season in
                            Text("S\(season)").tag(season)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                }

                if isLoadingDrawerEpisodes {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            if episodes.isEmpty && !isLoadingDrawerEpisodes {
                Text("No episodes loaded for this season.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .frame(maxHeight: .infinity, alignment: .center)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(episodes) { episode in
                                episodeDrawerCard(episode, series: series)
                                    .id(episode.id)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                    }
                    .onAppear {
                        scrollToActiveEpisode(proxy: proxy, details: details)
                    }
                    .onChange(of: state.playerEngine.currentItem?.id) { _, _ in
                        scrollToActiveEpisode(proxy: proxy, details: details)
                    }
                    .onChange(of: state.isPlayerFullscreen) { _, isFS in
                        if !isFS {
                            scrollToActiveEpisode(proxy: proxy, details: details)
                        }
                    }
                }
            }
        }
        .background(Color.black.opacity(0.28))
    }

    private func scrollToActiveEpisode(proxy: ScrollViewProxy, details: VODSeriesDetails?) {
        let activeID = state.playerEngine.currentItem?.id ?? state.lastActiveEpisodeID
        guard let activeID, let details,
              let match = details.allEpisodes.first(where: { $0.id == activeID }) else { return }
        if playerSeason != match.seasonNumber {
            playerSeason = match.seasonNumber
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(activeID, anchor: .center)
            }
        }
    }

    private func episodeDrawerCard(_ episode: VODEpisode, series: VODSeries) -> some View {
        let isPlaying = state.playerEngine.currentItem?.id == episode.id ||
            (state.playerEngine.currentItem == nil && state.lastActiveEpisodeID == episode.id)
        let entry = state.historyEntry(for: episode.id)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if isPlaying {
                    Text("PLAYING")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                } else {
                    Text(episode.codeLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 0)
                if let dur = episode.duration {
                    Text(dur)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Text(episode.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)

            if let plot = episode.plot {
                Text(plot)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Spacer(minLength: 0)
            }

            if let entry, entry.canResume {
                ProgressView(value: entry.progress)
                    .tint(.accentColor)
            }
        }
        .padding(10)
        .frame(width: 220, height: 112, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isPlaying ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isPlaying ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.08))
        )
        .contentShape(Rectangle())
        .onTapGesture {
            let item = episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id)
            state.playItem(item, resume: true)
        }
        .contextMenu {
            Button(entry?.canResume == true ? "Resume Episode" : "Play Episode") {
                state.playItem(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id), resume: true)
            }
            if entry?.canResume == true {
                Button("Start Over") {
                    state.playItem(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id), resume: false)
                }
            }
            Button("Open in External Player") {
                state.openInExternalPlayer(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id))
            }
            Divider()
            PlaylistContextMenu(item: episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id))
        }
    }
}

struct SeriesDetailSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let series: VODSeries
    var onDismiss: (() -> Void)? = nil

    @State private var details: VODSeriesDetails?
    @State private var selectedSeason: Int = 1
    @State private var isLoading = true
    @State private var loadError: String?

    private func closeSheet() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                CachedImageView(
                    url: series.coverURL,
                    fallbackText: series.name,
                    contentMode: .fill,
                    cornerRadius: 10
                )
                .frame(width: 112, height: 168)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(series.name)
                            .font(.title2.bold())
                        Spacer()
                        Button {
                            state.toggleFavorite(series.id)
                        } label: {
                            Image(systemName: state.isFavorite(series.id) ? "star.fill" : "star")
                                .foregroundStyle(state.isFavorite(series.id) ? .yellow : .secondary)
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 8) {
                        if let date = series.releaseDate {
                            Text(date).font(.caption).foregroundStyle(.secondary)
                        }
                        if let genre = series.genre {
                            Text(genre).font(.caption).foregroundStyle(.secondary)
                        }
                        if let rating = series.rating, rating > 0 {
                            Text(String(format: "★ %.1f", rating))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.yellow)
                        }
                    }

                    if let plot = series.plot {
                        Text(plot)
                            .font(.callout)
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineLimit(4)
                    }
                    if let cast = series.cast {
                        Text("Cast: \(cast)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let resumeEntry = state.bestResumableEpisode(for: series.id) {
                        Button {
                            state.playItem(resumeEntry.item, resume: true)
                            closeSheet()
                        } label: {
                            Label("Resume \(resumeEntry.item.title)", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            Divider()

            if isLoading {
                HStack {
                    Spacer()
                    ProgressView("Loading episodes…")
                    Spacer()
                }
                .padding(.vertical, 40)
            } else if let loadError {
                Text(loadError)
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if let details, !details.sortedSeasonNumbers.isEmpty {
                Picker("Season", selection: $selectedSeason) {
                    ForEach(details.sortedSeasonNumbers, id: \.self) { season in
                        Text("Season \(season)").tag(season)
                    }
                }
                .pickerStyle(.segmented)

                List(details.seasons[selectedSeason] ?? []) { episode in
                    episodeRow(episode)
                }
                .listStyle(.plain)
            } else {
                Text("No episodes available.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .frame(width: 720, height: 540)
        .task {
            do {
                let loaded = try await state.fetchSeriesDetails(for: series)
                details = loaded
                state.activeSeries = series
                state.activeSeriesDetails = loaded
                if let first = loaded.sortedSeasonNumbers.first {
                    selectedSeason = first
                }
            } catch {
                loadError = error.localizedDescription
            }
            isLoading = false
        }
    }

    private func episodeRow(_ episode: VODEpisode) -> some View {
        let entry = state.historyEntry(for: episode.id)

        return HStack(spacing: 12) {
            CachedImageView(
                url: episode.thumbnailURL ?? series.coverURL,
                fallbackText: episode.codeLabel,
                contentMode: .fill,
                cornerRadius: 6
            )
            .frame(width: 96, height: 56)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(episode.codeLabel)
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(Color.accentColor)
                    Text(episode.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
                if let plot = episode.plot {
                    Text(plot)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let entry, entry.canResume {
                    ProgressView(value: entry.progress)
                        .tint(.accentColor)
                        .frame(maxWidth: 180)
                }
            }

            Spacer()

            if let dur = episode.duration {
                Text(dur)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            let epItem = episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id)
            let dlEntry = state.downloadManager.downloadEntry(for: episode.id)
            Button {
                if dlEntry?.status == .downloading {
                    state.downloadManager.cancelDownload(id: episode.id)
                } else if dlEntry?.status == .completed {
                    state.selectedSection = .downloads
                    closeSheet()
                } else {
                    state.downloadManager.startDownload(item: epItem)
                    state.bannerMessage = "Downloading \(epItem.title)…"
                }
            } label: {
                if dlEntry?.status == .downloading {
                    ProgressView(value: dlEntry?.progress ?? 0)
                        .frame(width: 24)
                } else if dlEntry?.status == .completed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Image(systemName: "arrow.down.circle")
                }
            }
            .buttonStyle(.bordered)
            .help(dlEntry?.status == .completed ? "Downloaded" : "Download Episode")

            Button {
                state.playItem(epItem, resume: true)
                closeSheet()
            } label: {
                if let entry, entry.canResume {
                    Label("Resume", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.accentColor)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button(entry?.canResume == true ? "Resume Episode" : "Play Episode") {
                state.playItem(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id), resume: true)
                closeSheet()
            }
            if entry?.canResume == true {
                Button("Start Over") {
                    state.playItem(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id), resume: false)
                    closeSheet()
                }
            }
            Button("Open in External Player") {
                state.openInExternalPlayer(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id))
            }
            Divider()
            PlaylistContextMenu(item: episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id))
        }
    }
}
