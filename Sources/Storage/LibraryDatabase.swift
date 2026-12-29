import Domain
import Foundation
import GRDB

enum LibraryDatabase {
    static var migrator: DatabaseMigrator {
        var migrations = DatabaseMigrator()
        migrations.registerMigration("library") { db in
            try db.execute(
                sql: """
                    CREATE TABLE workspace (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        is_demo INTEGER NOT NULL CHECK (is_demo IN (0, 1)),
                        revision INTEGER NOT NULL
                    );
                    CREATE TABLE entries (
                        id BLOB PRIMARY KEY NOT NULL,
                        position INTEGER NOT NULL,
                        track_id TEXT NOT NULL UNIQUE CHECK (length(track_id) = 22),
                        provenance TEXT NOT NULL CHECK (provenance IN ('personal', 'provider', 'demo')),
                        label TEXT NOT NULL,
                        added_at REAL NOT NULL,
                        snoozed_until REAL
                    );
                    CREATE TABLE tag_groups (
                        id BLOB PRIMARY KEY NOT NULL,
                        name TEXT NOT NULL
                    );
                    CREATE TABLE tags (
                        id BLOB PRIMARY KEY NOT NULL,
                        name TEXT NOT NULL,
                        group_id BLOB REFERENCES tag_groups(id)
                    );
                    CREATE TABLE entry_tags (
                        entry_id BLOB NOT NULL REFERENCES entries(id) ON DELETE CASCADE,
                        tag_id BLOB NOT NULL REFERENCES tags(id) DEFERRABLE INITIALLY DEFERRED,
                        PRIMARY KEY (entry_id, tag_id)
                    ) WITHOUT ROWID;
                    CREATE TABLE smart_playlists (
                        id BLOB PRIMARY KEY NOT NULL,
                        definition BLOB NOT NULL
                    );
                    CREATE TABLE pins (
                        position INTEGER PRIMARY KEY,
                        source BLOB NOT NULL UNIQUE,
                        tag_id BLOB REFERENCES tags(id) DEFERRABLE INITIALLY DEFERRED,
                        playlist_id BLOB REFERENCES smart_playlists(id) DEFERRABLE INITIALLY DEFERRED
                    );
                    PRAGMA user_version = 1;
                    """)
        }
        migrations.registerMigration("membership-and-time-indexes") { db in
            try db.execute(
                sql: """
                    CREATE INDEX entry_tags_by_tag ON entry_tags(tag_id, entry_id);
                    CREATE INDEX tags_by_group ON tags(group_id);
                    CREATE INDEX entries_by_expiry ON entries(snoozed_until) WHERE snoozed_until IS NOT NULL;
                    CREATE INDEX entries_by_date ON entries(added_at);
                    CREATE INDEX pins_by_tag ON pins(tag_id);
                    CREATE INDEX pins_by_playlist ON pins(playlist_id);
                    PRAGMA user_version = 2;
                    """)
        }
        migrations.registerMigration("personal-play-counts") { db in
            try db.execute(
                sql: """
                    CREATE TABLE personal_plays (
                        track_id TEXT PRIMARY KEY NOT NULL CHECK (length(track_id) = 22),
                        plays INTEGER NOT NULL CHECK (plays >= 0)
                    ) WITHOUT ROWID;
                    PRAGMA user_version = 3;
                    """)
        }
        migrations.registerMigration("track-reactions") { db in
            try db.execute(
                sql: """
                    ALTER TABLE entries ADD COLUMN reaction TEXT CHECK (reaction IN ('love', 'later', 'pass'));
                    PRAGMA user_version = 4;
                    """)
        }
        return migrations
    }

    static func load(_ db: Database, demo: Bool, omitRules: Bool = false) throws -> (Library, Int) {
        guard let metadata = try Row.fetchOne(db, sql: "SELECT * FROM workspace"),
            try metadata.decode(Bool.self, forColumn: "is_demo") == demo
        else {
            throw LibraryError("Open the matching personal or demo workspace.")
        }
        var library = Library()
        // The read-only preflight also opens databases from before this migration.
        if try db.tableExists("personal_plays") {
            var counts = PlayCounts()
            let rows = try Row.fetchCursor(db, sql: "SELECT track_id, plays FROM personal_plays")
            while let row = try rows.next() {
                guard let id = try TrackID(row.decode(forColumn: "track_id")), !demo else {
                    throw LibraryError("Invalid play count reference.")
                }
                counts[id] = try row.decode(Int.self, forColumn: "plays")
            }
            if !counts.values.isEmpty { library.playCounts = counts }
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM tag_groups ORDER BY rowid") {
            library.groups.append(try TagGroup(id: row.decode(forColumn: "id"), name: row.decode(forColumn: "name")))
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM tags ORDER BY rowid") {
            library.tags.append(
                try Tag(
                    id: row.decode(forColumn: "id"), name: row.decode(forColumn: "name"),
                    groupID: row.decode(forColumn: "group_id")))
        }
        var assignments: [UUID: Set<UUID>] = [:]
        let links = try Row.fetchCursor(db, sql: "SELECT entry_id, tag_id FROM entry_tags")
        while let row = try links.next() {
            let entry: UUID = try row.decode(forColumn: "entry_id")
            assignments[entry, default: []].insert(try row.decode(forColumn: "tag_id"))
        }
        let records = try Row.fetchCursor(db, sql: "SELECT * FROM entries ORDER BY position")
        while let row = try records.next() {
            let id: UUID = try row.decode(forColumn: "id")
            guard let track = try TrackID(row.decode(forColumn: "track_id")),
                let provenance = try Provenance(rawValue: row.decode(forColumn: "provenance")),
                track.isDemo == demo
            else { throw LibraryError("Invalid track reference.") }
            let added: Double = try row.decode(forColumn: "added_at")
            let expiry: Double? = try row.decode(forColumn: "snoozed_until")
            let rawReaction: String? = row.hasColumn("reaction") ? try row.decode(forColumn: "reaction") : nil
            let reaction = try rawReaction.map { raw in
                guard let value = Reaction(rawValue: raw) else { throw LibraryError("Unknown track reaction.") }
                return value
            }
            library.entries.append(
                try Entry(
                    id: id, trackID: track, label: row.decode(forColumn: "label"),
                    tagIDs: assignments.removeValue(forKey: id) ?? [],
                    addedAt: Date(timeIntervalSinceReferenceDate: added),
                    snoozedUntil: expiry.map(Date.init(timeIntervalSinceReferenceDate:)), provenance: provenance,
                    reaction: reaction
                ))
        }
        guard assignments.isEmpty else { throw LibraryError("Missing track for a tag assignment.") }
        if !omitRules {
            let decoder = JSONDecoder()
            for row in try Row.fetchAll(db, sql: "SELECT * FROM smart_playlists ORDER BY rowid") {
                let list = try decoder.decode(SmartPlaylist.self, from: row.decode(forColumn: "definition"))
                guard list.id == (try row.decode(forColumn: "id")) else { throw LibraryError("Invalid smart playlist.") }
                library.playlists.append(list)
            }
            for data in try Data.fetchAll(db, sql: "SELECT source FROM pins ORDER BY position") {
                library.pins.append(try decoder.decode(Source.self, from: data))
            }
        }
        try library.validate()
        return (library, try metadata.decode(forColumn: "revision"))
    }

