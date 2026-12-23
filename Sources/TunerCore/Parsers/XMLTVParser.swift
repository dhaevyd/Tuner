import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public enum XMLTVParser {
    public static func parse(data: Data) throws -> EPGDatabase {
        let decompressed = GzipDecompressor.decompressIfGzipped(data)
        let delegate = XMLTVParserDelegate()
        let parser = XMLParser(data: decompressed)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            if let error = parser.parserError {
                throw error
            }
            throw NSError(
                domain: "TunerCore.XMLTVParser",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to parse XMLTV guide data."]
            )
        }
        return EPGDatabase(
            channels: delegate.channels,
            programsByChannelID: delegate.programsByChannelID,
            lastUpdated: Date()
        )
    }

    public static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 12 else { return nil }

        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let timestamp = String(parts[0])
        let tzPart = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : "+0000"

        let chars = Array(timestamp)
        guard chars.count >= 12 else { return nil }

        func intSlice(_ start: Int, _ end: Int) -> Int? {
            guard end <= chars.count else { return nil }
            return Int(String(chars[start..<end]))
        }

        guard let year = intSlice(0, 4),
              let month = intSlice(4, 6),
              let day = intSlice(6, 8),
              let hour = intSlice(8, 10),
              let minute = intSlice(10, 12) else {
            return nil
        }
        let second = chars.count >= 14 ? (intSlice(12, 14) ?? 0) : 0

        let offsetSeconds = parseTimeZoneOffset(tzPart) ?? 0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: offsetSeconds) ?? TimeZone(secondsFromGMT: 0)!

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second

        return calendar.date(from: components)
    }

    private static func parseTimeZoneOffset(_ tz: String) -> Int? {
        let clean = tz.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if clean.isEmpty || clean == "Z" || clean == "UTC" || clean == "GMT" {
            return 0
        }
        let sign: Int
        var digits: String
        if clean.hasPrefix("+") {
            sign = 1
            digits = String(clean.dropFirst())
        } else if clean.hasPrefix("-") {
            sign = -1
            digits = String(clean.dropFirst())
        } else {
            return nil
        }
        digits = digits.replacingOccurrences(of: ":", with: "")
        guard digits.count >= 2 else { return nil }
        let hours = Int(digits.prefix(2)) ?? 0
        let mins = digits.count >= 4 ? (Int(digits.dropFirst(2).prefix(2)) ?? 0) : 0
        return sign * (hours * 3600 + mins * 60)
    }
}

private final class XMLTVParserDelegate: NSObject, XMLParserDelegate {
    var channels: [String: EPGChannel] = [:]
    var programsByChannelID: [String: [EPGProgram]] = [:]

    private var currentText = ""

    private var currentChannelID: String?
    private var currentChannelNames: [String] = []
    private var currentChannelIcon: URL?

    private var inProgramme = false
    private var progChannelID: String?
    private var progStart: Date?
    private var progStop: Date?
    private var progTitle = ""
    private var progSubtitle = ""
    private var progDesc = ""
    private var progCategory = ""
    private var progIcon: URL?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""

        switch elementName {
        case "channel":
            currentChannelID = attributeDict["id"]?.nilIfBlank
            currentChannelNames = []
            currentChannelIcon = nil

        case "programme":
            inProgramme = true
            progChannelID = attributeDict["channel"]?.nilIfBlank
            progStart = attributeDict["start"].flatMap { XMLTVParser.parseDate($0) }
            progStop = attributeDict["stop"].flatMap { XMLTVParser.parseDate($0) }
            progTitle = ""
            progSubtitle = ""
            progDesc = ""
            progCategory = ""
            progIcon = nil

        case "icon":
            if let src = attributeDict["src"]?.nilIfBlank, let url = URL(string: src) {
                if inProgramme {
                    progIcon = progIcon ?? url
                } else if currentChannelID != nil {
                    currentChannelIcon = currentChannelIcon ?? url
                }
            }

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inProgramme {
            switch elementName {
            case "title":
                if progTitle.isEmpty { progTitle = trimmed }
            case "sub-title":
                if progSubtitle.isEmpty { progSubtitle = trimmed }
            case "desc":
                if progDesc.isEmpty { progDesc = trimmed }
            case "category":
                if progCategory.isEmpty { progCategory = trimmed }
            case "programme":
                if let channelID = progChannelID, let start = progStart {
                    let end = progStop ?? start.addingTimeInterval(3600)
                    let program = EPGProgram(
                        channelID: channelID,
                        title: progTitle.isEmpty ? "Untitled" : progTitle,
                        subtitle: progSubtitle,
                        description: progDesc,
                        category: progCategory,
                        iconURL: progIcon,
                        start: start,
                        end: end
                    )
                    programsByChannelID[channelID, default: []].append(program)
                }
                inProgramme = false
                progChannelID = nil
                progStart = nil
                progStop = nil
            default:
                break
            }
        } else if currentChannelID != nil {
            switch elementName {
            case "display-name":
                if !trimmed.isEmpty { currentChannelNames.append(trimmed) }
            case "channel":
                if let id = currentChannelID {
                    channels[id] = EPGChannel(
                        id: id,
                        displayNames: currentChannelNames,
                        iconURL: currentChannelIcon
                    )
                }
                currentChannelID = nil
                currentChannelNames = []
                currentChannelIcon = nil
            default:
                break
            }
        }

        currentText = ""
    }
}
