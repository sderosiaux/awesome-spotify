import CryptoKit
import Foundation
import Testing

@testable import Spotify

struct CatalogSetupTests {
    private let fs = FileManager.default

    private actor Gate: CatalogAccess {
        var connections = 0
        var checks = 0

        func connect(clientFile: URL) async throws -> String {
            connections += 1
            return "test"
        }

        func checkAccess(token: String) async throws {
            checks += 1
            if checks == 1 { throw CatalogProblem.access }
        }
    }

    @Test @MainActor func accessIsExplicitAndApprovalWaitsForDownloadConfirmation() async throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let gate = Gate()
        let app = SoundLibrary(directory: base, recoveryFolder: nil, access: gate)
        app.start()
        #expect(await gate.connections == 0)
        app.connect()
        while app.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(app.stage == .access && !app.isManaged)
        app.connect()
        while app.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await gate.connections == 1)
        #expect(await gate.checks == 2)
        #expect(app.stage == .storage && app.available != nil)
        app.chooseDestination(base)
        #expect(app.destination.path == base.path)
        #expect(app.received == 0 && !app.isManaged && !app.busy)
        #expect(try fs.contentsOfDirectory(atPath: base.path).isEmpty)
        app.leaveSetup()
        #expect(app.stage == .offer)
        app.connect()
        while app.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await gate.connections == 2)
    }

    @Test @MainActor func rebuildingMissingFilesCannotStartNetworkAccess() async throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let gate = Gate()
        let folder = CatalogLocation(parent: base)
        try folder.create()
        try folder.transition(to: .retained)
        let app = SoundLibrary(directory: base, recoveryFolder: base.appending(path: "Embeat"), access: gate)
        app.start()
        app.resume()
        while app.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await gate.connections == 0)
        #expect(app.stage == .paused && app.needsDownload && app.issue != nil)
        app.driveWillUnmount(base)
        #expect(app.stage == .offline)
        app.driveMounted()
        #expect(app.stage == .paused)
        #expect(await gate.connections == 0)
    }

    private func temporary() throws -> URL {
        let url = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func source(_ payload: Data, path: String = "source/part", gated: Bool = true) -> CatalogFile {
        CatalogFile(path: path, url: CatalogHub.dataset.appending(path: path), bytes: payload.count,
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(), gated: gated)
    }

    private static func reply(_ request: URLRequest, data: Data, range: String) throws -> (URL, HTTPURLResponse) {
        let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try data.write(to: tmp)
        return (tmp, HTTPURLResponse(url: request.url!, statusCode: 206,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Range": range])!)
    }

    @Test func restrictedSourcesAndModelMatchHelper() {
        let files = CatalogFile.sources
        #expect(CatalogFile.total == 9_486_637_116)
        #expect(files.dropLast().map(\.path) == SoundArchive.sourceParts.map(\.source))
        #expect(files.dropLast().map(\.sha256) == SoundArchive.sourceParts.map(\.sourceSHA256))
        #expect(files.dropLast().allSatisfy { $0.gated && $0.url.path.contains("/\(SoundArchive.revision)/data/") })
        #expect(files.last?.gated == false)
        #expect(files.last?.sha256 == SoundArchive.weightHash)
        #expect(files.last?.url.path.hasSuffix("/\(SoundArchive.modelRevision)/\(SoundArchive.weights)") == true)
    }

    @Test func onlyRangesReachTheDownloadCDN() throws {
        var request = URLRequest(url: CatalogFile.sources[0].url)
        request.setValue("Bearer test", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=1-7", forHTTPHeaderField: "Range")
        let redirected = try #require(CatalogHub.redirect(request, to: URL(string: "https://us.aws.cdn.hf.co/file")!))
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(redirected.value(forHTTPHeaderField: "Range") == "bytes=1-7")
        for invalid in ["http://cdn.hf.co", "https://cdn.hf.co.example.org", "https://nothf.co"] {
            #expect(CatalogHub.redirect(request, to: URL(string: invalid)!) == nil)
        }
        request.httpMethod = "POST"
        #expect(CatalogHub.redirect(request, to: redirected.url!) == nil)
        let denied = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: ["X-Error-Code": "GatedRepo"])!
        #expect(CatalogHub.failure(denied) == .access)
        let revoked = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
        #expect(CatalogHub.failure(revoked) == .signIn)
    }

    @Test func interruptionPreservesProgressAndSkipsCompleteSources() async throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let bytes = Data(0..<8)
        let files = [source(bytes), source(bytes, path: "model", gated: false)]
        let interrupted = CatalogTransfer(root: base, files: files, chunk: 4) { request in
            let gated = request.url == files[0].url
            #expect(request.value(forHTTPHeaderField: "Authorization") == (gated ? "Bearer test" : nil))
            if request.value(forHTTPHeaderField: "Range") == "bytes=0-3" {
                return try Self.reply(request, data: bytes.prefix(4), range: "bytes 0-3/8")
            }
            if !gated { throw CancellationError() }
            return try Self.reply(request, data: bytes.suffix(4), range: "bytes 4-7/8")
        }
        await #expect(throws: CancellationError.self) { try await interrupted.run(token: "test") { _, _ in } }
        #expect(files.map { $0.downloaded(in: base) } == [8, 4])
        #expect(!fs.fileExists(atPath: base.appending(path: "model").path))
        let resumed = CatalogTransfer(root: base, files: files, chunk: 4) { request in
            #expect(request.url == files[1].url)
            #expect(request.value(forHTTPHeaderField: "Range") == "bytes=4-7")
            return try Self.reply(request, data: bytes.suffix(4), range: "bytes 4-7/8")
        }
        try await resumed.run(token: "test") { _, _ in }
        #expect(try Data(contentsOf: base.appending(path: "model")) == bytes)
        #expect(!fs.fileExists(atPath: base.appending(path: "model.part").path))
    }

    @Test func invalidRangesAndWrongHashesAreNeverPublished() async throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let data = Data([4, 5, 6])
        let file = source(data)
        for range in ["bytes 1-3/3", "bytes 0-2/3"] {
            let transfer = CatalogTransfer(root: base, files: [file]) { request in
                try Self.reply(request, data: Data([0, 1, 2]), range: range)
            }
            await #expect(throws: CatalogProblem.self) { try await transfer.run(token: "test") { _, _ in } }
            #expect(file.downloaded(in: base) == 0)
            #expect(!fs.fileExists(atPath: base.appending(path: file.path).path))
        }
    }

    @Test @MainActor func relaunchAndRemovalStayInsideManagedFolder() async throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let drive = base.appending(path: "external")
        try fs.createDirectory(at: drive, withIntermediateDirectories: true)
        let location = CatalogLocation(parent: drive)
        try location.create()
        let file = location.root.appending(path: CatalogFile.sources[0].path)
        try fs.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file.appendingPathExtension("part"))
        let extra = location.root.appending(path: "keep.txt")
        try Data([7]).write(to: extra)
        let first = SoundLibrary(directory: base, recoveryFolder: nil)
        first.start(importing: location.root)
        #expect(first.stage == .paused && first.received == 3)
        let second = SoundLibrary(directory: base, recoveryFolder: nil)
        second.start()
        #expect(second.stage == .paused && !second.busy && second.received == 3)
        let offline = base.appending(path: "unmounted")
        try fs.moveItem(at: drive, to: offline)
        let third = SoundLibrary(directory: base, recoveryFolder: nil)
        third.start()
        #expect(third.stage == .offline && !third.busy && !fs.fileExists(atPath: drive.path))
        try fs.moveItem(at: offline, to: drive)
        third.start()
        #expect(third.stage == .paused && third.received == 3)
        third.remove(keepSources: false)
        while third.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(third.stage == .offer && !third.isManaged)
        #expect(try Data(contentsOf: extra) == Data([7]))
        #expect(!fs.fileExists(atPath: file.appendingPathExtension("part").path))
        #expect(location.phase == nil)
    }

    @Test @MainActor func keepSourcesDoesNotRebuildUntilRequested() throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let folder = CatalogLocation(parent: base)
        try folder.create()
        let marker = folder.root.appending(path: "manifest.json")
        try Data([0]).write(to: marker)
        let source = folder.root.appending(path: SoundArchive.weights)
        try fs.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: source)
        try folder.remove(keepSources: true)
        #expect(folder.phase == .retained)
        #expect(!fs.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: source) == Data([1]))
        let app = SoundLibrary(directory: base, recoveryFolder: base.appending(path: "Embeat"))
        app.start()
        #expect(app.stage == .retained && !app.busy)
    }

    @Test func refusesUnmarkedAndLinkedFolders() throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let folder = CatalogLocation(parent: base)
        try fs.createDirectory(at: folder.root, withIntermediateDirectories: true)
        #expect(throws: CatalogProblem.self) { try folder.create() }
        #expect(throws: CatalogProblem.self) { try folder.remove(keepSources: false) }
        try fs.removeItem(at: folder.root)
        try folder.create()
        try fs.createSymbolicLink(at: folder.root.appending(path: "sound"), withDestinationURL: base)
        #expect(throws: CatalogProblem.self) { try folder.remove(keepSources: false) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CADENCE_VERIFY_PUBLIC_MODEL"] == "1"))
    func publicModelViaRealHuggingFaceRedirects() async throws {
        let base = try temporary()
        defer { try? fs.removeItem(at: base) }
        let file = try #require(CatalogFile.sources.last)
        let download = CatalogTransfer(root: base, files: [file], chunk: 800_000)
        try await download.run(token: "") { _, _ in }
        #expect(SoundArchive.size(base.appending(path: file.path)) == file.bytes)
    }
}
