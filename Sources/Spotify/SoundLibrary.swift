import Domain
import Foundation
import Observation

/// The archive is independent of the personal library, demo library and Spotify credentials.
/// Only the bundled helper ever opens the source files. A ready installation opens read-only.
@Observable @MainActor
public final class SoundLibrary {
    public let directory: URL
    public let recoveryFolder: URL?
    public private(set) var ready = false
    public private(set) var popularityReady = false
    public private(set) var busy = false
    public private(set) var status = "Choose your local Embeat files to explore by sound."
    public private(set) var issue: String?
    @ObservationIgnored private let engine = SoundEngine()
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var helper: Process?
    private let executable: URL

    public init(directory: URL, recoveryFolder: URL?, executable: URL? = nil) {
        self.directory = directory.appending(path: "Embeat/45m-ae53c75e", directoryHint: .isDirectory)
        self.recoveryFolder = recoveryFolder
        self.executable =
            executable ?? Bundle.main.bundleURL.appending(path: "Contents/Helpers/cadence-embeat")
    }

    public func start(importing choice: URL? = nil) {
        guard !busy, !popularityReady else { return }
        let fs = FileManager.default
        let recovery = choice ?? recoveryFolder.flatMap { fs.fileExists(atPath: $0.path) ? $0 : nil }
        guard recovery != nil || fs.fileExists(atPath: directory.path) else { return }
        busy = true
        status = "Checking local music catalog…"
        issue = nil
        job = Task { [weak self] in
            guard let self else { return }
            defer {
                busy = false
                helper = nil
                job = nil
            }
            do {
                if (try? await engine.load(directory)) != nil { ready = true }
                if await !engine.hasPopularity {
                    try Task.checkCancellation()
                    try await build(from: recovery)
                    try Task.checkCancellation()
                    try await engine.load(directory)
                }
                try Task.checkCancellation()
                ready = true
                popularityReady = await engine.hasPopularity
                status = "\(SoundArchive.count.formatted()) tracks · On this Mac"
            } catch {
                if Task.isCancelled {
                    status = "Preparation paused. Resume here or reopen Cadence."
                } else {
                    status = ready ? "Sound ready · Popularity unavailable" : "Local sound search is unavailable."
                    issue = (error as? PreparationError)?.message ?? error.localizedDescription
                }
            }
        }
    }

    public func pause() {
        job?.cancel()
        if let helper, helper.isRunning { helper.terminate() }
    }

    private struct PreparationError: Error { let message: String }

    private func build(from source: URL?) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = executable
        process.arguments = source.map { [$0.path] } ?? []
        process.currentDirectoryURL = directory
        process.environment = [
            "VECLIB_MAXIMUM_THREADS": "1", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        helper = process
        status = "Preparing sound search in the background…"
        try process.run()
        try? pipe.fileHandleForWriting.close()
        var message: String?
        var complete = false
        for try await line in pipe.fileHandleForReading.bytes.lines {
            try Task.checkCancellation()
            guard let text = line.split(separator: " ", maxSplits: 1).last else { continue }
            if text.hasPrefix("Error: ") {
                message = String(text.dropFirst(7))
                continue
            }
            if text == "Ready" {
                complete = true
            } else if text.hasPrefix("Committed "),
                let count = Int(text.dropFirst("Committed ".count).prefix(while: \.isNumber))
            {
                status = "Analyzing sound · \(count.formatted()) of \(SoundArchive.count.formatted())"
            } else if text.hasPrefix("Assigned ") || text.contains("centroid")
                || text.hasPrefix("Clustering")
            {
                status = "Grouping similar tracks…"
            } else if text.hasPrefix("Restoring ") {
                status = "Restoring duration and year filters…"
            } else if text.hasPrefix("Stored ") || text.hasPrefix("Reading ") {
                status = "Preparing titles and artists…"
            } else if text.hasPrefix("Checking ") {
                status = "Verifying source files…"
            } else if text.hasPrefix("Indexing popularity") || text.hasPrefix("Indexed popularity") {
                status = "Preparing popularity by style…"
            } else if text.hasPrefix("Indexing ") {
                status = "Indexing recordings…"
            }
        }
        try Task.checkCancellation()
        if let message { throw PreparationError(message: message) }
        guard complete else {
            throw PreparationError(
                message: "Preparation stopped. Check free space, then try again to resume.")
        }
    }

    func vectors(for tracks: [TrackInfo]) async throws -> [TrackID: [Float]] {
        try await engine.vectors(for: tracks)
    }

    func reference(genre: String?, duration: DurationFilter, filters: TrackFilters) async throws -> PopularityDistribution? {
        try await engine.reference(genre: genre, duration: duration, filters: filters)
    }

    public func ratings(
        _ tracks: [TrackID: TrackInfo?], genre: String?, duration: DurationFilter, filters: TrackFilters,
        sourceScores: [TrackID: Int] = [:]
    ) async throws -> [TrackID: TrackPopularity] {
        guard popularityReady else { return [:] }
        return try await engine.ratings(
            tracks, genre: genre, duration: duration, filters: filters, sourceScores: sourceScores)
    }

    public func find(
        from anchor: TrackInfo, duration: DurationFilter, filters: TrackFilters,
        avoid: Set<String>, skip: Set<TrackID>
    ) async throws -> SoundNeighbors? {
        guard ready, !anchor.id.isDemo else { return nil }
        return try await engine.find(
            anchor, duration: duration, filters: filters, avoid: avoid, skip: skip)
    }
}
