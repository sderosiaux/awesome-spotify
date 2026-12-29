import Domain
import Foundation
import GRDB

/// The search cache is disposable, separate from the library, and never part of a backup.
/// Cache only decoded track pages. A query with a different duration reuses the same pages.
final class SearchCache {
    private let database: DatabaseQueue
    private let owner: String
    static let lifetime: TimeInterval = 30 * 86_400
    static let freshFor: TimeInterval = 86_400
    static let pageLimit = 300

    init(at url: URL, account: String, now: Date) throws {
        owner = account
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.prepareDatabase { try $0.execute(sql: "PRAGMA secure_delete = ON") }
        database = try DatabaseQueue(path: url.path, configuration: config)
        try database.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE IF NOT EXISTS pages (
                        account TEXT NOT NULL, query TEXT NOT NULL, position INTEGER NOT NULL,
                        fetched REAL NOT NULL, payload BLOB NOT NULL, UNIQUE(account, query, position)
                    );
                    CREATE INDEX IF NOT EXISTS expiry ON pages(fetched);
                    """)
            try db.execute(
                sql: "DELETE FROM pages WHERE account != ? OR fetched <= ? OR fetched > ?",
                arguments: [account, now.timeIntervalSince1970 - Self.lifetime, now.timeIntervalSince1970])
        }
    }

    func read(_ query: String, offset: Int, now: Date, allowOld: Bool) throws -> SpotifyPage<TrackInfo>? {
        let cutoff = now.timeIntervalSince1970 - (allowOld ? Self.lifetime : Self.freshFor)
        return try database.read { db in
            guard
                let data = try Data.fetchOne(
                    db,
                    sql: """
                        SELECT payload FROM pages WHERE account = ? AND query = ? AND position = ?
                            AND fetched > ? AND fetched <= ?
                        """, arguments: [owner, query.nameKey, offset, cutoff, now.timeIntervalSince1970])
            else { return nil }
            let page = try JSONDecoder().decode(SpotifyPage<TrackInfo>.self, from: data)
            guard page.items.count <= 10, !page.items.contains(where: { $0.id.isDemo }),
                page.nextOffset.map({ $0 > offset && $0 <= 990 }) ?? true
            else { return nil }
            return page
        }
    }

    // A previous, narrower search (e.g. a mood plus this same genre) can fill a sparse
    // direction. Never widen a filtered query or change the API's pagination cursor.
    func related(genre: String, now: Date) throws -> [TrackInfo] {
        guard !genre.isEmpty, MusicDescription.safe(genre) else { return [] }
        let query = TrackSearch(genre: genre).query.nameKey
        return try database.read { db in
            let payloads = try Data.fetchAll(
                db,
                sql: """
                    SELECT payload FROM pages WHERE account = ? AND fetched > ? AND fetched <= ?
                        AND ((query = ? AND position > 0) OR query LIKE ?)
                    ORDER BY fetched DESC, rowid DESC LIMIT 6
                    """,
                arguments: [
                    owner, now.timeIntervalSince1970 - Self.lifetime, now.timeIntervalSince1970,
                    query, "% " + query,
                ])
            return payloads.flatMap { data -> [TrackInfo] in
                guard let page = try? JSONDecoder().decode(SpotifyPage<TrackInfo>.self, from: data),
                    page.items.count <= 10
                else { return [] }
                return page.items.filter { !$0.id.isDemo }
            }
        }
    }

    func save(_ page: SpotifyPage<TrackInfo>, query: String, offset: Int, now: Date) throws {
        let blob = try JSONEncoder().encode(page)
        try database.write { db in
            try db.execute(
                sql: "DELETE FROM pages WHERE fetched <= ?", arguments: [now.timeIntervalSince1970 - Self.lifetime])
            try db.execute(
                sql: "INSERT OR REPLACE INTO pages VALUES (?, ?, ?, ?, ?)",
                arguments: [owner, query.nameKey, offset, now.timeIntervalSince1970, blob])
            try db.execute(
                sql: """
                    DELETE FROM pages WHERE rowid IN (
                        SELECT rowid FROM pages ORDER BY fetched DESC, rowid DESC LIMIT -1 OFFSET ?
                    )
                    """, arguments: [Self.pageLimit])
        }
    }

    func clear() throws {
        try database.write { try $0.execute(sql: "DELETE FROM pages") }
    }
}
