import Domain
import Foundation

/// A temporary smart search. Only explicit Cadence decisions are votes.
/// Spotify provides the search fields, never a listening history or a user model.
public struct PickRules: Sendable {
    public struct Pick: Sendable {
        public let track: TrackInfo
        public let reason: String?
    }

    private struct Choice: Sendable {
        let title: String
        let fields: Filters
        let love: Bool
    }

    private let choices: [Choice]
    private let excluded: Set<TrackID>

    public init(entries: [Entry], at now: Date, info: (TrackID) -> TrackInfo?) {
        var choices: [Choice] = []
        var excluded: Set<TrackID> = []
        for entry in entries {
            if entry.reaction != nil || entry.isSnoozed(at: now) { excluded.insert(entry.trackID) }
            guard let reaction = entry.reaction, reaction != .later, let track = info(entry.trackID) else { continue }
            choices.append(Choice(title: track.title, fields: Filters(track), love: reaction == .love))
        }
        self.choices = choices
        self.excluded = excluded
    }

    /// Each recording gets one vote per matching search, even when multiple credits match.
    /// A pass on the standard version must never cancel a request for a remix.
    public var queries: [String] {
        var votes: [String: Int] = [:]
        var order: [String] = []
        var fallback: [String] = []
        for choice in choices {
            let fields = choice.fields
            let artistQueries = fields.credits.map { Self.query("artist", $0.name) }
            var queries = artistQueries.map { $0 + fields.version.filter }
            if let suffix = fields.remix {
                queries.append(Self.query("track", suffix))
            }
            var seen: Set<String> = []
            for query in queries where seen.insert(query.nameKey).inserted {
                votes[query.nameKey, default: 0] += choice.love ? 1 : -1
                if choice.love { order.append(query) }
            }
            if choice.love, fields.version != .standard { fallback += artistQueries }
        }
        var seen: Set<String> = []
        let requests = order.filter { seen.insert($0.nameKey).inserted }
            .sorted { votes[$0.nameKey, default: 0] > votes[$1.nameKey, default: 0] }
        // Keep a search available when someone has both loved and passed that exact type.
        let preferred = requests.filter { votes[$0.nameKey, default: 0] > 0 }
        let broader = fallback.filter { votes[$0.nameKey] == nil && seen.insert($0.nameKey).inserted }
        return preferred + broader + requests.filter { votes[$0.nameKey, default: 0] == 0 }
    }

    private static func query(_ field: String, _ text: String) -> String {
        let value = text.replacingOccurrences(of: "\"", with: "").cleanedName
        // Leave room for the additional version filter within the catalog's 250-character limit.
        return "\(field):\"\(value.prefix(220))\""
    }

    public func rank(_ candidates: [TrackInfo], includeDecided: Bool = false) -> [Pick] {
        var seen = includeDecided ? Set<TrackID>() : excluded
        var matches: [(pick: Pick, votes: Int, broader: Int)] = []
        for track in candidates where seen.insert(track.id).inserted {
            let fields = Filters(track)
            var votes = 0
            var broader = 0
            var liked: String?
            var passed: String?
            var related: String?
            for choice in choices {
                let credit = fields.sharedCredit(with: choice.fields)
                let suffix = fields.remix.flatMap { $0.nameKey == choice.fields.remix?.nameKey ? $0 : nil }
                if fields.version == choice.fields.version, credit != nil || suffix != nil {
                    let match = suffix ?? credit.map { fields.version.description(for: $0) }
                    if choice.love {
                        votes += 1
                        liked = liked ?? match.map { "You loved “\(choice.title)” · \($0)" }
                    } else {
                        votes -= 1
                        passed = passed ?? match
                    }
                } else if choice.love, let credit {
                    broader += 1
                    related = related ?? credit
                }
            }
            let reason: String?
            if votes > 0 {
                reason = liked
            } else if votes < 0 {
                reason = passed.map { "Lower after a Pass · \($0)" }
            } else {
                reason = related.map { "Also with \($0)" }
            }
            matches.append((Pick(track: track, reason: reason), votes, broader))
        }
        // Stable sort leaves Spotify's order intact for equally requested results.
        return matches.sorted {
            $0.votes != $1.votes ? $0.votes > $1.votes : $0.broader > $1.broader
        }.map(\.pick)
    }
}

private struct Filters: Sendable {
    enum Version: String {
        case standard, remix, extended, edit
        var filter: String { self == .standard ? "" : " track:" + rawValue }

        func description(for artist: String) -> String {
            switch self {
            case .standard: "Tracks with \(artist)"
            case .remix: "Remixes with \(artist)"
            case .extended: "Extended mixes with \(artist)"
            case .edit: "Edits with \(artist)"
            }
        }
    }

    let credits: [ArtistCredit]
    let version: Version
    let remix: String?

    init(_ track: TrackInfo) {
        let name = track.primaryArtist ?? track.artist
        credits = track.credits.isEmpty && !name.isEmpty ? [ArtistCredit(name: name)] : track.credits

        // Match literal version labels, without guessing the producer from the order of credits.
        let separators = [" - ", " – ", " — ", " (", " ["]
        let title = track.title
        let start = separators.compactMap { title.range(of: $0, options: .backwards)?.upperBound }.max()
        let suffix = start.map { String(title[$0...]).trimmingCharacters(in: CharacterSet(charactersIn: ")]")).cleanedName }
        let words = (suffix ?? title).lowercased().split { !$0.isLetter && !$0.isNumber }
        if words.contains("remix") || words.contains("remixes") {
            version = .remix
            let generic: Set<Substring> = [
                "remix", "remixes", "extended", "radio", "edit", "original", "club", "mix", "short",
            ]
            remix = words.contains(where: { !generic.contains($0) }) ? suffix : nil
        } else if words.contains("extended") {
            version = .extended
            remix = nil
        } else {
            version = words.contains("edit") ? .edit : .standard
            remix = nil
        }
    }

    func sharedCredit(with other: Filters) -> String? {
        credits.first { artist in
            other.credits.contains { credit in
                if let a = artist.id, let b = credit.id { return a == b }
                return artist.name.nameKey == credit.name.nameKey
            }
        }?.name
    }
}
