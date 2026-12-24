import Foundation

/// Single sanitiser for everything that can reach the playback log or a user-visible error box.
/// It redacts any http(s) URL it finds, masks account credentials passed as secrets, and
/// summarises errors without ever including raw URLs or credentials.
public enum PlaybackLogSanitizer {
    private static let xtreamSegments: Set<String> = ["live", "movie", "series", "timeshift"]
    private static let knownMediaExtensions: Set<String> = [
        "ts", "m3u8", "mp4", "mkv", "avi", "mov", "m4v", "webm", "flv", "mp3",
        "aac", "m4a", "wav", "ogg", "mpg", "mpeg", "3gp", "m2ts", "mts", "divx",
        "wmv", "vob", "rmvb", "m3u", "pls"
    ]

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
        guard let masked = maskedPath(segments: parts) else {
            return "\(scheme)://\(host)\(port)"
        }
        return "\(scheme)://\(host)\(port)\(masked)"
    }

    /// Sanitises free-form text: replaces every http(s)://… substring with its redacted form
    /// and masks every occurrence of the supplied secrets (raw and percent-encoded).
    public static func sanitize(_ text: String, secrets: [String] = []) -> String {
        var result = redactURLs(in: text)
        for pattern in expandedSecrets(secrets) {
            result = mask(pattern, in: result)
        }
        return result
    }

    /// NSError-safe summary: domain and code only.
    public static func errorSummary(domain: String, code: Int) -> String {
        "\(domain) (\(code))"
    }

    // MARK: - URL Shaping

    private static func maskedPath(segments: [String]) -> String? {
        guard let last = segments.last else { return nil }

        // Standard Xtream shape: /{live|movie|series|timeshift}/{user}/{pass}/{tail...}
        if let first = segments.first, xtreamSegments.contains(first.lowercased()) {
            if segments.count >= 4 {
                let tail = segments.dropFirst(3).joined(separator: "/")
                return "/\(first)/***/***/\(tail)"
            }
            if segments.count == 3 {
                return "/\(first)/***/***"
            }
        }

        // A 2-segment unknown path may be user/pass or a token: mask everything.
        if segments.count == 2 {
            return "/***/***"
        }

        // For other shapes keep the last segment only when it really looks like a media file
        // (known extension and not a long opaque token); otherwise mask every segment.
        guard shouldKeepLastSegment(last) else {
            return "/" + segments.map { _ in "***" }.joined(separator: "/")
        }
        let masked = segments.dropLast().map { _ in "***" }
        return "/" + (masked + [last]).joined(separator: "/")
    }

    private static func shouldKeepLastSegment(_ segment: String) -> Bool {
        let fileExtension = (segment as NSString).pathExtension.lowercased()
        guard knownMediaExtensions.contains(fileExtension) else { return false }
        return !looksLikeToken(segment)
    }

    private static func looksLikeToken(_ segment: String) -> Bool {
        let base = (segment as NSString).deletingPathExtension
        guard base.count >= 20 else { return false }
        let scalars = base.unicodeScalars
        let alphanumericOnly = scalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
        let hasDigit = base.contains(where: { $0.isNumber })
        return alphanumericOnly && hasDigit
    }

    // MARK: - Secrets

    private struct SecretPattern {
        let value: String
        let requiresBoundary: Bool
        let caseInsensitive: Bool
    }

    private static func expandedSecrets(_ secrets: [String]) -> [SecretPattern] {
        var patterns: [String: SecretPattern] = [:]
        func insert(_ value: String, requiresBoundary: Bool, caseInsensitive: Bool) {
            guard !value.isEmpty else { return }
            if let existing = patterns[value] {
                patterns[value] = SecretPattern(
                    value: value,
                    requiresBoundary: existing.requiresBoundary && requiresBoundary,
                    caseInsensitive: existing.caseInsensitive || caseInsensitive
                )
            } else {
                patterns[value] = SecretPattern(
                    value: value,
                    requiresBoundary: requiresBoundary,
                    caseInsensitive: caseInsensitive
                )
            }
        }

        for secret in secrets where !secret.isEmpty {
            let boundaryRequired = secret.count < 4
            insert(secret, requiresBoundary: boundaryRequired, caseInsensitive: false)
            let encodedVariants = [
                secret.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
            ]
            for encoded in encodedVariants.compactMap({ $0 }) where encoded != secret {
                insert(encoded, requiresBoundary: boundaryRequired, caseInsensitive: true)
            }
        }
        // Longest first so a longer credential is not partially masked by a shorter one.
        return patterns.values.sorted { $0.value.count > $1.value.count }
    }

    private static func mask(_ pattern: SecretPattern, in text: String) -> String {
        let options: String.CompareOptions = pattern.caseInsensitive ? [.caseInsensitive] : [.literal]
        guard pattern.requiresBoundary else {
            return text.replacingOccurrences(of: pattern.value, with: "***", options: options)
        }
        let escaped = NSRegularExpression.escapedPattern(for: pattern.value)
        let regexPattern = "(?<![\\p{L}\\p{N}._-])\(escaped)(?![\\p{L}\\p{N}._-])"
        var regexOptions: NSRegularExpression.Options = []
        if pattern.caseInsensitive {
            regexOptions.insert(.caseInsensitive)
        }
        guard let regex = try? NSRegularExpression(pattern: regexPattern, options: regexOptions) else {
            return text
        }
        let length = (text as NSString).length
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: NSRange(location: 0, length: length),
            withTemplate: "***"
        )
    }

    // MARK: - URL Redaction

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
        let slashIndex = rest.firstIndex(of: "/")
        let authorityRaw = slashIndex.map { String(rest[..<$0]) } ?? rest
        let pathPart = slashIndex.map { String(rest[rest.index(after: $0)...]) } ?? ""

        // Strip malformed user:pass@ userinfo before the host.
        let host: String
        if let atIndex = authorityRaw.lastIndex(of: "@") {
            host = String(authorityRaw[authorityRaw.index(after: atIndex)...])
        } else {
            host = authorityRaw
        }
        let segments = pathPart.split(separator: "/").map(String.init)
        guard let masked = maskedPath(segments: segments) else {
            return "\(scheme)://\(host)"
        }
        return "\(scheme)://\(host)\(masked)"
    }
}
