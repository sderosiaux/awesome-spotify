import Foundation

public struct Library: Sendable, Codable, Hashable {
    public var entries: [Entry]
    public var groups: [TagGroup]
    public var tags: [Tag]
    public var playlists: [SmartPlaylist]
    public var pins: [Source]
    public var playCounts: PlayCounts?

    public init(
        entries: [Entry] = [], groups: [TagGroup] = [], tags: [Tag] = [],
        playlists: [SmartPlaylist] = [], pins: [Source] = []
    ) {
        self.entries = entries
        self.groups = groups
        self.tags = tags
        self.playlists = playlists
        self.pins = pins
    }

    public func results(for source: Source, at now: Date) -> [Entry] {
        switch source {
        case .all: entries
        case .untagged: entries.filter { $0.tagIDs.isEmpty && !$0.isSnoozed(at: now) }
        case .snoozed: entries.filter { $0.isSnoozed(at: now) }
        case .reaction(let reaction): entries.filter { $0.reaction == reaction }
        case .tag(let id): entries.filter { $0.tagIDs.contains(id) && !$0.isSnoozed(at: now) }
        case .playlist(let id): playlists.first { $0.id == id }?.results(in: entries, at: now) ?? []
        case .search, .saved, .playlists: []
        }
    }

    public func nextBoundary(after now: Date) -> Date? {
        let windows = playlists.reduce(into: Set<Int>()) { $0.formUnion($1.rule.dayWindows) }
        var next: Date?
        func consider(_ instant: Date) {
            guard instant > now else { return }
            if let next, next <= instant { return }
            next = instant
        }
        for entry in entries {
            if let expiry = entry.snoozedUntil { consider(expiry) }
            if !windows.isEmpty { consider(entry.addedAt) }
            for days in windows {
                // "Within" still matches at the cutoff. Reschedule for its first representable successor.
                let cutoff = entry.cutoff(days).timeIntervalSinceReferenceDate
                consider(Date(timeIntervalSinceReferenceDate: cutoff.nextUp))
            }
        }
        return next
    }

    public mutating func add(_ candidates: [Entry]) {
        var positions = Dictionary(uniqueKeysWithValues: entries.indices.map { (entries[$0].trackID, $0) })
        for entry in candidates {
            if let index = positions[entry.trackID] {
                if entries[index].provenance == .provider && entry.provenance == .personal {
                    entries[index].provenance = .personal
                    if !entry.label.isEmpty { entries[index].label = entry.label }
                }
            } else {
                positions[entry.trackID] = entries.count
                entries.append(entry)
            }
        }
    }

    public mutating func setReaction(_ reaction: Reaction?, for entry: Entry) {
        if let index = entries.firstIndex(where: { $0.trackID == entry.trackID }) {
            entries[index].reaction = reaction
        } else if let reaction {
            var added = entry
            added.reaction = reaction
            entries.append(added)
        }
    }

    public func references(to id: UUID) -> [SmartPlaylist] {
        playlists.filter { $0.rule.tagIDs.contains(id) }
    }

    public mutating func removeTag(_ id: UUID) throws {
        let affected = references(to: id)
        guard affected.isEmpty else {
            let names = affected.map(\.name).joined(separator: ", ")
            throw LibraryError("Replace this tag or edit the rules that use it first (\(names)).")
        }
        tags.removeAll { $0.id == id }
        for index in entries.indices where entries[index].tagIDs.contains(id) {
            entries[index].tagIDs.remove(id)
        }
        pins.removeAll { $0 == .tag(id) }
    }

    public func mergeWarnings(_ from: UUID, into to: UUID) -> [String] {
        let name = tags.first { $0.id == to }?.name ?? "the target tag"
        return references(to: from).compactMap { list in
            guard list.rule.tagIDs.contains(to) else { return nil }
            if list.rule.replacing(from, with: to).polarities(of: to).count > 1 {
                return "“\(list.name)” will both include and exclude \(name). Some conditions may become impossible."
            }
            return "“\(list.name)” will treat both tags as \(name). This may change which tracks match."
        }
    }

    public mutating func merge(_ from: UUID, into to: UUID) throws {
        guard from != to, tags.contains(where: { $0.id == from }), tags.contains(where: { $0.id == to })
        else { throw LibraryError("Choose two different tags to merge.") }
        for index in entries.indices where entries[index].tagIDs.contains(from) {
            entries[index].tagIDs.remove(from)
            entries[index].tagIDs.insert(to)
        }
        for index in playlists.indices where playlists[index].rule.tagIDs.contains(from) {
            playlists[index].rule = playlists[index].rule.replacing(from, with: to)
        }
        var seen = Set<Source>()
        pins = pins.map { $0 == .tag(from) ? .tag(to) : $0 }.filter { seen.insert($0).inserted }
        tags.removeAll { $0.id == from }
    }

    public mutating func upsert(_ playlist: SmartPlaylist) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index] = playlist
        } else {
            playlists.append(playlist)
        }
    }

    public mutating func removePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        pins.removeAll { $0 == .playlist(id) }
    }

    public mutating func normalize() {
        for i in groups.indices { groups[i].name = groups[i].name.cleanedName }
        for i in tags.indices { tags[i].name = tags[i].name.cleanedName }
        for i in playlists.indices {
            playlists[i].name = playlists[i].name.cleanedName
            if playlists[i].rule.usesActiveSnooze { playlists[i].includeSnoozed = true }
        }
    }

    public func validate() throws {
        try playCounts?.validate()
        let tagIDs = Set(tags.map(\.id))
        let groupIDs = Set(groups.map(\.id))
        let playlistIDs = Set(playlists.map(\.id))
        guard tagIDs.count == tags.count, groupIDs.count == groups.count, playlistIDs.count == playlists.count,
            Set(entries.map(\.id)).count == entries.count, Set(entries.map(\.trackID)).count == entries.count
        else { throw LibraryError("This library contains duplicate entries or identifiers.") }
        for entry in entries {
            guard entry.tagIDs.isSubset(of: tagIDs) else { throw LibraryError("A track refers to a missing tag.") }
            guard entry.trackID.isDemo == (entry.provenance == .demo) else {
                throw LibraryError("This track belongs to a different library.")
            }
            guard entry.addedAt.timeIntervalSinceReferenceDate.isFinite,
                entry.snoozedUntil?.timeIntervalSinceReferenceDate.isFinite != false
            else {
                throw LibraryError("A track contains an invalid date.")
            }
        }
        var names = Set<String>()
        for group in groups {
            let name = group.name.nameKey
            guard !name.isEmpty, names.insert(name).inserted else { throw LibraryError("Choose a unique group name.") }
        }
        var namesByGroup = [UUID?: Set<String>]()
        for tag in tags {
            if let groupID = tag.groupID, !groupIDs.contains(groupID) { throw LibraryError("Choose an existing group.") }
            let name = tag.name.nameKey
            guard !name.isEmpty, namesByGroup[tag.groupID, default: []].insert(name).inserted else {
                throw LibraryError("Choose a unique tag name within this group.")
            }
        }
        names.removeAll()
        for playlist in playlists {
            try playlist.validate(tags: tags)
            guard names.insert(playlist.name.nameKey).inserted else {
                throw LibraryError("A smart playlist already has this name.")
            }
        }
        guard Set(pins).count == pins.count else { throw LibraryError("This source is already pinned.") }
        for source in pins {
            switch source {
            case .tag(let id) where !tagIDs.contains(id), .playlist(let id) where !playlistIDs.contains(id):
                throw LibraryError("A pin refers to a missing tag or smart playlist.")
            default: break
            }
        }
    }
}
