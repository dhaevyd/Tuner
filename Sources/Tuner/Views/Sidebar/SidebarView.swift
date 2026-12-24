import SwiftUI
import TunerCore

struct SidebarView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var bindable = state

        VStack(spacing: 0) {
            List(selection: $bindable.selectedSection) {
                Section("Browse") {
                    sidebarRow(.liveTV, count: state.liveChannels.count)
                    sidebarRow(.tvGuide, count: state.epgDatabase.isEmpty ? nil : state.epgDatabase.channels.count)
                    sidebarRow(.movies, count: state.movies.count)
                    sidebarRow(.series, count: state.series.count)
                }

                Section("Library") {
                    sidebarRow(.favorites, count: state.favoriteIDs.count)
                    sidebarRow(.playlists, count: state.playlists.count)
                    sidebarRow(.downloads, count: state.downloadManager.downloads.count + state.downloadManager.recordings.count)
                    sidebarRow(.recents, count: state.history.count)
                }

                if state.selectedSection == .liveTV && !state.liveCategories.isEmpty {
                    Section("Live Categories") {
                        categoryButton(
                            title: "All Channels",
                            count: state.liveChannels.count,
                            isSelected: state.selectedLiveCategoryID == nil
                        ) {
                            state.selectedLiveCategoryID = nil
                        }
                        ForEach(state.sortedLiveCategories) { cat in
                            let count = state.liveChannels.filter { $0.categoryID == cat.id }.count
                            if count > 0 {
                                categoryButton(
                                    title: cat.name,
                                    count: count,
                                    isSelected: state.selectedLiveCategoryID == cat.id
                                ) {
                                    state.selectedLiveCategoryID = cat.id
                                }
                            }
                        }
                    }
                } else if state.selectedSection == .movies && !state.movieCategories.isEmpty {
                    Section("Movie Categories") {
                        categoryButton(
                            title: "All Movies",
                            count: state.movies.count,
                            isSelected: state.selectedMovieCategoryID == nil
                        ) {
                            state.selectedMovieCategoryID = nil
                            if state.isShowingMoviePlayer && !state.isMiniPlayerPresented && state.playerEngine.currentItem != nil {
                                state.toggleMiniPlayer()
                            }
                            state.isShowingMoviePlayer = false
                        }
                        ForEach(state.sortedMovieCategories) { cat in
                            let count = state.movies.filter { $0.categoryID == cat.id }.count
                            if count > 0 {
                                categoryButton(
                                    title: cat.name,
                                    count: count,
                                    isSelected: state.selectedMovieCategoryID == cat.id
                                ) {
                                    state.selectedMovieCategoryID = cat.id
                                    if state.isShowingMoviePlayer && !state.isMiniPlayerPresented && state.playerEngine.currentItem != nil {
                                        state.toggleMiniPlayer()
                                    }
                                    state.isShowingMoviePlayer = false
                                }
                            }
                        }
                    }
                } else if state.selectedSection == .series && !state.seriesCategories.isEmpty {
                    Section("Series Categories") {
                        categoryButton(
                            title: "All Series",
                            count: state.series.count,
                            isSelected: state.selectedSeriesCategoryID == nil
                        ) {
                            state.selectedSeriesCategoryID = nil
                            if state.isShowingSeriesPlayer && !state.isMiniPlayerPresented && state.playerEngine.currentItem != nil {
                                state.toggleMiniPlayer()
                            }
                            state.isShowingSeriesPlayer = false
                        }
                        ForEach(state.sortedSeriesCategories) { cat in
                            let count = state.series.filter { $0.categoryID == cat.id }.count
                            if count > 0 {
                                categoryButton(
                                    title: cat.name,
                                    count: count,
                                    isSelected: state.selectedSeriesCategoryID == cat.id
                                ) {
                                    state.selectedSeriesCategoryID = cat.id
                                    if state.isShowingSeriesPlayer && !state.isMiniPlayerPresented && state.playerEngine.currentItem != nil {
                                        state.toggleMiniPlayer()
                                    }
                                    state.isShowingSeriesPlayer = false
                                }
                            }
                        }
                    }
                }

                Section("Manage") {
                    sidebarRow(.accounts, count: state.accounts.count)
                    sidebarRow(.settings, count: nil)
                }
            }
            .listStyle(.sidebar)

            if let account = state.activeAccount {
                Divider()
                accountFooter(account)
            }
        }
    }

    private func sidebarRow(_ section: NavigationSection, count: Int?) -> some View {
        HStack {
            Label(section.title, systemImage: section.systemImage)
            Spacer()
            if let count, count > 0 {
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .tag(section)
    }

    private func categoryButton(
        title: String,
        count: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isSelected ? Color.accentColor : Color.clear)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Spacer()
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func accountFooter(_ account: XtreamAccount) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor(for: account.accountInfo))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if let info = account.accountInfo {
                    Text(connectionSummary(info))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(account.username)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(account.effectiveFormat(defaultFormat: state.settings.defaultStreamFormat).shortName)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func statusColor(for info: XtreamAccountInfo?) -> Color {
        guard let info else { return .gray }
        if info.isExpired { return .red }
        return info.isActive ? .green : .orange
    }

    private func connectionSummary(_ info: XtreamAccountInfo) -> String {
        var parts: [String] = ["\(info.activeConnections)/\(info.maxConnections) conn"]
        if let days = info.daysUntilExpiration {
            parts.append(days >= 0 ? "\(days)d left" : "expired")
        }
        return parts.joined(separator: " · ")
    }
}
