import Domain
import Foundation
import GRDB
import Testing

@testable import Storage

private let now = Date(timeIntervalSinceReferenceDate: 730_000_000)

private struct Sample {
    let focus = Tag(name: "Focus")
    let instrumental = Tag(name: "Instrumental")
    let intense = Tag(name: "Intense")
    let playlist: SmartPlaylist
    let library: Library

    init() {
        let a: Set<UUID> = [focus.id, instrumental.id]
        let tags = [a, a.union([intense.id]), [focus.id], []]
        let entries = ["A", "B", "C", "D"].enumerated().map { index, label in
            Entry(trackID: TrackID(String(format: "T%021d", index))!, label: label, tagIDs: tags[index], addedAt: now)
        }
        playlist = SmartPlaylist(name: "Deep work", rule: .all([.tagsAll(a), .tagsNone([intense.id])]))
        library = Library(
            entries: entries, tags: [focus, instrumental, intense], playlists: [playlist],
            pins: [.playlist(playlist.id), .tag(focus.id), .tag(intense.id), .all])
    }

    func results(_ snapshot: Snapshot, at date: Date = now) -> [Entry] {
        snapshot.library.results(for: .playlist(playlist.id), at: date)
    }
}

private struct Sandbox {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var db: URL { folder.appending(path: "library.sqlite") }
    func remove() throws { try FileManager.default.removeItem(at: folder) }

    func execute(_ sql: String, arguments: StatementArguments = []) throws {
        let connection = try DatabaseQueue(path: db.path)
        try connection.write { try $0.execute(sql: sql, arguments: arguments) }
    }
}

@Test func deepWorkSnoozeUndoAndReopen() async throws {
    let files = Sandbox()
    let sample = Sample()
    defer { try? files.remove() }
    let store = try await LibraryStore.open(at: files.db)
    let stream = await store.updates()
    var updates = stream.makeAsyncIterator()
    let initial = await updates.next()
    #expect(initial?.library == Library())
    let seeded = try await store.edit { $0 = sample.library }
    #expect(sample.results(seeded).map(\.label) == ["A"])
    let observed = await updates.next()
    #expect(observed?.library == seeded.library)
    let two = try await store.edit { $0.entries[1].tagIDs.remove(sample.intense.id) }
    #expect(sample.results(two).map(\.id) == Array(sample.library.entries.prefix(2)).map(\.id).sorted())
    let expiry = now.addingTimeInterval(30 * 86_400)
    let hidden = try await store.edit { $0.entries[0].snoozedUntil = expiry }
    #expect(sample.results(hidden).map(\.label) == ["B"])
    #expect(sample.results(hidden, at: expiry).map(\.id) == sample.results(two).map(\.id))
    let undo = try await store.undo()
    #expect(undo.library == two.library)
    #expect(undo.canRedo)
    let redo = try await store.redo()
    #expect(redo.library == hidden.library)
    #expect(!redo.canRedo)
    let reopened = try await LibraryStore.open(at: files.db)
    let restored = await reopened.snapshot()
    #expect(restored.library == hidden.library)
    #expect(!restored.canUndo)
    #expect(sample.results(restored, at: expiry).map(\.id) == sample.results(two).map(\.id))
    let latest = try await reopened.edit { $0.pins.reverse() }
    await #expect(throws: LibraryError.self) { try await store.edit { $0.pins.removeAll() } }
    let reloaded = try await LibraryStore.open(at: files.db)
    #expect(await reloaded.snapshot().library == latest.library)
}

@Test func renameMergeAndGuardReferencesAreAtomic() async throws {
    let sample = Sample()
    let store = try await LibraryStore.open()
    try await store.edit { $0 = sample.library }
    let renamed = try await store.edit { $0.tags[0].name = "  In   Flow  " }
    #expect(renamed.library.tags[0].name == "In Flow")
    #expect(renamed.library.playlists == sample.library.playlists)
    #expect(sample.results(renamed).map(\.label) == ["A"])
    await #expect(throws: LibraryError.self) { try await store.edit { try $0.removeTag(sample.focus.id) } }
    #expect(await store.snapshot().library == renamed.library)
    let warnings = renamed.library.mergeWarnings(sample.intense.id, into: sample.focus.id)
    #expect(warnings.count == 1)
    #expect(warnings.first?.contains("exclude") == true)
    let merged = try await store.edit { try $0.merge(sample.intense.id, into: sample.focus.id) }
    #expect(merged.library.entries[1].tagIDs == [sample.focus.id, sample.instrumental.id])
    #expect(merged.library.references(to: sample.intense.id).isEmpty)
    #expect(merged.library.pins == [.playlist(sample.playlist.id), .tag(sample.focus.id), .all])
    #expect(sample.results(merged).isEmpty)
    #expect(try await store.undo().library == renamed.library)
    let collapsed = try await store.edit { try $0.merge(sample.instrumental.id, into: sample.focus.id) }
    #expect(collapsed.library.playlists[0].rule == .all([.tagsAll([sample.focus.id]), .tagsNone([sample.intense.id])]))
    #expect(!collapsed.canRedo)
    let pruned = try await store.edit {
        $0.removePlaylist(sample.playlist.id)
        try $0.removeTag(sample.focus.id)
    }
    #expect(pruned.library.pins == [.tag(sample.intense.id), .all])
    #expect(pruned.library.entries.count == 4)
    #expect(pruned.library.entries[0].tagIDs.isEmpty)
}

