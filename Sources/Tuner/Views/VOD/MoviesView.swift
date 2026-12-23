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
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(state.filteredMovies) { movie in
                            movieCard(movie)
                                .onTapGesture { selectedMovie = movie }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .sheet(item: $selectedMovie) { movie in
            MovieDetailSheet(movie: movie)
                .environment(state)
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
}

struct MovieDetailSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let movie: VODMovie

    @State private var details: VODMovieDetails?
    @State private var isLoading = true

    private var historyEntry: WatchHistoryEntry? {
        state.historyEntry(for: movie.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 18) {
                CachedImageView(
                    url: movie.posterURL,
                    fallbackText: movie.name,
                    contentMode: .fill,
                    cornerRadius: 12
                )
                .frame(width: 150, height: 225)

                VStack(alignment: .leading, spacing: 10) {
                    Text(movie.name)
                        .font(.title2.bold())

                    HStack(spacing: 10) {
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

                    if let genre = details?.genre {
                        Text(genre)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else if let plot = details?.plot {
                        Text(plot)
                            .font(.callout)
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineLimit(6)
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

                    Spacer()

                    HStack(spacing: 10) {
                        Button {
                            let item = movie.asPlayableItem()
                            state.playItem(item, resume: true)
                            state.selectedSection = .liveTV
                            dismiss()
                        } label: {
                            Label(
                                historyEntry?.canResume == true ? "Resume Movie" : "Play Movie",
                                systemImage: "play.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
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
            }
        }
        .padding(24)
        .frame(width: 660, height: 340)
        .task {
            details = try? await state.fetchMovieDetails(for: movie)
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
