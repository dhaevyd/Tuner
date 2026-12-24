import AppKit
import SwiftUI

struct MainView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var bindable = state

        ZStack(alignment: .bottom) {
            if state.accounts.isEmpty {
                onboardingView
            } else {
                NavigationSplitView {
                    SidebarView()
                        .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
                } detail: {
                    ZStack(alignment: .bottomTrailing) {
                        detailContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: NSColor(calibratedRed: 0.06, green: 0.065, blue: 0.08, alpha: 1)))

                        if state.shouldShowDockedPlayer {
                            PlayerStageView(isCompact: true, surface: .docked)
                                .frame(width: 340, height: 191)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
                                .padding(18)
                                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomTrailing)))
                        }
                    }
                }
                .searchable(
                    text: $bindable.searchQuery,
                    placement: .toolbar,
                    prompt: searchPrompt
                )
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        if state.isSyncing || state.isSyncingEPG {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(state.isSyncing ? "Syncing…" : "Updating EPG…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if state.accounts.count > 1 {
                            Menu {
                                ForEach(state.accounts) { account in
                                    Button {
                                        state.selectAccount(account.id)
                                    } label: {
                                        if account.id == state.activeAccount?.id {
                                            Label(account.name, systemImage: "checkmark")
                                        } else {
                                            Text(account.name)
                                        }
                                    }
                                }
                            } label: {
                                Label(state.activeAccount?.name ?? "Account", systemImage: "server.rack")
                            }
                        }

                        Button {
                            Task { await state.syncActiveAccount(includeEPG: true) }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(state.isSyncing || state.activeAccount == nil)
                        .help("Refresh channels, VOD, series & EPG (⌘R)")

                        Button {
                            state.isAddAccountSheetPresented = true
                        } label: {
                            Label("Add Account", systemImage: "plus")
                        }
                        .help("Add Xtream Codes Account (⌘N)")
                    }
                }
            }

            if let error = state.errorMessage {
                ToastBannerView(message: error, isError: true) {
                    state.errorMessage = nil
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let info = state.bannerMessage {
                ToastBannerView(message: info, isError: false) {
                    state.bannerMessage = nil
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: info) {
                    try? await Task.sleep(nanoseconds: 3_500_000_000)
                    if state.bannerMessage == info {
                        state.bannerMessage = nil
                    }
                }
            }
        }
        .sheet(isPresented: $bindable.isAddAccountSheetPresented) {
            AddAccountSheet()
                .environment(state)
        }
        .sheet(isPresented: $bindable.isNewPlaylistSheetPresented) {
            NewPlaylistSheet(initialItem: state.pendingPlaylistItem)
                .environment(state)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            state.handleWindowWillExitFullScreen()
        }
        .animation(.easeInOut(duration: 0.2), value: state.errorMessage)
        .animation(.easeInOut(duration: 0.2), value: state.bannerMessage)
        .animation(.easeInOut(duration: 0.2), value: state.shouldShowDockedPlayer)
    }

    @ViewBuilder
    private var detailContent: some View {
        Group {
            switch state.selectedSection {
            case .liveTV:
                LiveTVView()
            case .tvGuide:
                TVGuideView()
            case .movies:
                MoviesView()
            case .series:
                SeriesView()
            case .favorites:
                FavoritesView()
            case .playlists:
                PlaylistsView()
            case .downloads:
                DownloadsView()
            case .recents:
                RecentsView()
            case .accounts:
                AccountsView()
            case .settings:
                SettingsView()
            }
        }
        .overlay {
            if state.isSyncing && state.liveChannels.isEmpty && state.movies.isEmpty && state.series.isEmpty {
                CatalogLoadingView(status: state.syncStatusText)
                    .transition(.opacity)
            }
        }
    }

    private var searchPrompt: String {
        switch state.selectedSection {
        case .liveTV, .tvGuide: return "Search channels or programmes"
        case .movies: return "Search movies"
        case .series: return "Search series"
        default: return "Search"
        }
    }

    private var onboardingView: some View {
        VStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.indigo, .blue, .cyan],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 84, height: 84)
                Image(systemName: "play.tv.fill")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .shadow(color: .blue.opacity(0.35), radius: 24, y: 10)

            VStack(spacing: 6) {
                Text("Welcome to Tuner")
                    .font(.largeTitle.bold())
                Text("A native macOS IPTV client built for Xtream Codes — Live TV, TV Guide, Movies, Series, Catch-up, and Floating Mini-Player.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            Button {
                state.isAddAccountSheetPresented = true
            } label: {
                Label("Add Xtream Codes Account", systemImage: "plus.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            HStack(spacing: 22) {
                featurePill("lock.shield", "Keychain Secured")
                featurePill("bolt.horizontal", "Instant Short EPG")
                featurePill("pip.enter", "Floating Mini-Player")
                featurePill("arrow.up.right.square", "IINA / VLC / mpv Handoff")
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: NSColor(calibratedRed: 0.055, green: 0.06, blue: 0.08, alpha: 1)))
    }

    private func featurePill(_ icon: String, _ label: String) -> some View {
        Label(label, systemImage: icon)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
