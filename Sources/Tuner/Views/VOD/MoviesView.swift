import SwiftUI
import TunerCore

struct MoviesView: View {
    @Environment(AppState.self) private var state

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 18)
    ]
    @State private var scrollID: String?

    private var isShowingPlayer: Bool {
        state.isShowingMoviePlayer && state.playerEngine.currentItem?.kind == .movie
    }

    private var gridFilterKey: String {
        "\(state.selectedMovieCategoryID ?? "")|\(state.moviesFilterQuery)|\(state.moviesSortOrder.rawValue)"
    }

    var body: some View {
        ZStack {
            gridContent
                .opacity(isShowingPlayer ? 0 : 1)
                .allowsHitTesting(!isShowingPlayer)
                .accessibilityHidden(isShowingPlayer)

            if isShowingPlayer {
                HSplitView {
                    movieListPane
                        .frame(minWidth: 270, idealWidth: 320, maxWidth: 420)

                    PlayerStageView(isCompact: false, surface: .inline)
                        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: gridFilterKey) { _, _ in
            scrollID = nil
            state.moviesScrollAnchorID = nil
        }
        .overlay {
            if let movie = state.selectedMovie {
                ZStack {
                    Color.black.opacity(0.58)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { state.selectedMovie = nil }

                    MovieDetailSheet(movie: movie, onDismiss: { state.selectedMovie = nil })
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
                .onExitCommand { state.selectedMovie = nil }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: state.selectedMovie?.id)
    }

    @ViewBuilder
    private var gridContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text(headerTitle)
                    .font(.title3.weight(.semibold))
                Text("\(state.filteredMovies.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Sort", selection: moviesSortBinding) {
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

            if state.filteredMovies.isEmpty {
                switch state.catalogSectionState(for: .movies) {
                case .loading:
                    CatalogSkeletonGrid(columns: columns)
                case .failed(let message):
                    EmptyStateView(
                        systemImage: "exclamationmark.triangle",
                        title: "Couldn't Load Movies",
                        message: message,
                        actionTitle: "Retry",
                        action: { Task { await state.syncActiveAccount(includeEPG: false) } }
                    )
                case .ready, .empty:
                    EmptyStateView(
                        systemImage: "film",
                        title: state.movies.isEmpty ? "No Movies Found" : "No Matching Movies",
                        message: state.movies.isEmpty
                            ? "Refresh your Xtream account to load VOD movies."
                            : "Try a different search or category.",
                        actionTitle: state.movies.isEmpty ? "Sync Now" : nil,
                        action: state.movies.isEmpty ? { Task { await state.syncActiveAccount() } } : nil
                    )
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            MoviesContinueWatchingSection()

                            LazyVGrid(columns: columns, spacing: 22) {
                                ForEach(state.filteredMovies) { movie in
                                    MovieCard(movie: movie)
                                        .id(movie.id)
                                        .onTapGesture { state.selectedMovie = movie }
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
                        if state.moviesScrollAnchorID != newValue {
                            state.moviesScrollAnchorID = newValue
                        }
                    }
                }
            }
        }
    }

    private func restoreScrollPosition(proxy: ScrollViewProxy) {
        guard let target = scrollID ?? state.moviesScrollAnchorID else { return }
        // Wait for the lazy grid to lay out before asking ScrollViewReader to jump.
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .top)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            proxy.scrollTo(target, anchor: .top)
        }
    }

    private var moviesSortBinding: Binding<VODSortOrder> {
        Binding(
            get: { state.moviesSortOrder },
            set: { state.moviesSortOrder = $0 }
        )
    }

    private var headerTitle: String {
        if let catID = state.selectedMovieCategoryID,
           let name = state.movieCategoryName(for: catID) {
            return name
        }
        return "Movies"
    }

    private var movieListPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    state.closeInlineVODPlayer()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .help("Back to Movies Grid")

                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text("\(state.filteredMovies.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            List {
                ForEach(state.filteredMovies) { movie in
                    MovieListRow(movie: movie)
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(state.playerEngine.currentItem?.id == movie.id ? Color.accentColor.opacity(0.22) : Color.clear)
                                .padding(.horizontal, 4)
                        )
                }
            }
            .listStyle(.plain)
        }
        .background(Color.black.opacity(0.18))
    }
}

private struct MoviesContinueWatchingSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let pairs = state.continueWatchingMovies
        if state.moviesFilterQuery.isEmpty && state.selectedMovieCategoryID == nil && !pairs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Continue Watching")
                    .font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(pairs.prefix(12), id: \.movie.id) { pair in
                            MovieContinueWatchingCard(movie: pair.movie)
                        }
                    }
                }
            }
        }
    }
}

private struct MovieContinueWatchingCard: View {
    @Environment(AppState.self) private var state
    let movie: VODMovie

