import SwiftUI
import TunerCore

struct SeriesView: View {
    @Environment(AppState.self) private var state
    @State private var selectedSeries: VODSeries?

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 18)
    ]

    var body: some View {
        @Bindable var bindable = state

        VStack(spacing: 0) {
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
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(state.filteredSeries) { show in
                            seriesCard(show)
                                .onTapGesture { selectedSeries = show }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .sheet(item: $selectedSeries) { show in
            SeriesDetailSheet(series: show)
                .environment(state)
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
}

struct SeriesDetailSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let series: VODSeries

    @State private var details: VODSeriesDetails?
    @State private var selectedSeason: Int = 1
    @State private var isLoading = true
    @State private var loadError: String?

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

            Button {
                let item = episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL)
                state.playItem(item, resume: true)
                state.selectedSection = .liveTV
                dismiss()
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Play Episode") {
                state.playItem(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL))
                state.selectedSection = .liveTV
                dismiss()
            }
            Button("Open in External Player") {
                state.openInExternalPlayer(episode.asPlayableItem(seriesName: series.name, fallbackPoster: series.coverURL))
            }
        }
    }
}