@Test func cancellationAndBatchUndoNeverCommitPartOfAnEdit() async throws {
    let store = try await LibraryStore.open()
    let sample = Sample()
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await store.edit { $0 = sample.library }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    let empty = await store.snapshot()
    #expect(empty.library == Library())
    #expect(!empty.canUndo)
    let imported = try await store.edit { $0.add(sample.library.entries.map { Entry(trackID: $0.trackID) }) }
    let allTagged = try await store.edit { library in
        library.tags.append(sample.focus)
        for index in library.entries.indices { library.entries[index].tagIDs.insert(sample.focus.id) }
    }
    #expect(allTagged.library.entries.allSatisfy { $0.tagIDs == [sample.focus.id] })
    #expect(try await store.undo().library == imported.library)
    #expect(try await store.undo().library == Library())
}

@Test func backupPreviewVersionAndSQLRollback() async throws {
    let files = Sandbox()
    let sample = Sample()
    defer { try? files.remove() }
    let source = try await LibraryStore.open()
    try await source.edit { $0 = sample.library }
    let archive = try await source.backup()
    let target = try await LibraryStore.open(at: files.db)
    let original = try await target.edit { $0.tags.append(Tag(name: "Keep")) }
    #expect(try await target.preview(archive) == sample.library)
    #expect(await target.snapshot().library == original.library)

    var invalid = try #require(try JSONSerialization.jsonObject(with: archive) as? [String: Any])
    invalid["version"] = 99
    let newer = try JSONSerialization.data(withJSONObject: invalid)
    await #expect(throws: LibraryError.self) { try await target.restore(newer) }
    await #expect(throws: LibraryError.self) { try await target.restore(Data([0])) }
    try files.execute(
        """
        CREATE TRIGGER fail_second BEFORE INSERT ON entries WHEN NEW.position = 1
        BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
        """)
    await #expect(throws: DatabaseError.self) { try await target.restore(archive) }
    #expect(await target.snapshot().library == original.library)
    let reloaded = try await LibraryStore.open(at: files.db)
    #expect(await reloaded.snapshot().library == original.library)
    try files.execute("DROP TRIGGER fail_second")
    #expect(try await target.restore(archive).library == sample.library)
    #expect(try await target.undo().library == original.library)
    #expect(try await target.undo().library == Library())
}

@Test func disconnectedEntriesAndDemoNeverCrossWorkspaces() async throws {
    let sample = Sample()
    let files = Sandbox()
    defer { try? files.remove() }
    let personal = try await LibraryStore.open(at: files.db)
    var mixed = sample.library
    mixed.entries[0].provenance = .provider
    mixed.entries[1].provenance = .provider
    mixed.pins += [.search, .saved, .playlists]
    try await personal.edit { [mixed] in $0 = mixed }
    let provider = mixed.entries[0].trackID
    let preview = ImportPreview(provider.uri + "  My own label", existing: mixed.entries)
    let adopted = try await personal.edit { $0.add(preview.accepted) }
    #expect(adopted.library.entries[0].provenance == .personal)
    #expect(adopted.library.entries[0].label == "My own label")
    #expect(adopted.library.entries[0].tagIDs == sample.library.entries[0].tagIDs)
    #expect(adopted.library.entries[0].id == sample.library.entries[0].id)
    let backup = try await personal.backup()
    let independentlyAuthored = try await personal.preview(backup)
    #expect(!String(decoding: backup, as: UTF8.self).contains(mixed.entries[1].trackID.rawValue))
    let disconnected = try await personal.disconnect()
    #expect(!disconnected.canUndo && !disconnected.canRedo)
    #expect(disconnected.library == independentlyAuthored)
    #expect(disconnected.library.entries.count == 3)
    #expect(disconnected.library.pins == sample.library.pins)
    #expect(try await personal.undo().library == disconnected.library)
    let demoSeed = Library(entries: [Entry(trackID: TrackID("CadenceDemo00000000001")!, provenance: .demo)])
    let url = files.folder.appending(path: "demo.sqlite")
    let demo = try await LibraryStore.open(at: url, seed: demoSeed)
    try await demo.edit { $0.entries[0].label = "Changed" }
    let reloadedDemo = try await LibraryStore.open(at: url, seed: demoSeed)
    #expect(await reloadedDemo.snapshot().library.entries.first?.label == "Changed")
    let demoBackup = try await demo.backup()
    await #expect(throws: LibraryError.self) { try await personal.restore(demoBackup) }
    await #expect(throws: LibraryError.self) { try await demo.restore(backup) }
    await #expect(throws: LibraryError.self) { try await personal.edit { $0.add(demoSeed.entries) } }
    let erased = try await personal.erase()
    #expect(erased.library == Library())
    #expect(!erased.canUndo && !erased.canRedo)
    #expect(try await personal.undo().library == Library())
}

