import SwiftUI
import TunerCore

struct SeriesView: View {
    @Environment(AppState.self) private var state

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 18)
    ]
    @State private var scrollID: String?
    private var isShowingPlayer: Bool {
        state.isShowingSeriesPlayer && state.playerEngine.currentItem?.kind == .series
    }
    private var gridFilterKey: String {
        "\(state.selectedSeriesCategoryID ?? "")|\(state.seriesFilterQuery)|\(state.seriesSortOrder.rawValue)"
    }

    var body: some View {
        ZStack {
            gridContent
                .opacity(isShowingPlayer ? 0 : 1)
                .allowsHitTesting(!isShowingPlayer)
                .accessibilityHidden(isShowingPlayer)

            if isShowingPlayer {
                HSplitView {
                    seriesListPane
                        .frame(minWidth: 270, idealWidth: 320, maxWidth: 420)

                    VStack(spacing: 0) {
                        PlayerStageView(isCompact: false, surface: .inline)
                            .frame(minHeight: 320, maxHeight: .infinity)
                            .layoutPriority(1)

                        if let playingSeries = state.playingSeries {
                            Divider()
                            SeriesEpisodesDrawer(series: playingSeries)
                                .id(playingSeries.id)
                                .frame(height: 196)
                        }
                    }
                    .frame(minWidth: 520)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: gridFilterKey) { _, _ in
            scrollID = nil
            state.seriesScrollAnchorID = nil
        }
        .overlay {
            if let show = state.selectedSeries {
                ZStack {
                    Color.black.opacity(0.58)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { state.selectedSeries = nil }

                    SeriesDetailSheet(series: show, onDismiss: { state.selectedSeries = nil })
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
                .onExitCommand { state.selectedSeries = nil }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: state.selectedSeries?.id)
    }

    @ViewBuilder
    private var gridContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text(headerTitle)
                    .font(.title3.weight(.semibold))
                Text("\(state.filteredSeries.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Sort", selection: seriesSortBinding) {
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
                switch state.catalogSectionState(for: .series) {
                case .loading:
                    CatalogSkeletonGrid(columns: columns)
                case .failed(let message):
                    EmptyStateView(
                        systemImage: "exclamationmark.triangle",
                        title: "Couldn't Load Series",
                        message: message,
                        actionTitle: "Retry",
                        action: { Task { await state.syncActiveAccount(includeEPG: false) } }
                    )
                case .ready, .empty:
                    EmptyStateView(
                        systemImage: "rectangle.stack.badge.play",
                        title: state.series.isEmpty ? "No Series Found" : "No Matching Series",
                        message: state.series.isEmpty
                            ? "Refresh your Xtream account to load series."
                            : "Try a different search or category.",
                        actionTitle: state.series.isEmpty ? "Sync Now" : nil,
                        action: state.series.isEmpty ? { Task { await state.syncActiveAccount() } } : nil
                    )
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            SeriesContinueWatchingSection()

                            LazyVGrid(columns: columns, spacing: 22) {
                                ForEach(state.filteredSeries) { show in
                                    SeriesCard(show: show)
                                        .id(show.id)
                                        .onTapGesture { state.selectedSeries = show }
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .padding(20)
                    }
                    .scrollPosition(id: $scrollID)
                    .onAppear {
                        restoreScrollPosition(proxy: proxy)
                    }
                    .onChange(of: scrollID) { _, newValue in
                        if state.seriesScrollAnchorID != newValue {
                            state.seriesScrollAnchorID = newValue
                        }
                    }
                }
            }
        }
    }

    private func restoreScrollPosition(proxy: ScrollViewProxy) {
        guard let target = scrollID ?? state.seriesScrollAnchorID else { return }
        DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { proxy.scrollTo(target, anchor: .top) }
    }
    private var seriesSortBinding: Binding<VODSortOrder> {
        Binding(get: { state.seriesSortOrder }, set: { state.seriesSortOrder = $0 })
    }

    private var headerTitle: String {
        if let catID = state.selectedSeriesCategoryID,
           let name = state.seriesCategoryName(for: catID) {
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
                    SeriesListRow(show: show)
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(state.playingSeries?.id == show.id ? Color.accentColor.opacity(0.22) : Color.clear)
                                .padding(.horizontal, 4)
                        )
                }
            }
            .listStyle(.plain)
        }
        .background(Color.black.opacity(0.18))
    }
}

private struct SeriesContinueWatchingSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let pairs = state.continueWatchingEpisodes
        if state.seriesFilterQuery.isEmpty && state.selectedSeriesCategoryID == nil && !pairs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Continue Watching")
                    .font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(pairs.prefix(12), id: \.entry.id) { pair in
                            SeriesContinueWatchingCard(entryItem: pair.entry.item, series: pair.series)
                        }
                    }
                }
            }
        }
    }
}

