import Domain
import Foundation
import GRDB

/// Only fetched pages live here. Their text index, filters and track references disappear with them.
final class SearchCache {
    private let database: DatabaseQueue
    private let owner: String
    static let lifetime = TimeInterval(SpotifyClient.searchCacheDays) * 86_400

    init(at url: URL, account: String, now: Date) throws {
        owner = account
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { try $0.execute(sql: "PRAGMA secure_delete = ON") }
        database = try DatabaseQueue(path: url.path, configuration: config)
        try database.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE IF NOT EXISTS searches (
                        id INTEGER PRIMARY KEY, account TEXT NOT NULL, query TEXT NOT NULL,
                        position INTEGER NOT NULL, fetched REAL NOT NULL, nextPosition INTEGER, skipped INTEGER NOT NULL,
                        UNIQUE(account, query, position)
                    );
                    CREATE INDEX IF NOT EXISTS expiryDate ON searches(fetched);
                    CREATE TABLE IF NOT EXISTS results (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER NOT NULL REFERENCES searches(id) ON DELETE CASCADE,
                        track TEXT NOT NULL, genre TEXT, year INTEGER, duration INTEGER, data BLOB NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS byPage ON results(page);
                    CREATE INDEX IF NOT EXISTS byTrack ON results(track);
                    CREATE INDEX IF NOT EXISTS byGenre ON results(genre);
                    CREATE INDEX IF NOT EXISTS byYear ON results(year);
                    CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(
                        title, artist, album, context, tokenize='unicode61 remove_diacritics 2'
                    );
                    CREATE TRIGGER IF NOT EXISTS removeWords AFTER DELETE ON results BEGIN
                        DELETE FROM words WHERE rowid = OLD.id;
                    END;
                    """)
            let cutoff = now.timeIntervalSince1970 - Self.lifetime
            try db.execute(
                sql: "DELETE FROM searches WHERE account != ? OR fetched <= ? OR fetched > ?",
                arguments: [account, cutoff, now.timeIntervalSince1970])
            // Index the old page blobs atomically on the first launch. Never renew their age.
            if try db.tableExists("pages") {
                let pages = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM pages WHERE account = ? AND fetched > ? AND fetched <= ? ORDER BY rowid
                        """, arguments: [account, cutoff, now.timeIntervalSince1970])
                for row in pages {
                    guard let page = try? JSONDecoder().decode(SpotifyPage<TrackInfo>.self, from: row["payload"]) else {
                        continue
                    }
                    try insert(page, query: row["query"], offset: row["position"], fetched: row["fetched"], in: db)
                }
                try db.execute(sql: "DROP TABLE pages")
            }
        }
    }

    func read(_ query: String, offset: Int, now: Date) throws -> SpotifyPage<TrackInfo>? {
        try database.read { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, nextPosition, skipped FROM searches
                        WHERE account = ? AND query = ? AND position = ? AND fetched > ? AND fetched <= ?
                        """,
                    arguments: [
                        owner, query.nameKey, offset, now.timeIntervalSince1970 - Self.lifetime,
                        now.timeIntervalSince1970,
                    ])
            else { return nil }
            let pageID: Int64 = row["id"]
            let data = try Data.fetchAll(
                db, sql: "SELECT data FROM results WHERE page = ? ORDER BY id", arguments: [pageID])
            let decoder = JSONDecoder()
            let tracks = try data.map { try decoder.decode(TrackInfo.self, from: $0) }
            let next: Int? = row["nextPosition"]
            guard tracks.count <= 10, !tracks.contains(where: { $0.id.isDemo }),
                next.map({ $0 > offset && $0 <= 990 }) ?? true
            else { return nil }
            return SpotifyPage(items: tracks, nextOffset: next, skipped: row["skipped"])
        }
    }

    func details(_ ids: [TrackID], now: Date) throws -> [TrackInfo] {
        try database.read { db in
            let statement = try db.makeStatement(
                sql: """
                    SELECT data FROM results r CROSS JOIN searches p ON p.id = r.page
                    WHERE track = ? AND account = ? AND fetched > ? AND fetched <= ?
                    ORDER BY r.id DESC LIMIT 1
                    """)
            let decoder = JSONDecoder()
            return try ids.compactMap { id in
                let args: StatementArguments = [
                    id.rawValue, owner, now.timeIntervalSince1970 - Self.lifetime, now.timeIntervalSince1970,
                ]
                guard let data = try Data.fetchOne(statement, arguments: args) else { return nil }
                let track = try decoder.decode(TrackInfo.self, from: data)
                return track.id == id ? track : nil
            }
        }
    }

    func genres(for id: TrackID, now: Date) throws -> [String] {
        try database.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT r.genre FROM results r CROSS JOIN searches p ON r.page = p.id
                    WHERE r.track = ? AND p.account = ? AND p.fetched > ? AND p.fetched <= ? AND r.genre IS NOT NULL
                    GROUP BY r.genre ORDER BY MAX(r.id) DESC
                    """,
                arguments: [id.rawValue, owner, now.timeIntervalSince1970 - Self.lifetime, now.timeIntervalSince1970])
        }
    }

    struct Batch: Sendable {
        var items: [TrackInfo] = []
        var before: Int64?
    }

    /// Continue by row identifier, independently of Spotify's paging offset. Only decode usable hits.
    func matches(
        _ query: String?, duration: DurationFilter, now: Date, before: Int64, count: Int,
        excluding: Set<TrackID>, avoiding: Set<String>
    ) throws -> Batch {
        // A nil query requests the latest cached tracks for Explore at launch.
        let filter = query.map(Fields.init)
        guard count > 0, query == nil || filter?.expression != nil else { return Batch() }
        return try database.read { db in
            // Keep FTS5 driving the cursor in rowid order. Starting from the account's
            // pages makes SQLite probe every text hit again for every page.
            let useWords = filter?.expression?.isEmpty == false
            let source = useWords ? "words CROSS JOIN results r ON r.id = words.rowid" : "results r"
            let cursor = useWords ? "words.rowid" : "r.id"
            var sql = """
                SELECT r.id, r.track, r.data FROM \(source) CROSS JOIN searches p ON p.id = r.page
                WHERE \(cursor) < ? AND p.account = ? AND p.fetched > ? AND p.fetched <= ?
                """
            var args: StatementArguments = [
                before, owner, now.timeIntervalSince1970 - Self.lifetime, now.timeIntervalSince1970,
            ]
            if let genre = filter?.genre {
                sql += " AND r.genre = ?"
                args += [genre]
            }
            if let years = filter?.years {
                sql += " AND r.year BETWEEN ? AND ?"
                args += [years.lowerBound, years.upperBound]
            }
            if duration != .any {
                guard let range = duration.milliseconds else { return Batch() }
                sql += " AND r.duration BETWEEN ? AND ?"
                args += [range.lowerBound, range.upperBound]
            }
            if let expression = filter?.expression, !expression.isEmpty {
                sql += " AND words MATCH ?"
                args += [expression]
            }
            sql += " ORDER BY \(cursor) DESC"
            let rows = try Row.fetchCursor(db, sql: sql, arguments: args)
            var seen = excluding
            var found = Batch()
            var last: Int64?
            let decoder = JSONDecoder()
            while let row = try rows.next() {
                try Task.checkCancellation()
                guard let id = TrackID(row["track"]), !id.isDemo, seen.insert(id).inserted else { continue }
                let track = try decoder.decode(TrackInfo.self, from: row["data"])
                guard track.id == id, avoiding.isEmpty || avoiding.isDisjoint(with: MusicRoute.artists(track)) else {
                    continue
                }
                if found.items.count == count {
                    found.before = last
                    break
                }
                last = row["id"]
                found.items.append(track)
            }
            return found
        }
    }

    func save(_ page: SpotifyPage<TrackInfo>, query: String, offset: Int, now: Date, replaceSearch: Bool = false) throws
    {
        try database.write { db in
            try db.execute(
                sql: "DELETE FROM searches WHERE fetched <= ?", arguments: [now.timeIntervalSince1970 - Self.lifetime])
            if replaceSearch {
                try db.execute(
                    sql: "DELETE FROM searches WHERE account = ? AND query = ?", arguments: [owner, query.nameKey])
            }
            try insert(page, query: query.nameKey, offset: offset, fetched: now.timeIntervalSince1970, in: db)
        }
    }

    private func insert(_ page: SpotifyPage<TrackInfo>, query: String, offset: Int, fetched: Double, in db: Database)
        throws
    {
        guard page.items.count <= 10, !page.items.contains(where: { $0.id.isDemo }) else { return }
        try db.execute(
            sql:
                "INSERT OR REPLACE INTO searches(account, query, position, fetched, nextPosition, skipped) VALUES (?,?,?,?,?,?)",
            arguments: [owner, query, offset, fetched, page.nextOffset, page.skipped])
        let pageID = db.lastInsertedRowID
        let fields = Fields(query)
        let item = try db.makeStatement(
            sql: "INSERT INTO results(page, track, genre, year, duration, data) VALUES (?,?,?,?,?,?)")
        let index = try db.makeStatement(
            sql: "INSERT INTO words(rowid, title, artist, album, context) VALUES (?,?,?,?,?)")
        let encoder = JSONEncoder()
        for track in page.items {
            try item.execute(arguments: [
                pageID, track.id.rawValue, fields.genre, track.releaseYear, track.durationMS, try encoder.encode(track),
            ])
            try index.execute(arguments: [
                db.lastInsertedRowID, track.title, track.artist, track.album, fields.genre == nil ? nil : fields.text,
            ])
        }
    }

    func clear() throws {
        try database.write { try $0.execute(sql: "DELETE FROM searches") }
    }
}

