import SwiftUI
import TunerCore

struct SettingsView: View {
    @Environment(AppState.self) private var state
    private let installedPlayers = ExternalPlayerLauncher.installedPlayers()

    var body: some View {
        Form {
            Section("Xtream Playback") {
                Picker(
                    "Default Stream Format",
                    selection: Binding(
                        get: { state.settings.defaultStreamFormat },
                        set: { value in state.updateSettings { $0.defaultStreamFormat = value } }
                    )
                ) {
                    ForEach(XtreamStreamFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }

                TextField(
                    "Default User-Agent",
                    text: Binding(
                        get: { state.settings.defaultUserAgent },
                        set: { value in state.updateSettings { $0.defaultUserAgent = value } }
                    )
                )

                Toggle(
                    "Show channel numbers",
                    isOn: Binding(
                        get: { state.settings.showChannelNumbers },
                        set: { value in state.updateSettings { $0.showChannelNumbers = value } }
                    )
                )
            }

            Section("External Player Handoff") {
                Picker(
                    "Preferred Player",
                    selection: Binding(
                        get: { state.settings.preferredExternalPlayer },
                        set: { value in state.updateSettings { $0.preferredExternalPlayer = value } }
                    )
                ) {
                    ForEach(ExternalPlayer.allCases) { player in
                        Text(player.displayName).tag(player)
                    }
                }

                Toggle(
                    "Auto-open raw .ts / .mkv streams externally",
                    isOn: Binding(
                        get: { state.settings.autoFallbackToExternalPlayer },
                        set: { value in state.updateSettings { $0.autoFallbackToExternalPlayer = value } }
                    )
                )

                HStack {
                    Text("Detected Players")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if installedPlayers.isEmpty {
                        Text("None (install IINA, VLC, or mpv)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(installedPlayers.map(\.player.displayName).joined(separator: ", "))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
            }

            Section("Cache & Maintenance") {
                HStack {
                    Text("Cached logos, posters, and Xtream catalogs")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Caches") {
                        Task { await state.clearCaches() }
                    }
                }
            }

            Section("Keyboard Shortcuts") {
                shortcutRow("Play / Pause", "Space")
                shortcutRow("Mute / Unmute", "M")
                shortcutRow("Fullscreen", "F")
                shortcutRow("Previous / Next Channel", "↑ / ↓")
                shortcutRow("Seek ±10s (VOD)", "← / →")
                shortcutRow("Floating Mini-Player", "⌘P")
                shortcutRow("Refresh Active Account", "⌘R")
                shortcutRow("Add Account", "⌘N")
                shortcutRow("Cycle Aspect Ratio", "⇧⌘A")
                shortcutRow("Open in External Player", "⇧⌘O")
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func shortcutRow(_ label: String, _ key: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(key)
                .font(.caption.monospaced().weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        }
    }
}
