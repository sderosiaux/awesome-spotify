import Foundation

public indirect enum Rule: Hashable, Sendable {
    case all([Rule])
    case any([Rule])
    case not(Rule)
    case allTracks
    case tagsAll(Set<UUID>)
    case tagsAny(Set<UUID>)
    case tagsNone(Set<UUID>)
    case untagged
    case contains(String)
    case startsWith(String)
    case labelEmpty
    case within(Int)
    case older(Int)
    case snoozed(Bool)

    public func matches(_ entry: Entry, at now: Date) -> Bool {
        switch self {
        case .all(let children): children.allSatisfy { $0.matches(entry, at: now) }
        case .any(let children): children.contains { $0.matches(entry, at: now) }
        case .not(let child): !child.matches(entry, at: now)
        case .allTracks: true
        case .tagsAll(let tags): tags.isSubset(of: entry.tagIDs)
        case .tagsAny(let tags): !entry.tagIDs.isDisjoint(with: tags)
        case .tagsNone(let tags): entry.tagIDs.isDisjoint(with: tags)
        case .untagged: entry.tagIDs.isEmpty
        case .contains(let text): entry.label.localizedCaseInsensitiveContains(text)
        case .startsWith(let text): entry.label.range(of: text, options: [.anchored, .caseInsensitive]) != nil
        case .labelEmpty: entry.label.isEmpty
        case .within(let days): entry.addedAt <= now && now <= entry.cutoff(days)
        case .older(let days): now > entry.cutoff(days)
        case .snoozed(let active): entry.isSnoozed(at: now) == active
        }
    }

    public var usesActiveSnooze: Bool {
        switch self {
        case .all(let children), .any(let children): children.contains(where: \.usesActiveSnooze)
        case .not(let child): child.usesActiveSnooze
        case .snoozed(let active): active
        default: false
        }
    }

    public var tagIDs: Set<UUID> {
        switch self {
        case .all(let children), .any(let children): children.reduce(into: []) { $0.formUnion($1.tagIDs) }
        case .not(let child): child.tagIDs
        case .tagsAll(let ids), .tagsAny(let ids), .tagsNone(let ids): ids
        default: []
        }
    }

    var dayWindows: Set<Int> {
        switch self {
        case .all(let children), .any(let children): children.reduce(into: []) { $0.formUnion($1.dayWindows) }
        case .not(let child): child.dayWindows
        case .within(let days), .older(let days): [days]
        default: []
        }
    }

    public func validate(tags: [Tag]) throws {
        try validate(known: Set(tags.map(\.id)))
    }

    private func validate(known: Set<UUID>) throws {
        switch self {
        case .all(let children), .any(let children):
            guard !children.isEmpty else { throw LibraryError("Add a condition or choose All Tracks.") }
            for child in children { try child.validate(known: known) }
        case .not(let child):
            try child.validate(known: known)
        case .tagsAll(let ids), .tagsAny(let ids), .tagsNone(let ids):
            guard !ids.isEmpty else { throw LibraryError("Choose at least one tag.") }
            guard ids.isSubset(of: known) else { throw LibraryError("Replace the missing tag in this rule.") }
        case .contains(let text), .startsWith(let text):
            guard !text.cleanedName.isEmpty else { throw LibraryError("Enter a label to match.") }
        case .within(let days), .older(let days):
            guard days > 0, !days.multipliedReportingOverflow(by: 86_400).overflow else {
                throw LibraryError("Enter a valid positive number of days.")
            }
        default: break
        }
    }

    func replacing(_ from: UUID, with to: UUID) -> Rule {
        func replaced(_ ids: Set<UUID>) -> Set<UUID> {
            ids.contains(from) ? ids.subtracting([from]).union([to]) : ids
        }
        func replaced(_ children: [Rule]) -> [Rule] {
            var rewritten = Set<Rule>()
            let result = children.map { child in
                guard child.tagIDs.contains(from) else { return child }
                let updated = child.replacing(from, with: to)
                rewritten.insert(updated)
                return updated
            }
            var seen = Set<Rule>()
            return result.filter { !rewritten.contains($0) || seen.insert($0).inserted }
        }
        switch self {
        case .all(let children): return .all(replaced(children))
        case .any(let children): return .any(replaced(children))
        case .not(let child): return .not(child.replacing(from, with: to))
        case .tagsAll(let ids): return .tagsAll(replaced(ids))
        case .tagsAny(let ids): return .tagsAny(replaced(ids))
        case .tagsNone(let ids): return .tagsNone(replaced(ids))
        default: return self
        }
    }

    // A tag used on both sides of a negation may cancel a whole group or just one alternative.
    func polarities(of id: UUID, negated: Bool = false) -> Set<Bool> {
        switch self {
        case .all(let children), .any(let children):
            return children.reduce(into: []) { $0.formUnion($1.polarities(of: id, negated: negated)) }
        case .not(let child): return child.polarities(of: id, negated: !negated)
        case .tagsAll(let ids), .tagsAny(let ids): return ids.contains(id) ? [!negated] : []
        case .tagsNone(let ids): return ids.contains(id) ? [negated] : []
        default: return []
        }
    }
}

