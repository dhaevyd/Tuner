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
                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: NSColor(calibratedRed: 0.06, green: 0.065, blue: 0.08, alpha: 1)))
                }
                .searchable(
                    text: searchBinding,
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
        .alert("Stop Recording?", isPresented: $bindable.isRecordingStopConfirmationPresented) {
            Button("Stop Recording and Continue", role: .destructive) {
                state.confirmRecordingStopAndContinue()
            }
            Button("Cancel", role: .cancel) {
                state.cancelRecordingStopConfirmation()
            }
        } message: {
            Text("A live recording is in progress. Continuing will end the recording and save what has been recorded so far.")
        }
        .background(WindowAccessor { window in
            state.registerMainWindow(window)
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            state.handleWindowWillExitFullScreen()
        }
        .animation(.easeInOut(duration: 0.2), value: state.errorMessage)
        .animation(.easeInOut(duration: 0.2), value: state.bannerMessage)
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
    }

    private var searchBinding: Binding<String> {
        Binding(
            get: { state.searchText(for: state.selectedSection) },
            set: { state.setSearchText($0, for: state.selectedSection) }
        )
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

/// Captures the main app window from the main WindowGroup content so playback parking and
/// "bring main window forward" never guess from NSApp.windows.
private struct WindowAccessor: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowProbeView {
        let view = WindowProbeView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: WindowProbeView, context: Context) {
        nsView.onWindowChange = onWindowChange
        nsView.notifyIfNeeded()
    }
}

private final class WindowProbeView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?
    private weak var lastWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        notifyIfNeeded()
    }

    func notifyIfNeeded() {
        if lastWindow !== window {
            lastWindow = window
            onWindowChange?(window)
        }
    }
}
