import SwiftUI
import TunerCore

struct MoviesView: View {
    @Environment(AppState.self) private var state
    @State private var selectedMovie: VODMovie?

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 18)
    ]

    var body: some View {
        @Bindable var bindable = state

        VStack(spacing: 0) {
            if state.isShowingMoviePlayer && state.playerEngine.currentItem?.kind == .movie {
                HSplitView {
                    movieListPane
                        .frame(minWidth: 270, idealWidth: 320, maxWidth: 420)

                    PlayerStageView(isCompact: false, surface: .inline)
                        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HStack {
                    Text(headerTitle)
                        .font(.title3.weight(.semibold))
                    Text("\(state.filteredMovies.count)")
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

                if state.filteredMovies.isEmpty {
                    EmptyStateView(
                        systemImage: "film",
                        title: state.movies.isEmpty ? "No Movies Found" : "No Matching Movies",
                        message: state.movies.isEmpty
                            ? "Refresh your Xtream account to load VOD movies."
                            : "Try a different search or category."
                    )
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if state.searchQuery.isEmpty && state.selectedMovieCategoryID == nil && !state.continueWatchingMovies.isEmpty {
                                continueWatchingSection
                            }

                            LazyVGrid(columns: columns, spacing: 22) {
                                ForEach(state.filteredMovies) { movie in
                                    movieCard(movie)
                                        .onTapGesture { selectedMovie = movie }
                                        .contextMenu {
                                            let entry = state.historyEntry(for: movie.id)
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
                                                    state.isFavorite(movie.id) ? "Remove from Favorites" : "Add to Favorites",
                                                    systemImage: state.isFavorite(movie.id) ? "star.slash" : "star"
                                                )
                                            }
                                            PlaylistContextMenu(item: movie.asPlayableItem())
                                        }
                                }
                            }
                        }
                        .padding(20)
                    }
                }
            }
        }
        .overlay {
            if let movie = selectedMovie {
                ZStack {
                    Color.black.opacity(0.58)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { selectedMovie = nil }

                    MovieDetailSheet(movie: movie, onDismiss: { selectedMovie = nil })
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
                .onExitCommand { selectedMovie = nil }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: selectedMovie?.id)
    }

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Continue Watching")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(state.continueWatchingMovies.prefix(12), id: \.movie.id) { pair in
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack(alignment: .bottomLeading) {
                                CachedImageView(
                                    url: pair.movie.posterURL,
                                    fallbackText: pair.movie.name,
                                    contentMode: .fill,
                                    cornerRadius: 10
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
                                        Text(pair.movie.name)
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
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.playItem(pair.movie.asPlayableItem(), resume: true)
                        }
                    }
                }
            }
        }
    }

    private func movieCard(_ movie: VODMovie) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                CachedImageView(
                    url: movie.posterURL,
                    fallbackText: movie.name,
                    contentMode: .fill,
                    cornerRadius: 10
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

            if let entry = state.historyEntry(for: movie.id), entry.canResume {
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
    }

    private var headerTitle: String {
        if let catID = state.selectedMovieCategoryID,
           let name = state.movieCategories.first(where: { $0.id == catID })?.name {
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
                    movieListRow(movie)
                        .contentShape(Rectangle())
                        .contextMenu {
                            let entry = state.historyEntry(for: movie.id)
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
                                    state.isFavorite(movie.id) ? "Remove from Favorites" : "Add to Favorites",
                                    systemImage: state.isFavorite(movie.id) ? "star.slash" : "star"
                                )
                            }
                            PlaylistContextMenu(item: movie.asPlayableItem())
                        }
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

    private func movieListRow(_ movie: VODMovie) -> some View {
        let selected = state.playerEngine.currentItem?.id == movie.id
        let entry = state.historyEntry(for: movie.id)

        return HStack(spacing: 10) {
            CachedImageView(url: movie.posterURL, fallbackText: movie.name, contentMode: .fill, cornerRadius: 5)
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
                Image(systemName: state.isFavorite(movie.id) ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(state.isFavorite(movie.id) ? .yellow : .secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            state.playItem(movie.asPlayableItem(), resume: true)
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
                    cornerRadius: 0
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
                        cornerRadius: 10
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
                if let genre = details?.genre {
                    Text(genre)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                if isLoading {
                    ProgressView().controlSize(.small)
                } else if let plot = details?.plot {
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
        .task {
            let shouldProbeSize = state.shouldProbeExpectedSize(for: movie.accountID)
            async let detailsTask: VODMovieDetails? = try? state.fetchMovieDetails(for: movie)
            let size: Int64?
            if shouldProbeSize {
                size = await state.downloadManager.probeExpectedSize(for: movie.asPlayableItem())
            } else {
                size = nil
            }
            details = await detailsTask
            expectedDownloadBytes = size
            isLoading = false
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
