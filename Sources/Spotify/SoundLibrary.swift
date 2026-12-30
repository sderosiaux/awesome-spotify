import Domain
import Foundation
import Observation

/// The catalog is independent of the personal library and Spotify credentials.
/// Launch only opens local files. Network requests originate in connect() or resume().
@Observable @MainActor
public final class SoundLibrary {
    public enum Stage { case offer, authorizing, access, storage, downloading, preparing, paused, offline, retained, ready, removing }
    public static let datasetURL = CatalogHub.dataset
    public static let downloadSize = CatalogFile.total
    public static let spaceBudget = CatalogLocation.spaceBudget

    public let recoveryFolder: URL?
    public private(set) var ready = false
    public private(set) var popularityReady = false
    public private(set) var busy = false
    public private(set) var stage = Stage.offer
    public private(set) var status = "Compare tracks by tempo and energy on this Mac."
    public private(set) var issue: String?
    public private(set) var received = 0
    public private(set) var available: Int?
    public private(set) var notice = false
    public private(set) var installing = false
    public private(set) var destination: URL
    public var directory: URL { managed?.root ?? legacy }
    public var isManaged: Bool { managed != nil }
    public var canDownload: Bool { (available ?? 0) >= Self.spaceBudget }
    public var needsDownload: Bool { managed?.phase == .downloading }
    private var managed: CatalogLocation?
    private let legacy: URL
    private let defaultParent: URL
    private let pointer: URL
    private let executable: URL
    private let access: any CatalogAccess
    @ObservationIgnored private let engine = SoundEngine()
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var helper: Process?
    @ObservationIgnored private var token: String?

    public convenience init(directory: URL, recoveryFolder: URL?, executable: URL? = nil) {
        self.init(directory: directory, recoveryFolder: recoveryFolder, executable: executable, access: CatalogHub())
    }

    init(directory: URL, recoveryFolder: URL?, executable: URL? = nil, access: any CatalogAccess) {
        self.access = access
        let support = directory.appending(path: "Embeat", directoryHint: .isDirectory)
        legacy = support.appending(path: "45m-ae53c75e", directoryHint: .isDirectory)
        pointer = support.appending(path: "sound-location")
        defaultParent = recoveryFolder?.deletingLastPathComponent() ?? support
        destination = defaultParent
        self.recoveryFolder = recoveryFolder
        self.executable = executable ?? Bundle.main.bundleURL.appending(path: "Contents/Helpers/cadence-embeat")
    }

    public func start(importing choice: URL? = nil) {
        guard !busy, !popularityReady else { return }
        let fs = FileManager.default
        if let choice {
            let folder = CatalogLocation(parent: choice)
            if folder.phase != nil { chooseDestination(choice); return }
        } else {
            let local = CatalogLocation(parent: defaultParent)
            let saved = CatalogLocation(savedAt: pointer)
            if let location = saved ?? (local.phase == nil ? nil : local) {
                restore(location)
                return
            }
        }
        guard !isManaged else { return }
        let recovery = choice ?? recoveryFolder.flatMap { fs.fileExists(atPath: $0.path) ? $0 : nil }
        guard recovery != nil || fs.fileExists(atPath: legacy.path) else { return }
        token = nil
        installing = choice != nil
        run(.preparing) { try await self.prepare(from: recovery, announce: choice != nil) }
    }

    private func restore(_ location: CatalogLocation) {
        managed = location
        destination = location.root.deletingLastPathComponent()
        issue = nil
        received = location.downloaded
        installing = false
        switch location.phase {
        case .none:
            stage = .offline
            status = "Reconnect the catalog drive or choose the existing folder."
        case .downloading, .preparing:
            stage = .paused
            status = needsDownload ? "Download paused" : "Preparation paused"
        case .retained:
            stage = .retained
            status = "Source files kept for offline setup."
        case .ready:
            run(.preparing) { try await self.prepare(from: nil, announce: false) }
        }
    }

