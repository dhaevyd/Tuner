import Foundation

public struct EPGChannel: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let displayNames: [String]
    public let iconURL: URL?

    public init(id: String, displayNames: [String] = [], iconURL: URL? = nil) {
        self.id = id
        self.displayNames = displayNames
        self.iconURL = iconURL
    }
}

public struct EPGProgram: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let channelID: String
    public let title: String
    public let subtitle: String?
    public let description: String?
    public let category: String?
    public let iconURL: URL?
    public let start: Date
    public let end: Date
    public let hasArchive: Bool

    public init(
        id: String? = nil,
        channelID: String,
        title: String,
        subtitle: String? = nil,
        description: String? = nil,
        category: String? = nil,
        iconURL: URL? = nil,
        start: Date,
        end: Date,
        hasArchive: Bool = false
    ) {
        self.id = id ?? "\(channelID)|\(Int64(start.timeIntervalSince1970))|\(title)"
        self.channelID = channelID
        self.title = title.nilIfBlank ?? "Untitled"
        self.subtitle = subtitle?.nilIfBlank
        self.description = description?.nilIfBlank
        self.category = category?.nilIfBlank
        self.iconURL = iconURL
        self.start = start
        self.end = max(end, start)
        self.hasArchive = hasArchive
    }

    public var duration: TimeInterval {
        max(0, end.timeIntervalSince(start))
    }

    public var durationMinutes: Int {
        max(1, Int(ceil(duration / 60)))
    }

    public func isLive(at date: Date = Date()) -> Bool {
        start <= date && date < end
    }

    public func hasEnded(at date: Date = Date()) -> Bool {
        end <= date
    }

    public func progress(at date: Date = Date()) -> Double {
        guard duration > 0 else { return 0 }
        return min(1.0, max(0.0, date.timeIntervalSince(start) / duration))
    }
}

public struct NowNext: Sendable, Hashable {
    public let now: EPGProgram?
    public let next: EPGProgram?

    public init(now: EPGProgram?, next: EPGProgram?) {
        self.now = now
        self.next = next
    }
}

public struct EPGDatabase: Sendable {
    public let channels: [String: EPGChannel]
    public let programsByChannelID: [String: [EPGProgram]]
    public let lastUpdated: Date
    private let nameToChannelID: [String: String]
    private let lowercasedIDToCanonical: [String: String]

    public static let empty = EPGDatabase(channels: [:], programsByChannelID: [:], lastUpdated: .distantPast)

    public init(
        channels: [String: EPGChannel],
        programsByChannelID: [String: [EPGProgram]],
        lastUpdated: Date = Date()
    ) {
        self.channels = channels
        var sorted: [String: [EPGProgram]] = [:]
        sorted.reserveCapacity(programsByChannelID.count)
        for (channelID, list) in programsByChannelID {
            sorted[channelID] = list.sorted { lhs, rhs in
                if lhs.start == rhs.start { return lhs.end < rhs.end }
                return lhs.start < rhs.start
            }
        }
        self.programsByChannelID = sorted
        self.lastUpdated = lastUpdated

        var idLookup: [String: String] = [:]
        var nameLookup: [String: String] = [:]
        for (id, channel) in channels {
            idLookup[id.lowercased()] = id
            for name in channel.displayNames {
                let normalized = name.normalizedChannelKey
                if !normalized.isEmpty && nameLookup[normalized] == nil {
                    nameLookup[normalized] = id
                }
            }
        }
        for id in sorted.keys where idLookup[id.lowercased()] == nil {
            idLookup[id.lowercased()] = id
        }
        self.lowercasedIDToCanonical = idLookup
        self.nameToChannelID = nameLookup
    }

    public var isEmpty: Bool {
        programsByChannelID.isEmpty
    }

    public var totalProgramCount: Int {
        programsByChannelID.values.reduce(0) { $0 + $1.count }
    }

    public func resolveChannelID(for channel: LiveChannel) -> String? {
        if let epgID = channel.epgChannelID?.lowercased(), let canonical = lowercasedIDToCanonical[epgID] {
            return canonical
        }
        let normalizedName = channel.name.normalizedChannelKey
        if !normalizedName.isEmpty, let canonical = nameToChannelID[normalizedName] {
            return canonical
        }
        return nil
    }

    public func programs(for channel: LiveChannel) -> [EPGProgram] {
        guard let id = resolveChannelID(for: channel) else { return [] }
        return programsByChannelID[id] ?? []
    }

    public func programs(for channel: LiveChannel, from start: Date, to end: Date) -> [EPGProgram] {
        let all = programs(for: channel)
        guard !all.isEmpty else { return [] }
        return all.filter { $0.end > start && $0.start < end }
    }

    public func nowNext(for channel: LiveChannel, at date: Date = Date()) -> NowNext {
        let list = programs(for: channel)
        guard !list.isEmpty else { return NowNext(now: nil, next: nil) }

        var now: EPGProgram?
        var next: EPGProgram?
        for program in list {
            if program.isLive(at: date) {
                now = program
            } else if program.start > date {
                next = program
                break
            }
        }
        return NowNext(now: now, next: next)
    }

    public func merging(_ other: EPGDatabase) -> EPGDatabase {
        var mergedChannels = channels
        for (id, ch) in other.channels {
            mergedChannels[id] = ch
        }
        var mergedPrograms = programsByChannelID
        for (id, list) in other.programsByChannelID {
            var existing = mergedPrograms[id] ?? []
            var seen = Set(existing.map(\.id))
            for program in list where !seen.contains(program.id) {
                existing.append(program)
                seen.insert(program.id)
            }
            mergedPrograms[id] = existing
        }
        return EPGDatabase(
            channels: mergedChannels,
            programsByChannelID: mergedPrograms,
            lastUpdated: max(lastUpdated, other.lastUpdated)
        )
    }
}