    static func write(_ library: Library, replacing old: Library, in db: Database) throws {
        if old.playCounts != library.playCounts {
            let previous = old.playCounts?.values ?? [:]
            let current = library.playCounts?.values ?? [:]
            let remove = try db.cachedStatement(sql: "DELETE FROM personal_plays WHERE track_id = ?")
            let put = try db.cachedStatement(sql: "INSERT OR REPLACE INTO personal_plays (track_id, plays) VALUES (?, ?)")
            for id in previous.keys where current[id] == nil { try remove.execute(arguments: [id]) }
            for (id, total) in current where previous[id] != total { try put.execute(arguments: [id, total]) }
        }
        // Small ordered lists are replaced as a unit. Their deferred references are
        // checked only once assignments and pins have also reached the new state.
        if old.groups != library.groups || old.tags != library.tags {
            try db.execute(sql: "DELETE FROM tags; DELETE FROM tag_groups")
            let insertGroup = try db.cachedStatement(sql: "INSERT INTO tag_groups (id, name) VALUES (?, ?)")
            for group in library.groups {
                try insertGroup.execute(arguments: [group.id, group.name])
            }
            let insertTag = try db.cachedStatement(sql: "INSERT INTO tags (id, name, group_id) VALUES (?, ?, ?)")
            for tag in library.tags {
                try insertTag.execute(arguments: [tag.id, tag.name, tag.groupID])
            }
        }
        if old.entries != library.entries {
            try writeEntries(library.entries, replacing: old.entries, in: db)
        }
        let encoder = JSONEncoder()
        if old.playlists != library.playlists {
            try db.execute(sql: "DELETE FROM smart_playlists")
            let insert = try db.cachedStatement(sql: "INSERT INTO smart_playlists (id, definition) VALUES (?, ?)")
            for list in library.playlists {
                try insert.execute(arguments: [list.id, encoder.encode(list)])
            }
        }
        if old.pins != library.pins {
            try db.execute(sql: "DELETE FROM pins")
            let insert = try db.cachedStatement(
                sql: "INSERT INTO pins (position, source, tag_id, playlist_id) VALUES (?, ?, ?, ?)")
            for (index, source) in library.pins.enumerated() {
                var tag: UUID?
                var playlist: UUID?
                if case .tag(let id) = source { tag = id }
                if case .playlist(let id) = source { playlist = id }
                try insert.execute(arguments: [index, encoder.encode(source), tag, playlist])
            }
        }
    }

    private static func writeEntries(_ entries: [Entry], replacing old: [Entry], in db: Database) throws {
        let oldPositions = Dictionary(uniqueKeysWithValues: old.indices.map { (old[$0].id, $0) })
        let newPositions = Dictionary(uniqueKeysWithValues: entries.indices.map { (entries[$0].id, $0) })
        let delete = try db.cachedStatement(sql: "DELETE FROM entries WHERE id = ?")
        for entry in old {
            if let newIndex = newPositions[entry.id], entry == entries[newIndex] { continue }
            try delete.execute(arguments: [entry.id])
        }
        let move = try db.cachedStatement(sql: "UPDATE entries SET position = ? WHERE id = ?")
        let link = try db.cachedStatement(sql: "INSERT INTO entry_tags (entry_id, tag_id) VALUES (?, ?)")
        let insert = try db.cachedStatement(
            sql: """
                INSERT INTO entries (id, position, track_id, provenance, label, added_at, snoozed_until, reaction)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """)
        for (index, entry) in entries.enumerated() {
            if let previous = oldPositions[entry.id], entry == old[previous] {
                if previous != index { try move.execute(arguments: [index, entry.id]) }
                continue
            }
            try insert.execute(arguments: [
                entry.id, index, entry.trackID.rawValue, entry.provenance.rawValue, entry.label,
                entry.addedAt.timeIntervalSinceReferenceDate, entry.snoozedUntil?.timeIntervalSinceReferenceDate,
                entry.reaction?.rawValue,
            ])
            for tag in entry.tagIDs {
                try link.execute(arguments: [entry.id, tag])
            }
        }
    }
}
