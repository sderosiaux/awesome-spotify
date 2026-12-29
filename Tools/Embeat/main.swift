import CryptoKit
import Darwin
import Foundation
import SQLite3

nonisolated var fs: FileManager { .default }
nonisolated var root: URL { URL(fileURLWithPath: fs.currentDirectoryPath, isDirectory: true) }
nonisolated let index = URL(fileURLWithPath: SoundArchive.indexFolder, isDirectory: true)

func publish(_ from: URL, to: URL) throws {
    guard rename(from.path, to.path) == 0 else {
        throw Invalid("Could not install \(to.lastPathComponent). Check free space and permissions.")
    }
}

func fingerprint(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
        hash.update(data: chunk)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

// Accept only the immutable, data-only files for this revision. Never execute downloaded code.
func sources(_ folder: URL?, includeWeights: Bool) throws {
    var inputs = SoundArchive.sourceParts.map { ($0.source, $0.sourceSHA256) }
    if includeWeights { inputs.append((SoundArchive.weights, SoundArchive.weightHash)) }
    for (relative, expected) in inputs {
        let dest = root.appending(path: relative)
        log("Checking \(dest.lastPathComponent)")
        if (try? fingerprint(dest)) == expected { continue }
        guard let folder else { throw Invalid("Choose a folder containing \(dest.lastPathComponent).") }
        let filename = dest.lastPathComponent
        let options = [relative, filename, "data/" + filename, "EmbeatMLP/" + filename]
        guard
            let source = options.map({ folder.appending(path: $0) }).first(where: {
                fs.fileExists(atPath: $0.path)
            })
        else { throw Invalid("The selected folder is missing \(filename).") }
        try fs.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dest.appendingPathExtension("import")
        if fs.fileExists(atPath: tmp.path) { try fs.removeItem(at: tmp) }
        defer { try? fs.removeItem(at: tmp) }
        // Model snapshots may link into a download cache. Keep an independent, verified file.
        let file = source.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Invalid("Select the original local file for \(filename).")
        }
        try fs.copyItem(at: file, to: tmp)
        guard try fingerprint(tmp) == expected else {
            throw Invalid("Wrong version or incomplete file: \(filename).")
        }
        try publish(tmp, to: dest)
    }
}

func finishVectors() throws {
    log("Verifying all vector rows")
    let ids = root.appending(path: "sound/track_ids.partial")
    let vectors = root.appending(path: "sound/vectors.partial")
    guard SoundArchive.size(ids) == 128 + total * 22, SoundArchive.size(vectors) == 128 + total * 256
    else { throw Invalid("Incomplete array") }
    let checksum = try fingerprint(ids)
    guard checksum == SoundArchive.idHash else {
        throw Invalid("Track order differs from the verified catalog.")
    }
    let names = try Data(contentsOf: ids, options: .alwaysMapped)
    var boundaries = [0]
    names.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let p = raw.baseAddress! + 128
        for i in 1..<total where memcmp(p + (i - 1) * 22, p + i * 22, 22) > 0 { boundaries.append(i) }
    }
    boundaries.append(total)
    let manifest = SoundArchive(
        format: "Cadence.Embeat.Sound.1", rows: total, dimensions: 64,
        vectors: .init(
            sha256: try fingerprint(vectors), dataOffset: 128, bytes: 128 + total * 256,
            path: "sound/vectors.npy", dtype: "<f4", shape: [total, 64]),
        track_ids: .init(
            sha256: checksum, dataOffset: 128, bytes: 128 + total * 22, path: "sound/track_ids.npy",
            dtype: "|S22", shape: [total]),
        dataset: .init(revision: SoundArchive.revision, shards: SoundArchive.sourceParts),
        model: .init(revision: SoundArchive.modelRevision, sha256: SoundArchive.weightHash),
        idRunBoundaries: boundaries)
    try publish(ids, to: root.appending(path: manifest.track_ids.path))
    try publish(vectors, to: root.appending(path: manifest.vectors.path))
    try write(manifest, "manifest.json")
    try? fs.removeItem(atPath: progressFile)
}

