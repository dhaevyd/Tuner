import SwiftUI
import TunerCore

struct PlaylistContextMenu: View {
    @Environment(AppState.self) private var state
    let item: PlayableItem

    var body: some View {
        Menu {
            if state.playlists.isEmpty {
                Button {
                    state.promptNewPlaylist(with: item)
                } label: {
                    Label("New Playlist…", systemImage: "plus")
                }
            } else {
                ForEach(state.playlists) { playlist in
                    Button {
                        state.toggleItem(item, inPlaylist: playlist.id)
                    } label: {
                        if state.isItem(item.id, inPlaylist: playlist.id) {
                            Label(playlist.name, systemImage: "checkmark")
                        } else {
                            Text(playlist.name)
                        }
                    }
                }
                Divider()
                Button {
                    state.promptNewPlaylist(with: item)
                } label: {
                    Label("New Playlist…", systemImage: "plus")
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
    }
}

struct NewPlaylistSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let initialItem: PlayableItem?

    @State private var name: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Playlist")
                .font(.headline)

            if let initialItem {
                Text("Will add \"\(initialItem.title)\"")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            TextField("Playlist name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { createAndDismiss() }

            HStack {
                Spacer()
                Button("Cancel") {
                    state.pendingPlaylistItem = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Create") {
                    createAndDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func createAndDismiss() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        state.createPlaylist(name: trimmed, initialItem: initialItem)
        state.pendingPlaylistItem = nil
        dismiss()
    }
}

struct PlaylistsView: View {
    @Environment(AppState.self) private var state
    @State private var renamingPlaylist: UserPlaylist?
    @State private var renameText: String = ""

    private var activePlaylist: UserPlaylist? {
        guard let id = state.selectedPlaylistID else { return state.playlists.first }
        return state.playlists.first(where: { $0.id == id }) ?? state.playlists.first
    }

    var body: some View {
        HSplitView {
            playlistSidebar
                .frame(minWidth: 220, idealWidth: 260, maxWidth: 340)

            playlistDetail
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .alert("Rename Playlist", isPresented: Binding(
            get: { renamingPlaylist != nil },
            set: { if !$0 { renamingPlaylist = nil } }
        )) {
            TextField("Playlist name", text: $renameText)
            Button("Cancel", role: .cancel) { renamingPlaylist = nil }
            Button("Save") {
                if let playlist = renamingPlaylist {
                    state.renamePlaylist(playlist.id, to: renameText)
                }
                renamingPlaylist = nil
            }
        }
    }

    private var playlistSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Playlists")
                    .font(.headline)
                Spacer()
                Button {
                    state.promptNewPlaylist()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("New Playlist")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if state.playlists.isEmpty {
                EmptyStateView(
                    systemImage: "list.bullet.rectangle",
                    title: "No Playlists",
                    message: "Create a playlist to group channels, movies, or episodes.",
                    actionTitle: "New Playlist",
                    action: { state.promptNewPlaylist() }
                )
            } else {
                List {
                    ForEach(state.playlists) { playlist in
                        let selected = activePlaylist?.id == playlist.id
                        HStack(spacing: 8) {
                            Image(systemName: "list.bullet.rectangle")
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            Text(playlist.name)
                                .font(.callout.weight(selected ? .semibold : .regular))
                                .lineLimit(1)
                            Spacer()
                            Text("\(playlist.items.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.selectedPlaylistID = playlist.id
                        }
                        .listRowBackground(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(selected ? Color.accentColor.opacity(0.22) : Color.clear)
                                .padding(.horizontal, 4)
                        )
                        .contextMenu {
                            Button {
                                renamingPlaylist = playlist
                                renameText = playlist.name
                            } label: {
                                Label("Rename…", systemImage: "pencil")
                            }
                            Divider()
                            Button(role: .destructive) {
                                state.deletePlaylist(playlist.id)
                            } label: {
                                Label("Delete Playlist", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .background(Color.black.opacity(0.18))
    }

    @ViewBuilder
    private var playlistDetail: some View {
        if let playlist = activePlaylist {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .font(.title3.weight(.semibold))
                        Text("\(playlist.items.count) \(playlist.items.count == 1 ? "item" : "items")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        renamingPlaylist = playlist
                        renameText = playlist.name
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        state.deletePlaylist(playlist.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                Divider()

                if playlist.items.isEmpty {
                    EmptyStateView(
                        systemImage: "text.badge.plus",
                        title: "Playlist is Empty",
                        message: "Right-click any channel, movie, or history item and choose \"Add to Playlist\"."
                    )
                } else {
                    List {
                        ForEach(playlist.items) { item in
                            HStack(spacing: 12) {
                                CachedImageView(
                                    url: item.artworkURL,
                                    fallbackText: String(item.title.prefix(2)).uppercased(),
                                    cornerRadius: 6,
                                    targetSize: CGSize(width: 44, height: 36)
                                )
                                .frame(width: 44, height: 36)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    Text(item.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    if let channel = item.liveChannel {
                                        state.playLiveChannel(channel)
                                    } else {
                                        state.playItem(item, resume: true)
                                    }
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                }
                                .buttonStyle(.bordered)

                                Button {
                                    state.removeItem(id: item.id, fromPlaylist: playlist.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help("Remove from playlist")
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button {
                                    if let channel = item.liveChannel {
                                        state.playLiveChannel(channel)
                                    } else {
                                        state.playItem(item, resume: true)
                                    }
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                }
                                Button {
                                    state.openInExternalPlayer(item)
                                } label: {
                                    Label("Open in External Player", systemImage: "arrow.up.right.square")
                                }
                                Divider()
                                Button {
                                    state.toggleFavorite(item.id)
                                } label: {
                                    Label(
                                        state.isFavorite(item.id) ? "Remove from Favorites" : "Add to Favorites",
                                        systemImage: state.isFavorite(item.id) ? "star.slash" : "star"
                                    )
                                }
                                Button(role: .destructive) {
                                    state.removeItem(id: item.id, fromPlaylist: playlist.id)
                                } label: {
                                    Label("Remove from Playlist", systemImage: "minus.circle")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
        } else {
            EmptyStateView(
                systemImage: "list.bullet.rectangle",
                title: "Select or Create a Playlist",
                message: "Organize your favorite live channels, movies, and series into custom playlists.",
                actionTitle: "New Playlist",
                action: { state.promptNewPlaylist() }
            )
        }
    }
}

struct FavoritesView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let favChannels = state.favoriteLiveChannels
        let favMovies = state.favoriteMovies
        let favSeries = state.favoriteSeries

        if favChannels.isEmpty && favMovies.isEmpty && favSeries.isEmpty {
            EmptyStateView(
                systemImage: "star",
                title: "No Favorites Yet",
                message: "Star live channels, movies, or series to pin them here for quick access."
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
                                        CachedImageView(
                                            url: channel.logoURL,
                                            fallbackText: channel.initials,
                                            targetSize: CGSize(width: 42, height: 42)
                                        )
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
                                        PlaylistContextMenu(item: channel.asPlayableItem())
                                        Button {
                                            state.toggleFavorite(channel.id)
                                        } label: {
                                            Label("Remove from Favorites", systemImage: "star.slash")
                                        }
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
                                        CachedImageView(
                                            url: movie.posterURL,
                                            fallbackText: movie.name,
                                            contentMode: .fill,
                                            cornerRadius: 10,
                                            targetSize: CGSize(width: 180, height: 270)
                                        )
                                        .aspectRatio(2 / 3, contentMode: .fit)
                                        Text(movie.name).font(.callout.weight(.medium)).lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        state.playItem(movie.asPlayableItem())
                                    }
                                    .contextMenu {
                                        Button {
                                            state.playItem(movie.asPlayableItem())
                                        } label: {
                                            Label("Play", systemImage: "play.fill")
                                        }
                                        PlaylistContextMenu(item: movie.asPlayableItem())
                                        Button {
                                            state.toggleFavorite(movie.id)
                                        } label: {
                                            Label("Remove from Favorites", systemImage: "star.slash")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if !favSeries.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Series")
                                .font(.title3.weight(.semibold))
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 180), spacing: 14)], spacing: 14) {
                                ForEach(favSeries) { show in
                                    VStack(alignment: .leading, spacing: 6) {
                                        CachedImageView(
                                            url: show.coverURL,
                                            fallbackText: show.name,
                                            contentMode: .fill,
                                            cornerRadius: 10,
                                            targetSize: CGSize(width: 180, height: 270)
                                        )
                                        .aspectRatio(2 / 3, contentMode: .fit)
                                        Text(show.name).font(.callout.weight(.medium)).lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        state.browseSeries(show)
                                    }
                                    .contextMenu {
                                        Button {
                                            state.browseSeries(show)
                                        } label: {
                                            Label("Browse Series", systemImage: "rectangle.stack.badge.play")
                                        }
                                        Button {
                                            state.toggleFavorite(show.id)
                                        } label: {
                                            Label("Remove from Favorites", systemImage: "star.slash")
                                        }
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

struct DownloadsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let downloads = state.downloadManager.downloads
        let recordings = state.downloadManager.recordings

        VStack(spacing: 0) {
            HStack {
                Text("Downloads & Recordings")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    state.downloadManager.revealInFinder(path: state.downloadManager.downloadsDirectory.path)
                } label: {
                    Label("Open Folder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            if downloads.isEmpty && recordings.isEmpty {
                EmptyStateView(
                    systemImage: "arrow.down.circle",
                    title: "No Downloads or Recordings",
                    message: "Download movies or episodes for offline viewing, or record Live TV from the player HUD."
                )
            } else {
                List {
                    if !downloads.isEmpty {
                        Section("Movies & Series Downloads") {
                            ForEach(downloads) { entry in
                                downloadRow(entry)
                            }
                        }
                    }

                    if !recordings.isEmpty {
                        Section("Live TV Recordings") {
                            ForEach(recordings) { rec in
                                recordingRow(rec)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func downloadRow(_ entry: DownloadEntry) -> some View {
        HStack(spacing: 12) {
            CachedImageView(
                url: entry.item.artworkURL,
                fallbackText: String(entry.item.title.prefix(2)).uppercased(),
                cornerRadius: 6,
                targetSize: CGSize(width: 44, height: 38)
            )
            .frame(width: 44, height: 38)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.item.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)

                if entry.status == .downloading {
                    ProgressView(value: entry.progress)
                        .tint(.accentColor)
                        .frame(maxWidth: 260)
                    Text(sizeProgressText(entry))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if entry.status == .completed {
                    Text("Downloaded · \(DownloadManager.formatBytes(entry.bytesWritten))")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if entry.status == .failed {
                    Text(entry.errorMessage ?? "Download failed")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text("Cancelled")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if entry.status == .downloading {
                Button("Cancel") {
                    state.downloadManager.cancelDownload(id: entry.id)
                }
                .buttonStyle(.bordered)
            } else if entry.status == .completed {
                Button {
                    state.playItem(entry.item, resume: true)
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)

                if let path = entry.localFilePath {
                    Button {
                        state.downloadManager.revealInFinder(path: path)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.bordered)
                    .help("Reveal in Finder")
                }
            } else {
                Button("Retry") {
                    state.downloadManager.startDownload(item: entry.item)
                }
                .buttonStyle(.bordered)
            }

            Button(role: .destructive) {
                state.downloadManager.deleteDownload(id: entry.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func recordingRow(_ rec: RecordingEntry) -> some View {
        let exportState = state.recordingExportManager.state(for: rec.id)
        let mp4URL = rec.exportedMP4URL
        let originalURL = rec.localFileURL
        let isExporting = isExportInProgress(exportState)
        let hasAnyFile = mp4URL != nil || originalURL != nil

        return HStack(spacing: 12) {
            Image(systemName: "record.circle.fill")
                .font(.title2)
                .foregroundStyle(.red)
                .frame(width: 40)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(rec.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if mp4URL != nil {
                        Text("MP4")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(Color.accentColor)
                    }
                    if !hasAnyFile {
                        Text("File missing")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.red)
                    }
                }
                HStack(spacing: 8) {
                    Text(rec.channelName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("· \(formatDuration(rec.durationSeconds))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("· \(DownloadManager.formatBytes(rec.displayedFileSizeBytes))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                exportStatusView(exportState, note: mp4URL != nil ? rec.exportedMP4Note : nil)
            }

            Spacer()

            if let progress = exportProgress(exportState) {
                ProgressView(value: progress)
                    .frame(width: 120)
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
                Button("Cancel") {
                    state.cancelRecordingExport(id: rec.id)
                }
                .buttonStyle(.bordered)
            } else if case .queued = exportState {
                Text("Queued…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Cancel") {
                    state.cancelRecordingExport(id: rec.id)
                }
                .buttonStyle(.bordered)
            } else {
                if mp4URL != nil {
                    Button {
                        state.playRecordingMP4(rec)
                    } label: {
                        Label("Play MP4", systemImage: "play.rectangle.fill")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        state.downloadManager.revealInFinder(path: mp4URL?.path ?? "")
                    } label: {
                        Label("Show MP4 in Finder", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .disabled(mp4URL == nil)

                    if originalURL != nil {
                        Button {
                            state.playLocalRecording(rec)
                        } label: {
                            Label("Play TS", systemImage: "play.fill")
                        }
                        .buttonStyle(.bordered)
                        .help("Play original recording")
                    }
                } else if originalURL != nil {
                    Button {
                        state.playLocalRecording(rec)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        state.exportRecording(rec)
                    } label: {
                        Label("Export as MP4", systemImage: "film")
                    }
                    .buttonStyle(.bordered)
                }

                if let url = originalURL {
                    Button {
                        state.downloadManager.revealInFinder(path: url.path)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.bordered)
                    .help("Reveal original in Finder")
                }
            }

            Button(role: .destructive) {
                state.deleteRecording(id: rec.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .contextMenu {
            if mp4URL != nil {
                Button {
                    state.playRecordingMP4(rec)
                } label: {
                    Label("Play MP4", systemImage: "play.rectangle.fill")
                }
                Button {
                    if let mp4URL {
                        state.downloadManager.revealInFinder(path: mp4URL.path)
                    }
                } label: {
                    Label("Show MP4 in Finder", systemImage: "folder")
                }
                Button {
                    state.exportRecording(rec, again: true)
                } label: {
                    Label("Export Again", systemImage: "arrow.clockwise")
                }
                .disabled(originalURL == nil || isExporting)
            } else if originalURL != nil {
                Button {
                    state.exportRecording(rec)
                } label: {
                    Label("Export as MP4", systemImage: "film")
                }
                .disabled(isExporting)
            }

            if originalURL != nil {
                Button {
                    state.playLocalRecording(rec)
                } label: {
                    Label("Play Recording", systemImage: "play.fill")
                }
                Button {
                    state.downloadManager.revealInFinder(path: rec.localFilePath)
                } label: {
                    Label("Reveal Original in Finder", systemImage: "folder")
                }
            }

            if isExporting {
                Button {
                    state.cancelRecordingExport(id: rec.id)
                } label: {
                    Label("Cancel Export", systemImage: "xmark.circle")
                }
            }

            Divider()

            Button(role: .destructive) {
                state.deleteRecording(id: rec.id)
            } label: {
                Label("Delete Recording", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func exportStatusView(_ exportState: RecordingExportState?, note: String?) -> some View {
        if case .failed(let reason) = exportState {
            Text("MP4 export failed: \(reason)")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        } else if note != nil {
            Text(note ?? "")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        }
    }

    private func exportProgress(_ state: RecordingExportState?) -> Double? {
        if case .exporting(let progress) = state {
            return progress
        }
        return nil
    }

    private func isExportInProgress(_ state: RecordingExportState?) -> Bool {
        switch state {
        case .queued, .exporting:
            return true
        default:
            return false
        }
    }

    private func sizeProgressText(_ entry: DownloadEntry) -> String {
        let done = DownloadManager.formatBytes(entry.bytesWritten)
        if entry.expectedBytes > 0 {
            let total = DownloadManager.formatBytes(entry.expectedBytes)
            return "\(done) / \(total) (\(Int(entry.progress * 100))%)"
        }
        return done
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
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
                if state.historyCount > 0 {
                    Button("Clear History", role: .destructive) {
                        state.clearHistory()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            if state.historyCount == 0 {
                EmptyStateView(
                    systemImage: "clock",
                    title: "Nothing Watched Yet",
                    message: "Channels, movies, and episodes you play will appear here with resume progress."
                )
            } else {
                List(state.recentHistory) { entry in
                    HStack(spacing: 12) {
                        CachedImageView(
                            url: entry.item.artworkURL,
                            fallbackText: String(entry.item.title.prefix(2)).uppercased(),
                            cornerRadius: 6,
                            targetSize: CGSize(width: 48, height: 38)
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
                            state.playItem(entry.item, resume: true)
                        } label: {
                            Label(entry.canResume ? "Resume" : "Play", systemImage: "play.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button {
                            state.playItem(entry.item, resume: true)
                        } label: {
                            Label(entry.canResume ? "Resume" : "Play", systemImage: "play.fill")
                        }
                        Button {
                            state.openInExternalPlayer(entry.item)
                        } label: {
                            Label("Open in External Player", systemImage: "arrow.up.right.square")
                        }
                        Divider()
                        Button {
                            state.toggleFavorite(entry.item.id)
                        } label: {
                            Label(
                                state.isFavorite(entry.item.id) ? "Remove from Favorites" : "Add to Favorites",
                                systemImage: state.isFavorite(entry.item.id) ? "star.slash" : "star"
                            )
                        }
                        PlaylistContextMenu(item: entry.item)
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}