private func makeFirstSchema(_ files: Sandbox, sample: Sample) throws {
    try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
    let queue = try DatabaseQueue(path: files.db.path)
    try LibraryDatabase.migrator.migrate(queue, upTo: "library")
    try queue.write { db in
        try db.execute(sql: "INSERT INTO workspace VALUES (1, 0, 0)")
        // Seed the historical entries layout independently of the current writer.
        var catalog = sample.library
        catalog.entries = []
        try LibraryDatabase.write(catalog, replacing: Library(), in: db)
        for (index, entry) in sample.library.entries.enumerated() {
            try db.execute(
                sql: "INSERT INTO entries VALUES (?, ?, ?, ?, ?, ?, NULL)",
                arguments: [
                    entry.id, index, entry.trackID.rawValue, entry.provenance.rawValue, entry.label,
                    entry.addedAt.timeIntervalSinceReferenceDate,
                ])
            for tagID in entry.tagIDs {
                try db.execute(sql: "INSERT INTO entry_tags VALUES (?, ?)", arguments: [entry.id, tagID])
            }
        }
    }
}

@Test func reactionsMigratePreserveDecisionsAndUndo() async throws {
    let files = Sandbox()
    let sample = Sample()
    defer { try? files.remove() }
    try makeFirstSchema(files, sample: sample)
    let v3 = try DatabaseQueue(path: files.db.path)
    try LibraryDatabase.migrator.migrate(v3, upTo: "personal-play-counts")
    let store = try await LibraryStore.open(at: files.db)
    let initial = await store.snapshot()
    #expect(initial.readOnlyReason == nil)
    #expect(initial.library == sample.library)
    let archiveWithoutReactions = try await store.backup()
    let first = sample.library.entries[0]
    let liked = try await store.edit {
        $0.setReaction(.love, for: first)
        $0.pins.append(.reaction(.love))
    }
    #expect(liked.library.results(for: .reaction(.love), at: now).map(\.id) == [first.id])
    #expect(sample.results(liked).map(\.id) == [first.id])
    let deferred = try await store.edit { $0.setReaction(.later, for: first) }
    #expect(deferred.library.results(for: .reaction(.love), at: now).isEmpty)
    #expect(try await store.undo().library == liked.library)
    #expect(try await store.redo().library == deferred.library)
    let reopened = try await LibraryStore.open(at: files.db)
    #expect(await reopened.snapshot().library == deferred.library)
    let archive = try await reopened.backup()
    #expect(try await reopened.restore(archiveWithoutReactions).library == sample.library)
    #expect(try await reopened.restore(archive).library == deferred.library)
    let cleared = try await reopened.edit { $0.setReaction(nil, for: first) }
    #expect(cleared.library.entries == sample.library.entries)
    let final = try await LibraryStore.open(at: files.db)
    #expect(await final.snapshot().library == cleared.library)
}

@Test func reactionsRespectProviderAndDemoBoundaries() async throws {
    let personal = try await LibraryStore.open()
    let imported = Entry(trackID: TrackID("T000000000000000000001")!, provenance: .provider)
    let other = Entry(trackID: TrackID("T000000000000000000002")!, provenance: .provider)
    let marked = try await personal.edit {
        $0.setReaction(.pass, for: imported)
        $0.setReaction(.love, for: other)
    }
    #expect(try await personal.undo().library == Library())
    #expect(try await personal.redo().library == marked.library)
    let pasted = try await personal.edit { $0.add([Entry(trackID: imported.trackID, label: "My copy")]) }
    #expect(pasted.library.entries.first?.id == imported.id)
    #expect(pasted.library.entries.first?.reaction == .pass)
    let archive = try await personal.backup()
    let disconnected = try await personal.disconnect()
    #expect(disconnected.library.entries == [pasted.library.entries[0]])
    #expect(!disconnected.canUndo)
    #expect(try await personal.preview(archive) == disconnected.library)
    let sample = Entry(trackID: TrackID("CadenceDemo00000000001")!, provenance: .demo)
    let demo = try await LibraryStore.open(seed: Library(entries: [sample]))
    let changed = try await demo.edit { $0.setReaction(.later, for: sample) }
    #expect(changed.library.entries.first?.reaction == .later)
    await #expect(throws: LibraryError.self) { try await demo.edit { $0.setReaction(.love, for: other) } }
    await #expect(throws: LibraryError.self) { try await personal.edit { $0.setReaction(.pass, for: sample) } }
}