    var body: some View {
        let entry = state.historyEntry(for: movie.id)

        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                CachedImageView(
                    url: movie.posterURL,
                    fallbackText: movie.name,
                    contentMode: .fill,
                    cornerRadius: 10,
                    targetSize: CGSize(width: 210, height: 118)
                )
                .frame(width: 210, height: 118)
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
                        Text(movie.name)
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
        }
        .contentShape(Rectangle())
        .onTapGesture {
            state.playItem(movie.asPlayableItem(), resume: true)
        }
    }
}

private struct MovieCard: View {
    @Environment(AppState.self) private var state
    let movie: VODMovie

    var body: some View {
        let entry = state.historyEntry(for: movie.id)
        let isFavorite = state.isFavorite(movie.id)

        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                CachedImageView(
                    url: movie.posterURL,
                    fallbackText: movie.name,
                    contentMode: .fill,
                    cornerRadius: 10,
                    targetSize: CGSize(width: 190, height: 285)
                )
                .aspectRatio(2 / 3, contentMode: .fit)

                if let rating = movie.rating, rating > 0 {
                    Text(String(format: "★ %.1f", rating))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(6)
                }
            }

            if let entry, entry.canResume {
                ProgressView(value: entry.progress)
                    .tint(.accentColor)
            }

            Text(movie.name)
                .font(.callout.weight(.medium))
                .lineLimit(2)

            HStack(spacing: 6) {
                if let year = movie.year {
                    Text(year)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(movie.containerExtension.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                state.playItem(movie.asPlayableItem(), resume: true)
            } label: {
                Label(entry?.canResume == true ? "Resume Movie" : "Play Movie", systemImage: "play.fill")
            }
            if entry?.canResume == true {
                Button {
                    state.playItem(movie.asPlayableItem(), resume: false)
                } label: {
                    Label("Start Over", systemImage: "arrow.counterclockwise")
                }
            }
            Button {
                state.openInExternalPlayer(movie.asPlayableItem())
            } label: {
                Label("Open in External Player", systemImage: "arrow.up.right.square")
            }
            Divider()
            Button {
                state.toggleFavorite(movie.id)
            } label: {
                Label(
                    isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFavorite ? "star.slash" : "star"
                )
            }
            PlaylistContextMenu(item: movie.asPlayableItem())
        }
    }
}

private struct MovieListRow: View {
    @Environment(AppState.self) private var state
    let movie: VODMovie

