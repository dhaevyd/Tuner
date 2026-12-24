import Foundation

/// Single sanitiser for everything that can reach the playback log or a user-visible error box.
/// It redacts any http(s) URL it finds, masks account credentials passed as secrets, and
/// summarises errors without ever including raw URLs or credentials.
public enum PlaybackLogSanitizer {
    private static let xtreamSegments: Set<String> = ["live", "movie", "series", "timeshift"]

    /// Redacted form of a URL: credentials and prefixes are masked, the query string is stripped.
    public static func redactedURL(_ url: URL) -> String {
        if url.isFileURL {
            let name = url.lastPathComponent
            return name.isEmpty ? "file://<redacted>" : "file://<redacted>/\(name)"
        }
        let scheme = url.scheme?.lowercased() ?? "http"
        let host = url.host ?? ""
        let port = url.port.map { ":\($0)" } ?? ""
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        // Standard Xtream shape: /{live|movie|series|timeshift}/{user}/{pass}/{tail...}
        if let first = parts.first,
           xtreamSegments.contains(first.lowercased()) {
            if parts.count >= 4 {
                let tail = parts.dropFirst(3).joined(separator: "/")
                return "\(scheme)://\(host)\(port)/\(first)/***/***/\(tail)"
            }
            if parts.count == 3 {
                return "\(scheme)://\(host)\(port)/\(first)/***/***"
            }
        }

        // Prefixed base path or non-standard shape (direct_source, tokens, ...):
        // mask every path segment except the last and never include the query string.
        guard let last = parts.last else {
            return "\(scheme)://\(host)\(port)"
        }
        let masked = parts.dropLast().map { _ in "***" }
        let path = "/" + (masked + [last]).joined(separator: "/")
        return "\(scheme)://\(host)\(port)\(path)"
    }

    /// Sanitises free-form text: replaces every http(s)://… substring with its redacted form
    /// and masks every occurrence of the supplied secrets (raw and percent-encoded).
    public static func sanitize(_ text: String, secrets: [String] = []) -> String {
        var result = redactURLs(in: text)
        for secret in expandedSecrets(secrets) {
            result = result.replacingOccurrences(of: secret, with: "***", options: .literal)
        }
        return result
    }

    /// NSError-safe summary: domain and code only.
    public static func errorSummary(domain: String, code: Int) -> String {
        "\(domain) (\(code))"
    }

    private static func expandedSecrets(_ secrets: [String]) -> [String] {
        var values = Set<String>()
        for secret in secrets where !secret.isEmpty {
            values.insert(secret)
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), encoded != secret {
                values.insert(encoded)
            }
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed), encoded != secret {
                values.insert(encoded)
            }
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics), encoded != secret {
                values.insert(encoded)
            }
        }
        // Longest first so a longer credential is not partially masked by a shorter one.
        return values.sorted { $0.count > $1.count }
    }

    private static func redactURLs(in text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "https?://[^\\s\"'<>()\\[\\]]+",
            options: [.caseInsensitive]
        ) else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var output = ""
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            let candidate = ns.substring(with: range)
            if let url = URL(string: candidate) {
                output += redactedURL(url)
            } else {
                output += fallbackRedact(candidate)
            }
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }

    private static func fallbackRedact(_ raw: String) -> String {
        let withoutQuery = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        let schemeSplit = withoutQuery.split(separator: "://", maxSplits: 1, omittingEmptySubsequences: false)
        let scheme = schemeSplit.first.map(String.init) ?? "http"
        let rest = schemeSplit.count > 1 ? String(schemeSplit[1]) : ""
        let host = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let pathPart = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first.map(String.init) ?? ""
        let segments = pathPart.split(separator: "/").map(String.init)
        guard let last = segments.last else {
            return "\(scheme)://\(host)"
        }
        if let first = segments.first, xtreamSegments.contains(first.lowercased()) {
            if segments.count >= 4 {
                let tail = segments.dropFirst(3).joined(separator: "/")
                return "\(scheme)://\(host)/\(first)/***/***/\(tail)"
            }
            if segments.count == 3 {
                return "\(scheme)://\(host)/\(first)/***/***"
            }
        }
        let masked = segments.dropLast().map { _ in "***" }
        return "\(scheme)://\(host)/" + (masked + [last]).joined(separator: "/")
    }
}
