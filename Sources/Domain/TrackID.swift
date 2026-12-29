import Foundation

public enum RecordingCode {
    public static func normalized(_ value: String) -> String? {
        let code = value.cleanedName.uppercased().replacingOccurrences(of: "-", with: "")
        guard code.wholeMatch(of: #/[A-Z]{2}[A-Z0-9]{3}[0-9]{7}/#) != nil else { return nil }
        return code
    }
}

public struct TrackID: Hashable, Sendable, Codable {
    public let rawValue: String

    public init?(_ raw: String) {
        guard raw.utf8.count == 22,
            raw.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { return nil }
        rawValue = raw
    }

    public var isDemo: Bool { rawValue.hasPrefix("CadenceDemo") }
    public var uri: String { "spotify:track:" + rawValue }
    public var url: URL { URL(string: "https://open.spotify.com/track/" + rawValue)! }

    public static func parse(_ input: String) -> TrackID? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "spotify:track:"
        if text.hasPrefix(prefix) { return TrackID(String(text.dropFirst(prefix.count))) }
        guard text.lowercased().hasPrefix("https://open.spotify.com/"),
            let url = URLComponents(string: text, encodingInvalidCharacters: false),
            url.host?.lowercased() == "open.spotify.com", url.port == nil, url.user == nil,
            let match = url.percentEncodedPath.wholeMatch(
                of: #/\/(?:intl-[a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,4})?\/)?track\/([a-zA-Z0-9]{22})\/?/#
            )
        else { return nil }
        return TrackID(String(match.output.1))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let valid = TrackID(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid track ID.")
        }
        self = valid
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ImportPreview: Sendable {
    public private(set) var accepted: [Entry] = []
    public private(set) var duplicateCount = 0
    public private(set) var invalidCount = 0

    public init(_ text: String, existing: [Entry], at now: Date = Date()) {
        var seen = Set(existing.lazy.filter { $0.provenance != .provider }.map(\.trackID))
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let link = fields.first else { continue }
            guard let id = TrackID.parse(String(link)), !id.isDemo else {
                invalidCount += 1
                continue
            }
            guard seen.insert(id).inserted else {
                duplicateCount += 1
                continue
            }
            let label = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespaces) : ""
            accepted.append(Entry(trackID: id, label: label, addedAt: now))
        }
    }
}