extension Entry {
    func cutoff(_ days: Int) -> Date {
        addedAt.addingTimeInterval(Double(days) * 86_400)
    }
}

public struct Explanation: Hashable, Sendable {
    public let text: String
    public let passed: Bool
    public let depth: Int
}

extension Rule {
    public func explain(_ entry: Entry, tags: [Tag], groups: [TagGroup] = [], at now: Date) -> [Explanation] {
        func names(_ ids: Set<UUID>) -> String {
            tags.filter { ids.contains($0.id) }.map { tag in
                guard let group = groups.first(where: { $0.id == tag.groupID }) else { return tag.name }
                return "\(group.name) › \(tag.name)"
            }.sorted().joined(separator: ", ")
        }
        var lines = [Explanation]()
        func visit(_ rule: Rule, depth: Int) {
            let text: String
            var nested: [Rule] = []
            switch rule {
            case .all(let rules):
                text = "Match all"
                nested = rules
            case .any(let rules):
                text = "Match any"
                nested = rules
            case .not(let child):
                text = "Exclude matches"
                nested = [child]
            case .allTracks: text = "All Tracks"
            case .tagsAll(let ids): text = "Has all of \(names(ids))"
            case .tagsAny(let ids): text = "Has any of \(names(ids))"
            case .tagsNone(let ids): text = "Has none of \(names(ids))"
            case .untagged: text = "Untagged"
            case .contains(let value): text = "Label contains “\(value)”"
            case .startsWith(let value): text = "Label starts with “\(value)”"
            case .labelEmpty: text = "Label is empty"
            case .within(let days): text = "Added in the past \(days) \(days == 1 ? "day" : "days")"
            case .older(let days): text = "Added over \(days) \(days == 1 ? "day" : "days") ago"
            case .snoozed(let active): text = active ? "Snoozed" : "Snooze inactive"
            }
            lines.append(Explanation(text: text, passed: rule.matches(entry, at: now), depth: depth))
            for child in nested { visit(child, depth: depth + 1) }
        }
        visit(self, depth: 0)
        return lines
    }
}

extension SmartPlaylist {
    public func validate(tags: [Tag]) throws {
        guard version == Self.currentVersion else {
            throw LibraryError("Unsupported rule version. Open a compatible Cadence release.")
        }
        guard !name.cleanedName.isEmpty else { throw LibraryError("Name this smart playlist.") }
        guard !sort.isEmpty, Set(sort.map(\.field)).count == sort.count else {
            throw LibraryError("Choose at least one sort field and use each field only once.")
        }
        if let limit, limit <= 0 { throw LibraryError("Enter a positive track limit.") }
        try rule.validate(tags: tags)
    }

    public func results(in entries: [Entry], at now: Date) -> [Entry] {
        let includeHidden = includeSnoozed || rule.usesActiveSnooze
        var matches = entries.filter {
            (includeHidden || !$0.isSnoozed(at: now)) && rule.matches($0, at: now)
        }
        matches.sort { a, b in
            for key in sort {
                let order: ComparisonResult
                switch key.field {
                case .addedAt:
                    order = a.addedAt.compare(b.addedAt)
                case .label:
                    if a.label.isEmpty != b.label.isEmpty { return b.label.isEmpty }
                    order = a.label.caseInsensitiveCompare(b.label)
                }
                if order != .orderedSame {
                    return key.direction == .asc ? order == .orderedAscending : order == .orderedDescending
                }
            }
            return a.id < b.id
        }
        if let limit, limit > 0, matches.count > limit { matches.removeLast(matches.count - limit) }
        return matches
    }
}
