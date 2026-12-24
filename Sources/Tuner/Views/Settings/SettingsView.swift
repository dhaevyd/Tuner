import SwiftUI
import TunerCore

struct SettingsView: View {
    @Environment(AppState.self) private var state
    private let installedPlayers = ExternalPlayerLauncher.installedPlayers()

    var body: some View {
        Form {
            Section("Xtream Playback") {
                Picker(
                    "Playback Engine",
                    selection: Binding(
                        get: { state.settings.playbackBackend },
                        set: { value in state.updateSettings { $0.playbackBackend = value } }
                    )
                ) {
                    ForEach(PlaybackBackend.allCases) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }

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
                    ),
                    prompt: Text("Blank = Native AVPlayer")
                )

                HStack(spacing: 6) {
                    Text("Presets:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach([
                        ("Native", ""),
                        ("IPTVSmarters", "IPTVSmartersPro"),
                        ("TiviMate", "TiviMate/4.7.0"),
                        ("VLC", "VLC/3.0.21 LibVLC/3.0.21"),
                        ("okhttp", "okhttp/4.9.3")
                    ], id: \.0) { label, value in
                        Button(label) {
                            state.updateSettings { $0.defaultUserAgent = value }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Picker(
                    "Stream Buffer Profile",
                    selection: Binding(
                        get: { state.settings.bufferProfile },
                        set: { value in state.updateSettings { $0.bufferProfile = value } }
                    )
                ) {
                    ForEach(StreamBufferProfile.allCases) { profile in
                        Text(profile.displayName).tag(profile)
                    }
                }

                Toggle(
                    "Auto-play next series episode",
                    isOn: Binding(
                        get: { state.settings.autoPlayNextEpisode },
                        set: { value in state.updateSettings { $0.autoPlayNextEpisode = value } }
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

            Section("Language & Content") {
                Picker(
                    "Preferred Language",
                    selection: Binding(
                        get: { state.settings.preferredLanguage },
                        set: { value in state.updateSettings { $0.preferredLanguage = value } }
                    )
                ) {
                    ForEach(PreferredLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }

                Text("Pulls matching categories, channels, movies, series, and favorites to the top of every section.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

            Section("Recordings") {
                Toggle(
                    "Convert recordings to MP4 automatically",
                    isOn: Binding(
                        get: { state.settings.autoConvertRecordingsToMP4 },
                        set: { value in state.updateSettings { $0.autoConvertRecordingsToMP4 = value } }
                    )
                )

                Toggle(
                    "Delete the original .ts after a successful conversion",
                    isOn: Binding(
                        get: { state.settings.deleteOriginalTSAfterMP4Conversion },
                        set: { value in state.updateSettings { $0.deleteOriginalTSAfterMP4Conversion = value } }
                    )
                )
                .disabled(!state.settings.autoConvertRecordingsToMP4)

                Text("MP4 exports remux video and audio without re-encoding. Original recordings are kept unless the delete option is on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

            Section("Diagnostics") {
                HStack {
                    Text("Playback event log at ~/Library/Logs/Tuner/playback.log")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy Playback Log") {
                        PlaybackLog.shared.copyToClipboard()
                    }
                    Button("Reveal Log in Finder") {
                        PlaybackLog.shared.revealLogInFinder()
                    }
                }
            }

            Section("Keyboard Shortcuts") {
                ForEach(PlaybackKeyboard.shortcutGroups, id: \.group) { section in
                    ForEach(section.shortcuts) { shortcut in
                        shortcutRow(shortcut.action, shortcut.keys)
                    }
                }
                HStack {
                    Spacer()
                    Button("Show All Keyboard Shortcuts…") {
                        state.showKeyboardShortcuts()
                    }
                }
            }

            Section("About") {
                HStack {
                    Text("Version")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(appVersionLabel)
                        .font(.caption.monospaced())
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var appVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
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
