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
                Button(appState.playerEngine.isPlaying ? "Pause (Space)" : "Play (Space)") {
                    appState.togglePlayback()
                }

                Button("Stop Playback") {
                    appState.stopPlayback()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(appState.playerEngine.currentItem == nil)

                Button(appState.playerEngine.isMuted ? "Unmute (M)" : "Mute (M)") {
                    appState.playerEngine.toggleMute()
                }

                Button(appState.playerEngine.isRecording ? "Stop Recording (R)" : "Start Recording (R)") {
                    appState.toggleLiveRecording()
                }
                .disabled(appState.playerEngine.currentItem?.isLive != true)

                Divider()

                Button("Previous Channel (↑)") {
                    appState.stepLiveChannel(by: -1)
                }

                Button("Next Channel (↓)") {
                    appState.stepLiveChannel(by: 1)
                }

                Button("Skip Back 10s (←)") {
                    _ = appState.performPlaybackKeyAction(.seekRelative(-10))
                }

                Button("Skip Forward 10s (→)") {
                    _ = appState.performPlaybackKeyAction(.seekRelative(10))
                }

                Divider()

                Button("Toggle Floating Mini-Player") {
                    appState.toggleMiniPlayer()
                }
                .keyboardShortcut("p", modifiers: .command)

                Button(appState.isPlayerFullscreen ? "Exit Video Fullscreen (F / Esc)" : "Video Fullscreen (F)") {
                    appState.togglePlayerFullscreen()
                }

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

            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") {
                    appState.showKeyboardShortcuts()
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
