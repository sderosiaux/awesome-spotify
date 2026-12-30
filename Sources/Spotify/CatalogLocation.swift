import Darwin
import Foundation

/// Only a dedicated, marked installation can be removed. Original imports stay separate.
struct CatalogLocation: Sendable {
    enum Phase: String, Codable { case downloading, preparing, ready, retained }

    private struct Marker: Codable {
        let revision: String
        let phase: Phase
    }

    static let name = "Cadence Sound (\(SoundArchive.revision.prefix(8)))"
    private static let markerName = ".cadence-sound.json"
    static let spaceBudget = 41_000_000_000  // working set plus temporary files
    let root: URL
    private var marker: URL { root.appending(path: Self.markerName) }

    init(parent: URL) {
        root = parent.lastPathComponent == Self.name
            ? parent : parent.appending(path: Self.name, directoryHint: .isDirectory)
    }

    init?(savedAt file: URL) {
        guard let path = try? String(contentsOf: file, encoding: .utf8),
            path.hasPrefix("/"), URL(filePath: path).lastPathComponent == Self.name else { return nil }
        root = URL(filePath: path, directoryHint: .isDirectory)
    }

    func remember(at file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try root.path.write(to: file, atomically: true, encoding: .utf8)
    }

    var phase: Phase? {
        guard (try? Self.checkPath(Self.markerName, under: root)) != nil,
            let size = SoundArchive.size(marker), size < 1024,
            let data = try? Data(contentsOf: marker),
            let saved = try? JSONDecoder().decode(Marker.self, from: data),
            saved.revision == SoundArchive.revision else { return nil }
        return saved.phase
    }

    func create() throws {
        let fs = FileManager.default
        guard !fs.fileExists(atPath: root.path) else { throw CatalogProblem.occupied }
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        do { try write(.downloading) } catch {
            _ = rmdir(root.path)
            throw error
        }
    }

    func transition(to next: Phase) throws {
        guard phase != nil else { throw CatalogProblem.unavailable }
        try write(next)
    }

    private func write(_ value: Phase) throws {
        try JSONEncoder().encode(Marker(revision: SoundArchive.revision, phase: value))
            .write(to: marker, options: .atomic)
    }

    static func checkPath(_ relative: String, under root: URL) throws {
        var url = root
        for component in [""] + relative.split(separator: "/").map(String.init) {
            if !component.isEmpty { url.append(path: component) }
            var info = stat()
            if lstat(url.path, &info) != 0 {
                if errno == ENOENT { return }
                throw CatalogProblem.unavailable
            }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1) else { throw CatalogProblem.occupied }
        }
    }

    var downloaded: Int { CatalogFile.sources.reduce(0) { $0 + $1.downloaded(in: root) } }
    var hasSources: Bool { CatalogFile.sources.allSatisfy { SoundArchive.size(root.appending(path: $0.path)) == $0.bytes } }

    static func freeSpace(at folder: URL) -> Int? {
        var current = folder
        current.removeAllCachedResourceValues()
        let values = try? current.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ])
        if let bytes = values?.volumeAvailableCapacityForImportantUsage { return Int(bytes) }
        return values?.volumeAvailableCapacity
    }

    private static let sound = ["track_ids.npy", "vectors.npy", "track_ids.partial", "vectors.partial", "progress.json"]
        .map { "sound/" + $0 }
    private static let cells = ["cells.f16", "rows.u32", "centers.f32", "cells.json"]
    private static let index: [String] = {
        let files = cells + ["filters.u32", "catalog.sqlite", "catalog.tmp", "catalog.tmp-journal",
            PopularityIndex.filename, PopularityIndex.filename + ".tmp"]
        return (files + (cells + ["cells.f16.tmp"]).map { "staging/" + $0 }).map { SoundArchive.indexFolder + "/" + $0 }
    }()

    var requiredSpace: Int {
        let existing = (Self.sound + Self.index).reduce(0) { sum, path in
            // Staging and temporary indexes restart from scratch.
            guard !path.contains("staging/"), !path.hasSuffix(".tmp") else { return sum }
            return sum + (SoundArchive.size(root.appending(path: path)) ?? 0)
        }
        return max(0, Self.spaceBudget - downloaded - existing)
    }

    func validate() throws {
        guard phase != nil else { throw CatalogProblem.unavailable }
        for path in Self.sound + Self.index + ["manifest.json", ".preparing"] {
            try Self.checkPath(path, under: root)
        }
        for file in CatalogFile.sources {
            try Self.checkPath(file.path, under: root)
            try Self.checkPath(file.path + ".part", under: root)
        }
    }

    func remove(keepSources: Bool) throws {
        try validate()
        let lock = open(root.appending(path: ".preparing").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw CatalogProblem.unavailable }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw CatalogProblem("Preparation is still stopping. Try again shortly.")
        }
        try transition(to: keepSources ? .retained : .downloading)
        var files = Self.index + Self.sound + ["manifest.json", ".preparing"]
        if !keepSources {
            files += CatalogFile.sources.flatMap { [$0.path, $0.path + ".part"] }
            files.append(Self.markerName)
        }
        // unlink never deletes a directory. Leave unrelated files exactly where they are.
        for path in files {
            if unlink(root.appending(path: path).path) != 0 && errno != ENOENT {
                throw CatalogProblem("Some files could not be removed. Check folder permissions and try again.")
            }
        }
        for path in ["\(SoundArchive.indexFolder)/staging", SoundArchive.indexFolder, "sound",
            "source", "checkpoints/EmbeatMLP", "checkpoints"] { _ = rmdir(root.appending(path: path).path) }
        if !keepSources { _ = rmdir(root.path) }
    }
}
