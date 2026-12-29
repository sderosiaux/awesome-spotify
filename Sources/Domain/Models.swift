import Foundation

extension String {
    public var cleanedName: String {
        precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public var nameKey: String {
        cleanedName.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

public enum Provenance: String, Codable, Sendable {
    case personal, provider, demo
}

public enum Reaction: String, Codable, Hashable, Sendable, CaseIterable {
    case love, later, pass
}

public struct Entry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var trackID: TrackID
    public var label: String
    public var tagIDs: Set<UUID>
    public var addedAt: Date
    public var snoozedUntil: Date?
    public var provenance: Provenance
    public var reaction: Reaction?

    public init(
        id: UUID = UUID(), trackID: TrackID, label: String = "", tagIDs: Set<UUID> = [],
        addedAt: Date = Date(), snoozedUntil: Date? = nil, provenance: Provenance = .personal, reaction: Reaction? = nil
    ) {
        self.id = id
        self.trackID = trackID
        self.label = label
        self.tagIDs = tagIDs
        self.addedAt = addedAt
        self.snoozedUntil = snoozedUntil
        self.provenance = provenance
        self.reaction = reaction
    }

    public func isSnoozed(at now: Date) -> Bool {
        guard let snoozedUntil else { return false }
        return now < snoozedUntil
    }
}

public struct Tag: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var groupID: UUID?

    public init(id: UUID = UUID(), name: String, groupID: UUID? = nil) {
        self.id = id
        self.name = name.cleanedName
        self.groupID = groupID
    }
}

public struct TagGroup: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name.cleanedName
    }
}

public enum Source: Codable, Hashable, Sendable {
    case all, untagged, snoozed
    case reaction(Reaction)
    case tag(UUID)
    case playlist(UUID)
    case search, saved, playlists

    public var isProviderSource: Bool {
        switch self {
        case .search, .saved, .playlists: true
        default: false
        }
    }
}

public struct SortKey: Codable, Hashable, Sendable {
    public enum Field: String, Codable, CaseIterable, Sendable { case addedAt, label }
    public enum Direction: String, Codable, CaseIterable, Sendable { case asc, desc }
    public var field: Field
    public var direction: Direction

    public init(field: Field, direction: Direction) {
        self.field = field
        self.direction = direction
    }
}

public struct SmartPlaylist: Identifiable, Codable, Hashable, Sendable {
    public static let currentVersion = 1
    public var id: UUID
    public var version: Int
    public var name: String
    public var rule: Rule
    public var includeSnoozed: Bool
    public var sort: [SortKey]
    public var limit: Int?

    enum CodingKeys: String, CodingKey {
        case id, version, name, includeSnoozed, sort, limit
        case rule = "where"
    }

    public init(
        id: UUID = UUID(), name: String, rule: Rule, includeSnoozed: Bool = false,
        sort: [SortKey] = [.init(field: .addedAt, direction: .desc)], limit: Int? = nil
    ) {
        self.id = id
        version = Self.currentVersion
        self.name = name.cleanedName
        self.rule = rule
        self.includeSnoozed = includeSnoozed || rule.usesActiveSnooze
        self.sort = sort
        self.limit = limit
    }
}

public struct LibraryError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}
