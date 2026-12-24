import AppKit
import SwiftUI

@main
struct TunerApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("Tuner") {
            MainView()
                .environment(appState)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 620)
                .onAppear {
                    NSApp.appearance = NSAppearance(named: .darkAqua)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.playerEngine.flushProgress()
                    appState.flushPendingSettingsSave()
                    appState.flushPendingPersistence()
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Xtream Account…") {
                    appState.isAddAccountSheetPresented = true
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Refresh Active Account") {
                    Task { await appState.syncActiveAccount(includeEPG: true) }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(appState.activeAccount == nil || appState.isSyncing)
            }

            CommandMenu("Playback") {
                Button(appState.playerEngine.isPlaying ? "Pause" : "Play") {
                    appState.togglePlayback()
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(appState.isSearchFocused)

                Button("Stop Playback") {
                    appState.stopPlayback()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(appState.playerEngine.currentItem == nil)

                Button(appState.playerEngine.isMuted ? "Unmute" : "Mute") {
                    appState.playerEngine.toggleMute()
                }
                .keyboardShortcut("m", modifiers: [])
                .disabled(appState.isSearchFocused)

                Divider()

                Button("Previous Channel") {
                    appState.stepLiveChannel(by: -1)
                }
                .keyboardShortcut(.upArrow, modifiers: [])
                .disabled(appState.isSearchFocused)

                Button("Next Channel") {
                    appState.stepLiveChannel(by: 1)
                }
                .keyboardShortcut(.downArrow, modifiers: [])
                .disabled(appState.isSearchFocused)

                Button("Skip Back 10s") {
                    appState.playerEngine.skip(by: -10)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(appState.isSearchFocused)

                Button("Skip Forward 10s") {
                    appState.playerEngine.skip(by: 10)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(appState.isSearchFocused)

                Divider()

                Button("Toggle Floating Mini-Player") {
                    appState.toggleMiniPlayer()
                }
                .keyboardShortcut("p", modifiers: .command)

                Button(appState.isPlayerFullscreen ? "Exit Video Fullscreen" : "Video Fullscreen") {
                    appState.togglePlayerFullscreen()
                }
                .keyboardShortcut("f", modifiers: [])
                .disabled(appState.isSearchFocused)

                Button("Cycle Aspect Ratio") {
                    appState.playerEngine.cycleAspectRatio()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Divider()

                if let current = appState.playerEngine.currentItem {
                    Button("Open in External Player") {
                        appState.openInExternalPlayer(current)
                    }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                }
            }

            CommandMenu("Navigate") {
                Button("Live TV") { appState.selectedSection = .liveTV }
                    .keyboardShortcut("1", modifiers: .command)
                Button("TV Guide") { appState.selectedSection = .tvGuide }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Movies") { appState.selectedSection = .movies }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Series") { appState.selectedSection = .series }
                    .keyboardShortcut("4", modifiers: .command)
                Button("Favorites") { appState.selectedSection = .favorites }
                    .keyboardShortcut("5", modifiers: .command)
                Button("Playlists") { appState.selectedSection = .playlists }
                    .keyboardShortcut("6", modifiers: .command)
                Button("Accounts") { appState.selectedSection = .accounts }
                    .keyboardShortcut("7", modifiers: .command)
            }
        }

        Settings {
            SettingsView()
                .environment(appState)
                .preferredColorScheme(.dark)
                .frame(width: 540, height: 480)
        }
    }
}