private struct SeriesContinueWatchingCard: View {
    @Environment(AppState.self) private var state
    let entryItem: PlayableItem
    let series: VODSeries?

    var body: some View {
        let entry = state.historyEntry(for: entryItem.id)

        ZStack(alignment: .bottomLeading) {
            CachedImageView(
                url: entryItem.artworkURL ?? series?.coverURL,
                fallbackText: entryItem.title,
                contentMode: .fill,
                cornerRadius: 10,
                targetSize: CGSize(width: 220, height: 122)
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
                    Text(entryItem.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                ProgressView(value: entry?.progress ?? 0)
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
            state.playItem(entryItem, resume: true, series: series)
        }
    }
}

private struct SeriesCard: View {
    @Environment(AppState.self) private var state
    let show: VODSeries

    var body: some View {
        let resumeEntry = state.bestResumableEpisode(for: show.id)

        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                CachedImageView(
                    url: show.coverURL,
                    fallbackText: show.name,
                    contentMode: .fill,
                    cornerRadius: 10,
                    targetSize: CGSize(width: 190, height: 285)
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
            if let resumeEntry {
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
}

private struct SeriesListRow: View {
    @Environment(AppState.self) private var state
    let show: VODSeries

    var body: some View {
        let selected = state.playingSeries?.id == show.id
        let resumeEntry = state.bestResumableEpisode(for: show.id)
        let isFavorite = state.isFavorite(show.id)

        HStack(spacing: 10) {
            CachedImageView(
                url: show.coverURL,
                fallbackText: show.name,
                contentMode: .fill,
                cornerRadius: 5,
                targetSize: CGSize(width: 32, height: 46)
            )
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
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(isFavorite ? .yellow : .secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            // Browsing another show must not interrupt the one that is playing.
            state.selectedSeries = show
        }
        .contextMenu {
            if let resumeEntry {
                Button {
                    state.playItem(resumeEntry.item, resume: true, series: show)
                } label: {
                    Label("Resume \(resumeEntry.item.title)", systemImage: "play.fill")
                }
            }
            Button {
                state.selectedSeries = show
            } label: {
                Label("View Seasons & Details", systemImage: "info.circle")
            }
            Divider()
            Button {
                state.toggleFavorite(show.id)
            } label: {
                Label(
                    isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFavorite ? "star.slash" : "star"
                )
            }
        }
    }
}

private struct DrawerLoadRequest: Equatable {
    let seriesID: String
    let retryToken: Int
}

private struct SeriesEpisodesDrawer: View {
    @Environment(AppState.self) private var state
    let series: VODSeries

    @State private var playerSeason: Int = 1
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var retryToken = 0

    var body: some View {
        let details = state.playingSeriesDetails?.series.id == series.id ? state.playingSeriesDetails : nil
        let seasons = details?.sortedSeasonNumbers ?? []
        let episodes = details?.seasons[playerSeason] ?? []

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                CachedImageView(
                    url: series.coverURL,
                    fallbackText: series.name,
                    contentMode: .fill,
                    cornerRadius: 6,
                    targetSize: CGSize(width: 24, height: 34)
                )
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

                if isLoading {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            if let loadError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Button("Retry") {
                        retryToken += 1
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .frame(maxHeight: .infinity, alignment: .center)
            } else if episodes.isEmpty && !isLoading {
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
                                EpisodeDrawerCard(episode: episode, series: series)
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
        .task(id: DrawerLoadRequest(seriesID: series.id, retryToken: retryToken)) {
            await loadDetails()
        }
    }

    private func loadDetails() async {
        let seriesID = series.id
        if state.playingSeriesDetails?.series.id == seriesID,
           let loaded = state.playingSeriesDetails {
            loadError = nil
            isLoading = false
            syncPlayerSeason(from: loaded)
            return
        }
        loadError = nil
        isLoading = true
        do {
            let loaded = try await state.fetchSeriesDetails(for: series)
            guard !Task.isCancelled, state.playingSeries?.id == seriesID else { return }
            state.loadPlayingSeriesDetails(loaded)
            syncPlayerSeason(from: loaded)
            loadError = nil
            isLoading = false
        } catch is CancellationError {
            guard !Task.isCancelled, state.playingSeries?.id == seriesID else { return }
            // The shared cache was cleared by a sync; offer Retry instead of spinning forever.
            loadError = "Loading was interrupted. Tap Retry."
            isLoading = false
        } catch {
            guard !Task.isCancelled, state.playingSeries?.id == seriesID else { return }
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    private func syncPlayerSeason(from details: VODSeriesDetails) {
        if let playingID = state.playerEngine.currentItem?.id,
           let match = details.allEpisodes.first(where: { $0.id == playingID }) {
            playerSeason = match.seasonNumber
        } else if let first = details.sortedSeasonNumbers.first {
            playerSeason = first
        }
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
}

private struct EpisodeDrawerCard: View {
    @Environment(AppState.self) private var state
    let episode: VODEpisode
    let series: VODSeries

    var body: some View {
        let isPlaying = state.playerEngine.currentItem?.id == episode.id ||
            (state.playerEngine.currentItem == nil && state.lastActiveEpisodeID == episode.id)
        let entry = state.historyEntry(for: episode.id)
        let details = state.playingSeriesDetails?.series.id == series.id ? state.playingSeriesDetails : nil

        VStack(alignment: .leading, spacing: 5) {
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
            state.playEpisode(episode, in: series, details: details, resume: true)
        }
        .contextMenu {
            Button(entry?.canResume == true ? "Resume Episode" : "Play Episode") {
                state.playEpisode(episode, in: series, details: details, resume: true)
            }
            if entry?.canResume == true {
                Button("Start Over") {
                    state.playEpisode(episode, in: series, details: details, resume: false)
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
    @State private var retryToken = 0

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
                    cornerRadius: 10,
                    targetSize: CGSize(width: 112, height: 168)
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
                            state.playItem(resumeEntry.item, resume: true, series: series, details: details)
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
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { _ in
                            Text("Season 1")
                                .font(.caption.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                    }
                    .redacted(reason: .placeholder)

                    List {
                        ForEach(0..<6, id: \.self) { _ in
                            PlaceholderEpisodeDetailRow()
                        }
                    }
                    .listStyle(.plain)
                }
                .accessibilityHidden(true)
            } else if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.yellow)
                    Text("Couldn't Load Episodes")
                        .font(.headline)
                    Text(loadError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Button("Retry") {
                        retryToken += 1
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let details, !details.sortedSeasonNumbers.isEmpty {
                Picker("Season", selection: $selectedSeason) {
                    ForEach(details.sortedSeasonNumbers, id: \.self) { season in
                        Text("Season \(season)").tag(season)
                    }
                }
                .pickerStyle(.segmented)

                List(details.seasons[selectedSeason] ?? []) { episode in
                    EpisodeDetailRow(
                        episode: episode,
                        series: series,
                        details: details,
                        onClose: { closeSheet() }
                    )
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
        .task(id: "\(series.id)-\(retryToken)") {
            await loadDetails()
        }
    }

    private func loadDetails() async {
        isLoading = true
        loadError = nil
        do {
            let loaded = try await state.fetchSeriesDetails(for: series)
            guard !Task.isCancelled else { return }
            details = loaded
            if let first = loaded.sortedSeasonNumbers.first {
                selectedSeason = first
            }
        } catch is CancellationError {
            guard !Task.isCancelled else { return }
            loadError = "Loading was interrupted. Tap Retry."
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        guard !Task.isCancelled else { return }
        isLoading = false
    }
}

private struct PlaceholderEpisodeDetailRow: View {
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .frame(width: 96, height: 56)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("S1 E1")
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(Color.accentColor)
                    Text("Episode title placeholder")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
                Text("A short placeholder description for this episode so the loaded row keeps the same height and layout.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .redacted(reason: .placeholder)

            Spacer()

            Text("00:00")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .redacted(reason: .placeholder)

            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .frame(width: 28, height: 24)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .frame(width: 62, height: 28)
        }
        .padding(.vertical, 4)
    }
}

private struct EpisodeDetailRow: View {
    @Environment(AppState.self) private var state
    let episode: VODEpisode
    let series: VODSeries
    let details: VODSeriesDetails?
    let onClose: () -> Void

    var body: some View {
        let entry = state.historyEntry(for: episode.id)
        let epItem = episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL, seriesID: series.id)
        let dlEntry = state.downloadManager.downloadEntry(for: episode.id)

        HStack(spacing: 12) {
            CachedImageView(
                url: episode.thumbnailURL ?? series.coverURL,
                fallbackText: episode.codeLabel,
                contentMode: .fill,
                cornerRadius: 6,
                targetSize: CGSize(width: 96, height: 56)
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

            Button {
                if dlEntry?.status == .downloading {
                    state.downloadManager.cancelDownload(id: episode.id)
                } else if dlEntry?.status == .completed {
                    state.selectedSection = .downloads
                    onClose()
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
                state.playEpisode(episode, in: series, details: details, resume: true)
                onClose()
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
                state.playEpisode(episode, in: series, details: details, resume: true)
                onClose()
            }
            if entry?.canResume == true {
                Button("Start Over") {
                    state.playEpisode(episode, in: series, details: details, resume: false)
                    onClose()
                }
            }
            Button("Open in External Player") {
                state.openInExternalPlayer(epItem)
            }
            Divider()
            PlaylistContextMenu(item: epItem)
        }
    }
}