    public func chooseDestination(_ folder: URL? = nil) {
        guard !busy else { return }
        issue = nil
        let candidate = CatalogLocation(parent: folder ?? defaultParent)
        if candidate.phase != nil {
            do {
                try candidate.validate()
                try candidate.remember(at: pointer)
                token = nil
                restore(candidate)
            } catch { issue = error.localizedDescription }
        } else if stage == .offline {
            issue = "Choose the \(CatalogLocation.name) folder on your drive."
        } else {
            destination = candidate.root.deletingLastPathComponent()
            updateSpace()
        }
    }

    public func updateSpace() {
        var volume = destination
        if destination == defaultParent {
            while !FileManager.default.fileExists(atPath: volume.path), volume.path != "/" {
                volume = volume.deletingLastPathComponent()
            }
        }
        available = CatalogLocation.freeSpace(at: volume)
    }

    public func connect(newAccount: Bool = false) {
        guard !busy, !popularityReady else { return }
        if newAccount { token = nil }
        installing = true
        run(.authorizing) {
            self.status = "Waiting for Hugging Face…"
            if self.token == nil {
                let client = self.pointer.deletingLastPathComponent().appending(path: "hub-client-id")
                self.token = try await self.access.connect(clientFile: client)
            }
            try Task.checkCancellation()
            guard let token = self.token else { throw CatalogProblem.signIn }
            self.status = "Checking dataset access…"
            try await self.access.checkAccess(token: token)
            try Task.checkCancellation()
            if let location = self.managed {
                try await self.transfer(location, token: token)
            } else {
                self.updateSpace()
                self.stage = .storage
                self.status = "Choose where to keep your catalog."
            }
        }
    }

    public func download() {
        guard !busy, stage == .storage, let token else { return }
        installing = true
        updateSpace()
        guard canDownload else { issue = CatalogProblem.space.errorDescription; return }
        let location = CatalogLocation(parent: destination)
        run(.downloading) {
            if self.destination == self.defaultParent {
                try FileManager.default.createDirectory(at: self.destination, withIntermediateDirectories: true)
            }
            try location.create()
            self.managed = location
            try await self.transfer(location, token: token)
        }
    }

    private func transfer(_ location: CatalogLocation, token: String) async throws {
        try location.validate()
        try location.remember(at: pointer)
        guard let free = CatalogLocation.freeSpace(at: location.root), free >= location.requiredSpace else {
            throw CatalogProblem.space
        }
        try location.transition(to: .downloading)
        stage = .downloading
        status = "Downloading from Hugging Face…"
        try await CatalogTransfer(root: location.root).run(token: token) { [weak self] bytes, verifying in
            await self?.show(bytes, verifying: verifying)
        }
        self.token = nil
        try Task.checkCancellation()
        try await prepare(from: nil, announce: true)
    }

    private func show(_ bytes: Int, verifying: Bool) {
        received = bytes
        status = verifying ? "Verifying the download…" : "Downloading from Hugging Face…"
    }

    public func resume() {
        guard !busy else { return }
        guard let managed else { start(); return }
        guard stage != .offline, let phase = managed.phase else { restore(managed); return }
        installing = true
        if phase == .downloading {
            connect()
        } else {
            run(.preparing) { try await self.prepare(from: nil, announce: true) }
        }
    }

    public func pause() {
        guard stage != .removing else { return }
        job?.cancel()
        if let helper, helper.isRunning { helper.terminate() }
    }

    public func dismissNotice() {
        notice = false
        installing = false
    }

    public func driveWillUnmount(_ volume: URL) {
        guard let managed, managed.root.path.hasPrefix(volume.path + "/"), stage != .removing else { return }
        pause()
        ready = false
        popularityReady = false
        notice = false
        stage = .offline
        Task { await engine.unload() }
    }

    public func driveMounted() {
        guard !busy, stage == .offline, let managed, managed.phase != nil else { return }
        restore(managed)
    }

    public func forgetMissingDrive() {
        guard !busy, stage == .offline else { return }
        do {
            if FileManager.default.fileExists(atPath: pointer.path) { try FileManager.default.removeItem(at: pointer) }
            managed = nil
            received = 0
            destination = defaultParent
            leaveSetup()
        } catch { issue = error.localizedDescription }
    }