@Test func migrationPreservesDataAndUnknownSchemaOpensReadOnly() async throws {
    let files = Sandbox()
    let sample = Sample()
    defer { try? files.remove() }
    try makeFirstSchema(files, sample: sample)
    let current = try await LibraryStore.open(at: files.db)
    #expect(await current.snapshot().library == sample.library)
    let queue = try DatabaseQueue(path: files.db.path)
    let migrated = try await queue.read { db in
        try db.indexes(on: "entry_tags").contains { $0.columns == ["tag_id", "entry_id"] }
    }
    #expect(migrated)
    try files.execute("PRAGMA user_version = 99")
    let future = try await LibraryStore.open(at: files.db)
    #expect(await future.snapshot().readOnlyReason != nil)
    await #expect(throws: LibraryError.self) { try await future.erase() }
    await #expect(throws: LibraryError.self) { try await future.backup() }
    let export = files.folder.appending(path: "export.sqlite")
    try await future.exportDatabase(to: export)
    let copy = try DatabaseQueue(path: export.path)
    let version = try await copy.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }
    #expect(version == 99)
    let rows = try await copy.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entries") }
    #expect(rows == 4)
}

@Test func unsupportedRuleVersionPreservesOriginalDatabase() async throws {
    let files = Sandbox()
    let sample = Sample()
    defer { try? files.remove() }
    let store = try await LibraryStore.open(at: files.db)
    try await store.edit { $0 = sample.library }
    var future = sample.playlist
    future.version += 1
    let encoded = try JSONEncoder().encode(future)
    try files.execute("UPDATE smart_playlists SET definition = ?", arguments: [encoded])
    let recovery = try await LibraryStore.open(at: files.db)
    #expect(await recovery.snapshot().readOnlyReason != nil)
    #expect(await recovery.snapshot().library.entries == sample.library.entries)
    await #expect(throws: LibraryError.self) { try await recovery.edit { $0.entries.removeAll() } }
    let queue = try DatabaseQueue(path: files.db.path)
    let preserved = try await queue.read { try Data.fetchOne($0, sql: "SELECT definition FROM smart_playlists") }
    #expect(preserved == encoded)
}

@Test func personalCountImportKeepsUnknownAndZeroDistinctAcrossMigration() async throws {
    let files = Sandbox()
    defer { try? files.remove() }
    let sample = Sample()
    let ids = sample.library.entries.map(\.trackID)
    try makeFirstSchema(files, sample: sample)
    let old = try DatabaseQueue(path: files.db.path)
    try LibraryDatabase.migrator.migrate(old, upTo: "membership-and-time-indexes")
    let store = try await LibraryStore.open(at: files.db)
    let before = await store.snapshot()
    #expect(before.readOnlyReason == nil)
    #expect(before.library.playCounts == nil)
    let input = "\u{feff}spotify_uri,plays\r\n\"\(ids[0].uri)\",\"24\"\r\n\(ids[1].url.absoluteString),0"
    let incoming = try PlayCounts(text: input)
    let saved = try await store.edit { $0.playCounts = incoming }
    #expect(saved.library.playCounts?[ids[0]] == 24)
    #expect(saved.library.playCounts?[ids[1]] == 0)
    #expect(saved.library.playCounts?[ids[2]] == nil)
    let more = try PlayCounts(text: "\(ids[0].rawValue)\t9")
    let replaced = try await store.edit { $0.playCounts?.merge(more) }
    #expect(replaced.library.playCounts?[ids[0]] == 9)
    #expect(replaced.library.playCounts?[ids[1]] == 0)
    #expect(try await store.undo().library == saved.library)
    let reopened = try await LibraryStore.open(at: files.db)
    #expect(await reopened.snapshot().library == saved.library)
    let backup = try await reopened.backup()
    #expect(try await reopened.erase().library.playCounts == nil)
    #expect(try await reopened.restore(backup).library == saved.library)
    for text in [
        "\(ids[0].uri),-4", "\(ids[0].uri),", "\(ids[0].uri),1.2", "\(ids[0].uri),3\n\(ids[0].url),2",
        "spotify_uri,plays", "spotify:track:CadenceDemo00000000010,1", "invalid,6",
    ] {
        #expect(throws: LibraryError.self) { try PlayCounts(text: text) }
    }
    #expect(await reopened.snapshot().library == saved.library)
}
