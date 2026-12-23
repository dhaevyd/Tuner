import SwiftUI
import TunerCore

struct FavoritesView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let favChannels = state.favoriteLiveChannels
        let favMovies = state.favoriteMovies

        if favChannels.isEmpty && favMovies.isEmpty {
            EmptyStateView(
                systemImage: "star",
                title: "No Favorites Yet",
                message: "Star live channels or movies to pin them here for quick access."
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !favChannels.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Live Channels")
                                .font(.title3.weight(.semibold))
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                                ForEach(favChannels) { channel in
                                    HStack(spacing: 10) {
                                        CachedImageView(url: channel.logoURL, fallbackText: channel.initials)
                                            .frame(width: 42, height: 42)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(channel.name)
                                                .font(.callout.weight(.medium))
                                                .lineLimit(1)
                                            Text(state.nowNext(for: channel).now?.title ?? channel.categoryName)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button {
                                            state.toggleFavorite(channel.id)
                                        } label: {
                                            Image(systemName: "star.fill").foregroundStyle(.yellow)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        state.selectedSection = .liveTV
                                        state.playLiveChannel(channel)
                                    }
                                }
                            }
                        }
                    }

                    if !favMovies.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Movies")
                                .font(.title3.weight(.semibold))
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 180), spacing: 14)], spacing: 14) {
                                ForEach(favMovies) { movie in
                                    VStack(alignment: .leading, spacing: 6) {
                                        CachedImageView(url: movie.posterURL, fallbackText: movie.name, contentMode: .fill, cornerRadius: 10)
                                            .aspectRatio(2 / 3, contentMode: .fit)
                                        Text(movie.name).font(.callout.weight(.medium)).lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        state.selectedSection = .liveTV
                                        state.playItem(movie.asPlayableItem())
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(22)
            }
        }
    }
}

struct RecentsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Recently Watched")
                    .font(.title3.weight(.semibold))
                Spacer()
                if !state.history.isEmpty {
                    Button("Clear History", role: .destructive) {
                        state.clearHistory()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            if state.history.isEmpty {
                EmptyStateView(
                    systemImage: "clock",
                    title: "Nothing Watched Yet",
                    message: "Channels, movies, and episodes you play will appear here with resume progress."
                )
            } else {
                List(state.history) { entry in
                    HStack(spacing: 12) {
                        CachedImageView(
                            url: entry.item.artworkURL,
                            fallbackText: String(entry.item.title.prefix(2)).uppercased(),
                            cornerRadius: 6
                        )
                        .frame(width: 48, height: 38)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.item.title)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                Text(entry.item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text("· \(entry.watchedAt, style: .relative) ago")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            if entry.canResume {
                                ProgressView(value: entry.progress)
                                    .tint(.accentColor)
                                    .frame(maxWidth: 200)
                            }
                        }
                        Spacer()
                        Button {
                            state.selectedSection = .liveTV
                            state.playItem(entry.item, resume: true)
                        } label: {
                            Label(entry.canResume ? "Resume" : "Play", systemImage: "play.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.plain)
            }
        }
    }
}
