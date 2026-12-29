import Foundation

/// Personal totals supplied explicitly. A missing track has an unknown count.
public struct PlayCounts: Codable, Hashable, Sendable {
    public private(set) var values: [String: Int] = [:]

    public init() {}

    public subscript(_ id: TrackID) -> Int? {
        get { values[id.rawValue] }
        set { values[id.rawValue] = newValue }
    }

    public init(text: String) throws {
        var first = true
        for (lineNumber, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let row = line.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\u{feff}")))
            guard !row.isEmpty else { continue }
            let separator: Character = row.contains("\t") ? "\t" : row.contains(";") ? ";" : ","
            let fields = row.split(separator: separator, omittingEmptySubsequences: false).map { column in
                let value = column.trimmingCharacters(in: .whitespaces)
                if value.count >= 2, value.first == "\"", value.last == "\"" {
                    return String(value.dropFirst().dropLast())
                }
                return value
            }
            defer { first = false }
            if first, fields.map({ $0.lowercased() }) == ["spotify_uri", "plays"] { continue }
            guard fields.count == 2, let id = TrackID.parse(fields[0]) ?? TrackID(fields[0]), !id.isDemo,
                fields[1].utf8.allSatisfy({ (48...57).contains($0) }), let plays = Int(fields[1])
            else { throw LibraryError("Line \(lineNumber + 1) needs a Spotify track and a nonnegative whole number.") }
            guard self[id] == nil else {
                throw LibraryError("Line \(lineNumber + 1) repeats a track. Use one total per track.")
            }
            self[id] = plays
        }
        guard !values.isEmpty else { throw LibraryError("No play counts found.") }
    }

    public mutating func merge(_ incoming: PlayCounts) {
        values.merge(incoming.values) { _, new in new }
    }

    public func validate() throws {
        for (raw, count) in values {
            guard let id = TrackID(raw), !id.isDemo, count >= 0 else {
                throw LibraryError("Invalid personal play count.")
            }
        }
    }
}
