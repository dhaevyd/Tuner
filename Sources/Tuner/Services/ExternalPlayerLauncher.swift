import AppKit
import Foundation
import TunerCore

enum ExternalPlayerLauncher {
    struct InstalledPlayer: Identifiable {
        let player: ExternalPlayer
        let url: URL
        var id: String { player.rawValue }
    }

    static func installedPlayers() -> [InstalledPlayer] {
        var found: [InstalledPlayer] = []
        let candidates: [(ExternalPlayer, [String])] = [
            (.iina, ["/Applications/IINA.app", NSHomeDirectory() + "/Applications/IINA.app"]),
            (.vlc, ["/Applications/VLC.app", NSHomeDirectory() + "/Applications/VLC.app"]),
            (.mpv, ["/opt/homebrew/bin/mpv", "/usr/local/bin/mpv", "/Applications/mpv.app"])
        ]

        for (player, paths) in candidates {
            if let match = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
                found.append(InstalledPlayer(player: player, url: URL(fileURLWithPath: match)))
            }
        }
        return found
    }

    @discardableResult
    static func open(
        item: PlayableItem,
        preferred: ExternalPlayer = .auto
    ) -> Result<ExternalPlayer, LaunchError> {
        let available = installedPlayers()
        guard !available.isEmpty else {
            return .failure(.noPlayerInstalled)
        }

        let chosen: InstalledPlayer
        if preferred == .auto {
            chosen = available[0]
        } else if let exact = available.first(where: { $0.player == preferred }) {
            chosen = exact
        } else {
            chosen = available[0]
        }

        switch chosen.player {
        case .iina:
            launchIINA(url: item.streamURL, appURL: chosen.url, title: item.title)
        case .vlc:
            launchVLC(url: item.streamURL, appURL: chosen.url, userAgent: item.userAgent)
        case .mpv:
            launchMPV(url: item.streamURL, path: chosen.url.path, userAgent: item.userAgent, title: item.title)
        case .auto:
            return .failure(.noPlayerInstalled)
        }

        return .success(chosen.player)
    }

    private static func launchIINA(url: URL, appURL: URL, title: String) {
        var components = URLComponents()
        components.scheme = "iina"
        components.host = "weblink"
        components.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString)
        ]
        if let deepLink = components.url, NSWorkspace.shared.open(deepLink) {
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--no-stdin", url.absoluteString]
        NSWorkspace.shared.openApplication(at: appURL, configuration: config)
    }

    private static func launchVLC(url: URL, appURL: URL, userAgent: String?) {
        var args = [url.absoluteString]
        if let ua = userAgent?.nilIfBlank {
            args.append("--http-user-agent=\(ua)")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = args
        NSWorkspace.shared.openApplication(at: appURL, configuration: config)
    }

    private static func launchMPV(url: URL, path: String, userAgent: String?, title: String) {
        if path.hasSuffix(".app") {
            let config = NSWorkspace.OpenConfiguration()
            var args = ["--title=\(title)", url.absoluteString]
            if let ua = userAgent?.nilIfBlank {
                args.insert("--user-agent=\(ua)", at: 0)
            }
            config.arguments = args
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config)
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        var args = ["--force-media-title=\(title)"]
        if let ua = userAgent?.nilIfBlank {
            args.append("--user-agent=\(ua)")
        }
        args.append(url.absoluteString)
        process.arguments = args
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
    }

    enum LaunchError: LocalizedError {
        case noPlayerInstalled

        var errorDescription: String? {
            "No external player found. Install IINA, VLC, or mpv to open raw MPEG-TS/MKV streams."
        }
    }
}