    public func leaveSetup() {
        guard !busy, !isManaged else { return }
        token = nil
        installing = false
        stage = .offer
        issue = nil
        status = "Compare tracks by tempo and energy on this Mac."
    }

    public func remove(keepSources: Bool) {
        guard !busy, let location = managed else { return }
        guard !keepSources || location.hasSources else {
            issue = "Some source files are missing. Keep the index until you have a full copy."
            return
        }
        run(.removing) {
            self.token = nil
            self.status = "Removing local files…"
            self.notice = false
            self.installing = false
            self.ready = false
            self.popularityReady = false
            await self.engine.unload()
            try await Task.detached(priority: .utility) {
                try location.remove(keepSources: keepSources)
            }.value
            if keepSources {
                self.stage = .retained
                self.status = "Source files kept for offline setup."
            } else {
                try? FileManager.default.removeItem(at: self.pointer)
                self.managed = nil
                self.received = 0
                self.destination = self.defaultParent
                self.stage = .offer
                self.status = "Sound catalog removed."
            }
        }
    }

    private func run(_ initial: Stage, operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        stage = initial
        issue = nil
        job = Task {
            defer { busy = false; helper = nil; job = nil }
            do {
                try Task.checkCancellation()
                try await operation()
            } catch {
                if stage == .offline { return }
                let problem = error as? CatalogProblem
                if !Task.isCancelled, problem == .access {
                    stage = .access
                    status = "Waiting for dataset access"
                    return
                }
                let network = stage == .authorizing || stage == .downloading
                if problem == .signIn || stage == .authorizing { token = nil }
                if let managed {
                    stage = managed.phase == nil ? .offline : .paused
                } else {
                    stage = token == nil ? .offer : .storage
                }
                status = ready ? "Sound ready · Popularity unavailable"
                    : needsDownload ? "Download paused" : network ? "Setup paused" : "Preparation paused"
                guard !Task.isCancelled else { return }
                if let problem { issue = problem.errorDescription }
                else if error is SpotifyError { issue = CatalogProblem.signIn.errorDescription }
                else if (error as? CocoaError)?.code == .fileWriteOutOfSpace { issue = CatalogProblem.space.errorDescription }
                else if error is URLError { issue = "Check your internet connection, then try again." }
                else if network && !(error is CocoaError) { issue = CatalogProblem.retry.errorDescription }
                else { issue = (error as? PreparationError)?.message ?? error.localizedDescription }
            }
        }
    }

    private func prepare(from source: URL?, announce: Bool) async throws {
        stage = .preparing
        status = "Checking local music catalog…"
        try managed?.validate()
        if (try? await engine.load(directory)) != nil { ready = true }
        if await !engine.hasPopularity {
            try Task.checkCancellation()
            if let managed {
                guard managed.hasSources else {
                    try managed.transition(to: .downloading)
                    throw CatalogProblem("Some source files are missing. Resume to restore them from Hugging Face.")
                }
                guard let free = CatalogLocation.freeSpace(at: managed.root), free >= managed.requiredSpace else {
                    throw CatalogProblem.space
                }
                try managed.transition(to: .preparing)
            }
            try await build(from: source)
            try Task.checkCancellation()
            try await engine.load(directory)
        }
        try Task.checkCancellation()
        if let managed, managed.phase != .ready { try managed.transition(to: .ready) }
        ready = true
        popularityReady = await engine.hasPopularity
        stage = .ready
        installing = false
        notice = announce
        status = "\(SoundArchive.count.formatted()) tracks · On this Mac"
    }

    private struct PreparationError: Error { let message: String }

    private func build(from source: URL?) async throws {
        if !isManaged { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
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
        if let message {
            if let managed, message.hasPrefix("Choose a folder containing ") {
                try managed.transition(to: .downloading)
                throw CatalogProblem("A source file failed verification. Resume to replace it from Hugging Face.")
            }
            throw PreparationError(message: message)
        }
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