func restoreCatalog(_ a: SoundArchive, filters: Bool) throws -> Bool {
    var db: OpaquePointer?
    defer { sqlite3_close_v2(db) }
    guard
        sqlite3_open_v2(index.appending(path: "catalog.sqlite").path, &db, SQLITE_OPEN_READONLY, nil)
            == SQLITE_OK
    else { return false }
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard
        sqlite3_prepare_v2(
            db, "SELECT sha256,rows,(SELECT max(ordinal) FROM recording) FROM provenance", -1, &stmt, nil)
            == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_ROW, let sha = sqlite3_column_text(stmt, 0),
        String(cString: sha) == a.track_ids.sha256, sqlite3_column_int64(stmt, 1) == a.rows,
        sqlite3_column_int64(stmt, 2) == a.rows - 1
    else { return false }
    if filters {
        log("Restoring duration and year filters")
        sqlite3_finalize(stmt)
        stmt = nil
        guard
            sqlite3_prepare_v2(
                db, "SELECT ordinal, seconds, year FROM recording ORDER BY ordinal", -1, &stmt, nil)
                == SQLITE_OK
        else { return false }
        var values = [UInt32]()
        values.reserveCapacity(a.rows)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard sqlite3_column_int64(stmt, 0) == values.count else { return false }
            let seconds = UInt32(clamping: sqlite3_column_int(stmt, 1))
            let year = UInt32(clamping: sqlite3_column_int(stmt, 2))
            values.append((seconds & 0xfffff) | (year << 20))
        }
        guard values.count == a.rows else { return false }
        try writeFilters(values, root: index)
    }
    return true
}

func prepare() throws {
    let lock = open(".preparing", O_CREAT | O_RDWR, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
        throw Invalid("Another preparation is already running.")
    }
    defer { close(lock) }
    let input = CommandLine.arguments.dropFirst().first.map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }
    var checked = false
    if (try? SoundArchive.open(root)) == nil {
        try sources(input, includeWeights: true)
        checked = true
        try fs.createDirectory(at: root.appending(path: "sound"), withIntermediateDirectories: true)
        try encode()
        do { try finishVectors() } catch {
            try? fs.removeItem(atPath: progressFile)
            throw error
        }
    }
    let archive = try SoundArchive.open(root)
    if (try? SoundPartitions.open(index, for: archive)) == nil {
        let staging = index.appending(path: "staging")
        if fs.fileExists(atPath: staging.path) { try fs.removeItem(at: staging) }
        try partition()
        _ = try SoundPartitions.open(staging, for: archive)
        for name in ["filters.u32", "cells.json"]
        where fs.fileExists(atPath: index.appending(path: name).path) {
            try fs.removeItem(at: index.appending(path: name))
        }
        for name in ["rows.u32", "centers.f32", "cells.f16", "cells.json"] {
            try publish(staging.appending(path: name), to: index.appending(path: name))
        }
        try? fs.removeItem(at: staging)
    }
    if try !restoreCatalog(
        archive, filters: SoundArchive.size(index.appending(path: "filters.u32")) != total * 4)
    {
        if !checked { try sources(input, includeWeights: false) }
        checked = true
        try buildCatalog()
    }
    guard try restoreCatalog(archive, filters: false) else {
        throw Invalid("Catalog could not be verified.")
    }
    let popularity = index.appending(path: PopularityIndex.filename)
    if (try? PopularityIndex(at: popularity, rows: archive.rows, trackHash: archive.track_ids.sha256)) == nil {
        if !checked { try sources(input, includeWeights: false) }
        try buildPopularity(archive)
    }
    log("Ready")
}

umask(0o077)
_ = setpriority(PRIO_PROCESS, 0, 16)
do { try prepare() } catch {
    if let invalid = error as? Invalid {
        log("Error: \(invalid.description)")
    } else {
        log("Error: \(error.localizedDescription)")
    }
    exit(1)
}