    var body: some View {
        let selected = state.playerEngine.currentItem?.id == movie.id
        let entry = state.historyEntry(for: movie.id)
        let isFavorite = state.isFavorite(movie.id)

        HStack(spacing: 10) {
            CachedImageView(
                url: movie.posterURL,
                fallbackText: movie.name,
                contentMode: .fill,
                cornerRadius: 5,
                targetSize: CGSize(width: 32, height: 46)
            )
            .frame(width: 32, height: 46)

            VStack(alignment: .leading, spacing: 2) {
                Text(movie.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let year = movie.year {
                        Text(year)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    if let rating = movie.rating, rating > 0 {
                        Text(String(format: "★ %.1f", rating))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.yellow)
                    }
                    Text(movie.containerExtension.uppercased())
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if let entry, entry.canResume {
                    ProgressView(value: entry.progress)
                        .tint(.accentColor)
                }
            }

            Spacer(minLength: 4)

            Button {
                state.toggleFavorite(movie.id)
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
            state.playItem(movie.asPlayableItem(), resume: true)
        }
        .contextMenu {
            Button {
                state.playItem(movie.asPlayableItem(), resume: true)
            } label: {
                Label(entry?.canResume == true ? "Resume Movie" : "Play Movie", systemImage: "play.fill")
            }
            if entry?.canResume == true {
                Button {
                    state.playItem(movie.asPlayableItem(), resume: false)
                } label: {
                    Label("Start Over", systemImage: "arrow.counterclockwise")
                }
            }
            Button {
                state.openInExternalPlayer(movie.asPlayableItem())
            } label: {
                Label("Open in External Player", systemImage: "arrow.up.right.square")
            }
            Divider()
            Button {
                state.toggleFavorite(movie.id)
            } label: {
                Label(
                    isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFavorite ? "star.slash" : "star"
                )
            }
            PlaylistContextMenu(item: movie.asPlayableItem())
        }
    }
}

struct MovieDetailSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let movie: VODMovie
    var onDismiss: (() -> Void)? = nil

    @State private var details: VODMovieDetails?
    @State private var expectedDownloadBytes: Int64?
    @State private var isLoading = true

    private func closeSheet() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    private var historyEntry: WatchHistoryEntry? {
        state.historyEntry(for: movie.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Cinematic hero backdrop
            ZStack(alignment: .bottomLeading) {
                CachedImageView(
                    url: details?.backdropURL ?? movie.posterURL,
                    fallbackText: movie.name,
                    contentMode: .fill,
                    cornerRadius: 0,
                    targetSize: CGSize(width: 680, height: 170)
                )
                .frame(height: 170)
                .clipped()

                LinearGradient(
                    colors: [.black.opacity(0.15), .black.opacity(0.65), Color(nsColor: .windowBackgroundColor)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                HStack(alignment: .bottom, spacing: 16) {
                    CachedImageView(
                        url: movie.posterURL,
                        fallbackText: movie.name,
                        contentMode: .fill,
                        cornerRadius: 10,
                        targetSize: CGSize(width: 96, height: 144)
                    )
                    .frame(width: 96, height: 144)
                    .shadow(color: .black.opacity(0.55), radius: 12, y: 6)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(movie.name)
                            .font(.title2.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)

                        HStack(spacing: 8) {
                            if let year = details?.releaseDate ?? movie.year {
                                metaBadge(year)
                            }
                            if let dur = details?.duration {
                                metaBadge(dur)
                            }
                            if let rating = details?.rating ?? movie.rating, rating > 0 {
                                metaBadge(String(format: "★ %.1f / 10", rating))
                            }
                            metaBadge((details?.containerExtension ?? movie.containerExtension).uppercased())
                        }
                    }
                    .padding(.bottom, 6)
                }
                .padding(.horizontal, 24)
            }
            .frame(height: 170)

            VStack(alignment: .leading, spacing: 10) {
                if isLoading {
                    VStack(alignment: .leading, spacing: 10) {
                        RedactedTextPlaceholder(
                            text: "Action · Drama · Thriller",
                            font: .caption.weight(.medium)
                        )
                        RedactedTextPlaceholder(
                            text: "The plot and metadata for this movie load in the background. This placeholder spans several lines so the sheet keeps its layout steady while details arrive.",
                            font: .callout,
                            lineLimit: 5
                        )
                        RedactedTextPlaceholder(
                            text: "Director: Loading director…",
                            font: .caption
                        )
                        RedactedTextPlaceholder(
                            text: "Cast: Loading cast members for this title…",
                            font: .caption,
                            lineLimit: 2
                        )
                    }
                } else {
                    if let genre = details?.genre {
                        Text(genre)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let plot = details?.plot {
                        Text(plot)
                            .font(.callout)
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineLimit(5)
                    }

                    if let director = details?.director {
                        Text("Director: \(director)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let cast = details?.cast {
                        Text("Cast: \(cast)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    Button {
                        let item = movie.asPlayableItem()
                        state.playItem(item, resume: true)
                        closeSheet()
                    } label: {
                        Label(
                            historyEntry?.canResume == true ? "Resume Movie" : "Play Movie",
                            systemImage: "play.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    if historyEntry?.canResume == true {
                        Button {
                            state.playItem(movie.asPlayableItem(), resume: false)
                            closeSheet()
                        } label: {
                            Label("Start Over", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }

                    let dlEntry = state.downloadManager.downloadEntry(for: movie.id)
                    Button {
                        if dlEntry?.status == .downloading {
                            state.downloadManager.cancelDownload(id: movie.id)
                        } else if dlEntry?.status == .completed {
                            state.selectedSection = .downloads
                            closeSheet()
                        } else {
                            state.downloadManager.startDownload(
                                item: movie.asPlayableItem(),
                                expectedBytes: expectedDownloadBytes
                            )
                            state.bannerMessage = "Downloading \(movie.name)…"
                        }
                    } label: {
                        if dlEntry?.status == .downloading {
                            Label("Downloading \(Int((dlEntry?.progress ?? 0) * 100))%", systemImage: "xmark.circle")
                        } else if dlEntry?.status == .completed {
                            Label("Downloaded", systemImage: "checkmark.circle.fill")
                        } else if let size = expectedDownloadBytes {
                            Label("Download (\(DownloadManager.formatBytes(size)))", systemImage: "arrow.down.circle")
                        } else {
                            Label("Download", systemImage: "arrow.down.circle")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        state.openInExternalPlayer(movie.asPlayableItem())
                    } label: {
                        Label("External Player", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        state.toggleFavorite(movie.id)
                    } label: {
                        Image(systemName: state.isFavorite(movie.id) ? "star.fill" : "star")
                            .foregroundStyle(state.isFavorite(movie.id) ? .yellow : .primary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding(24)
        }
        .frame(width: 680, height: 420)
        .task(id: movie.id) {
            isLoading = true
            details = nil
            expectedDownloadBytes = nil
            let shouldProbeSize = state.shouldProbeExpectedSize(for: movie.accountID)
            let probeTask: Task<Int64?, Never>? = shouldProbeSize
                ? Task { await state.downloadManager.probeExpectedSize(for: movie.asPlayableItem()) }
                : nil
            let loaded = try? await state.fetchMovieDetails(for: movie)
            guard !Task.isCancelled else {
                probeTask?.cancel()
                return
            }
            details = loaded
            isLoading = false
            if let probeTask {
                let size = await probeTask.value
                guard !Task.isCancelled else { return }
                expectedDownloadBytes = size
            }
        }
    }

    private func metaBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
    }
}
