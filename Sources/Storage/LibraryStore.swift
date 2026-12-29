import Domain
import Foundation
import GRDB

public actor LibraryStore {
    private let database: DatabaseQueue
    private let isDemo: Bool
    private let readOnlyReason: String?
    private var library: Library
    private var revision: Int
    private var past: [Library] = []
    private var future: [Library] = []
    private var observers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]

    private init(database: DatabaseQueue, demo: Bool, library: Library, revision: Int, readOnlyReason: String? = nil) {
        self.database = database
        self.isDemo = demo
        self.library = library
        self.revision = revision
        self.readOnlyReason = readOnlyReason
    }

    public static func open(at url: URL? = nil, seed: Library? = nil) async throws -> LibraryStore {
        try await Task.detached(priority: .userInitiated) {
            try connect(at: url, seed: seed)
        }.value
    }

    private static func connect(at url: URL?, seed: Library?) throws -> LibraryStore {
        let demo = seed != nil
        let migrator = LibraryDatabase.migrator
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(3)
        config.publicStatementArguments = false
        var inspected: (Library, Int)?
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                var readConfig = config
                readConfig.readonly = true
                let reader = try DatabaseQueue(path: url.path, configuration: readConfig)
                let unsupported = try reader.read { db in
                    let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                    let applied = try migrator.appliedIdentifiers(db)
                    guard version == applied.count, applied == Set(migrator.migrations.prefix(version)) else { return true }
                    if applied.isEmpty {
                        return try Bool.fetchOne(
                            db,
                            sql: """
                                SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table'
                                    AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations')
                                """) == true
                    }
                    return false
                }
                if unsupported {
                    return recovery(reader, demo: demo, reason: "This database uses an unsupported schema.")
                }
                let populated = try reader.read { db in
                    try db.tableExists("workspace") && Int.fetchOne(db, sql: "SELECT revision FROM workspace") != nil
                }
                if populated {
                    do {
                        inspected = try reader.read { try LibraryDatabase.load($0, demo: demo) }
                    } catch {
                        return recovery(reader, demo: demo, reason: "Some rules or library records could not be read.")
                    }
                }
            }
        }

        config.prepareDatabase { db in try db.execute(sql: "PRAGMA secure_delete = ON") }
        let db =
            try url.map { try DatabaseQueue(path: $0.path, configuration: config) } ?? DatabaseQueue(configuration: config)
        try migrator.migrate(db)
        let (library, revision) = try db.write { connection in
            if let revision = try Int.fetchOne(connection, sql: "SELECT revision FROM workspace") {
                if let inspected, inspected.1 == revision { return inspected }
                return try LibraryDatabase.load(connection, demo: demo)
            }
            var initial = seed ?? Library()
            initial.normalize()
            try validate(initial, demo: demo)
            try connection.execute(sql: "INSERT INTO workspace (id, is_demo, revision) VALUES (1, ?, 0)", arguments: [demo])
            try LibraryDatabase.write(initial, replacing: Library(), in: connection)
            return (initial, 0)
        }
        return LibraryStore(database: db, demo: demo, library: library, revision: revision)
    }

    private static func recovery(_ reader: DatabaseQueue, demo: Bool, reason: String) -> LibraryStore {
        var partial = (try? reader.read { try LibraryDatabase.load($0, demo: demo, omitRules: true).0 }) ?? Library()
        partial.entries.removeAll { $0.provenance == .provider }
        return LibraryStore(
            database: reader, demo: demo, library: partial, revision: 0,
            readOnlyReason: reason
                + " Rules, pins and connected tracks are hidden. Export a database copy or open a compatible release.")
    }

    public func exportDatabase(to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw LibraryError("Choose a new file name.") }
        let destination = try DatabaseQueue(path: url.path)
        try database.backup(to: destination)
    }

    public func snapshot() -> Snapshot {
        Snapshot(library: library, canUndo: !past.isEmpty, canRedo: !future.isEmpty, readOnlyReason: readOnlyReason)
    }

    public func updates() -> AsyncStream<Snapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stopObserving(id) }
        }
        continuation.yield(snapshot())
        return stream
    }

    private func stopObserving(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    deinit {
        for observer in observers.values { observer.finish() }
    }

    @discardableResult
    public func edit(_ change: @Sendable (inout Library) throws -> Void) throws -> Snapshot {
        try requireWritable()
        var next = library
        try change(&next)
        next.normalize()
        return try commit(next, operation: .edit)
    }

    @discardableResult
    public func undo() throws -> Snapshot {
        guard let next = past.last else { return snapshot() }
        return try commit(next, operation: .undo)
    }

    @discardableResult
    public func redo() throws -> Snapshot {
        guard let next = future.last else { return snapshot() }
        return try commit(next, operation: .redo)
    }

    @discardableResult
    public func disconnect() throws -> Snapshot {
        var local = library
        local.entries.removeAll { $0.provenance == .provider }
        local.pins.removeAll(where: \.isProviderSource)
        return try commit(local, operation: .purge)
    }

    @discardableResult
    public func erase() throws -> Snapshot {
        try commit(Library(), operation: .purge)
    }

    public func resetDemo(to seed: Library) throws -> Snapshot {
        guard isDemo else { throw LibraryError("Open the demo library to reset it.") }
        return try commit(seed, operation: .purge)
    }

    private enum Operation { case edit, undo, redo, purge }

    // No suspension between selecting the old state, committing and publishing.
    // Failed transactions leave history and every observer on the previous revision.
    private func commit(_ next: Library, operation: Operation) throws -> Snapshot {
        try requireWritable()
        guard next != library || operation == .purge else { return snapshot() }
        try Self.validate(next, demo: isDemo)
        try Task.checkCancellation()
        try database.write { db in
            try db.execute(sql: "UPDATE workspace SET revision = revision + 1 WHERE revision = ?", arguments: [revision])
            guard db.changesCount == 1 else {
                throw LibraryError("This library changed in another window. Reopen it before editing.")
            }
            try LibraryDatabase.write(next, replacing: library, in: db)
            try Task.checkCancellation()
        }
        switch operation {
        case .edit:
            past.append(library)
            if past.count > 50 { past.removeFirst() }
            future.removeAll()
        case .undo:
            past.removeLast()
            future.append(library)
        case .redo:
            future.removeLast()
            past.append(library)
        case .purge:
            past.removeAll()
            future.removeAll()
        }
        library = next
        revision += 1
        let value = snapshot()
        for observer in observers.values { observer.yield(value) }
        return value
    }

    private func requireWritable() throws {
        if let readOnlyReason { throw LibraryError(readOnlyReason) }
    }

    private static func validate(_ library: Library, demo: Bool) throws {
        try library.validate()
        guard !demo || library.playCounts == nil, library.entries.allSatisfy({ $0.trackID.isDemo == demo }) else {
            throw LibraryError("Personal and demo tracks must stay in separate libraries.")
        }
    }

    private struct Archive: Codable {
        let version: Int
        let demo: Bool
        let library: Library
    }

    public func backup() throws -> Data {
        try requireWritable()
        var personal = library
        personal.entries.removeAll { $0.provenance == .provider }
        personal.pins.removeAll(where: \.isProviderSource)
        return try JSONEncoder().encode(Archive(version: 1, demo: isDemo, library: personal))
    }

    public func preview(_ data: Data) throws -> Library {
        let archive: Archive
        do {
            archive = try JSONDecoder().decode(Archive.self, from: data)
        } catch {
            throw LibraryError("Choose a valid Cadence backup with supported rules.")
        }
        guard archive.version == 1 else { throw LibraryError("Unsupported backup version.") }
        guard archive.demo == isDemo else { throw LibraryError("Open the matching personal or demo workspace.") }
        var candidate = archive.library
        guard !candidate.entries.contains(where: { $0.provenance == .provider }),
            !candidate.pins.contains(where: \.isProviderSource)
        else {
            throw LibraryError("A backup cannot contain connected Spotify references.")
        }
        candidate.normalize()
        try Self.validate(candidate, demo: isDemo)
        return candidate
    }

    @discardableResult
    public func restore(_ data: Data) throws -> Snapshot {
        try commit(preview(data), operation: .edit)
    }
}