/// Parse only the Spotify operators Cadence can verify from its cached track metadata.
/// Unsupported syntax (including ISRC) can still hit an exact page, never a looser match.
private struct Fields {
    var genre: String?
    var years: ClosedRange<Int>?
    var text: String
    var expression: String?

    init(_ query: String) {
        text = query.nameKey
        var clauses: [String] = []
        var used = Set<String>()
        while let match = text.firstMatch(
            of: #/(?:^|\s)(genre|artist|album|track|year):(?:"([^"]+)"|([^\s"]+))(?=\s|$)/#)
        {
            let field = String(match.1)
            let term = String(match.2 ?? match.3 ?? "").nameKey
            guard used.insert(field).inserted, !term.isEmpty else { return }
            switch field {
            case "genre": genre = term
            case "year":
                let dates = term.split(separator: "-", omittingEmptySubsequences: false)
                guard dates.count <= 2, dates.allSatisfy({ $0.count == 4 }),
                    let first = dates.first.flatMap({ Int($0) }), let last = dates.last.flatMap({ Int($0) }),
                    first > 0, first <= last
                else { return }
                years = first...last
            default:
                let column = field == "track" ? "title" : field
                clauses.append("\(column) : \"\(term)\"")
            }
            text.replaceSubrange(match.range, with: " ")
        }
        text = text.cleanedName
        guard !text.contains(":"), !text.contains("\""), !text.contains("*") else { return }
        for part in text.split(separator: " ") {
            guard part != "or", part != "not", !part.hasPrefix("-") else { return }
            guard part.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            clauses.append("\"\(part)\"*")
        }
        guard !clauses.isEmpty || genre != nil || years != nil else { return }
        expression = clauses.joined(separator: " AND ")
    }
}
