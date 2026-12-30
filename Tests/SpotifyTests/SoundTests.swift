import Domain
import Foundation
import Testing

@testable import Spotify

struct SoundTests {
    @Test func packedRowsHaveTheSameLayoutOnIntelAndAppleSilicon() throws {
        let row = (0..<8).map { SIMD8<Float>(1, -1, 0.5, -0.25, 0, 1.0 / 3, 0.125, Float($0)) }
        let query = Array(repeating: SIMD8<Float>(1, 2, 4, 8, 0, 0, 8, 1), count: 8)
        var packed = [SoundRow.PackedLane](repeating: .zero, count: 8)
        try SoundRow.pack(row, into: &packed)
        let bits = packed.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        #expect(bits.count == 64)
        #expect(Array(bits.suffix(8)) == [0x3c00, 0xbc00, 0x3800, 0xb400, 0, 0x3555, 0x3000, 0x4700])
        let score = try SoundRow.dot(query, packed)
        #expect(score == 28)
    }

    @Test func conflictingEditionsNeedOneUnambiguousDuration() {
        let versions = [(ordinal: 2, seconds: Optional(240)), (ordinal: 5, seconds: Optional(258))]
        #expect(LocalCatalog.recording(versions, duration: nil) == nil)
        #expect(LocalCatalog.recording(versions, duration: 242_000) == 2)
        #expect(LocalCatalog.recording(versions, duration: 242_001) == nil)
        #expect(LocalCatalog.recording(versions + [(8, 241)], duration: 240_000) == nil)
        #expect(LocalCatalog.recording([(8, nil)], duration: nil) == 8)
    }

    @Test func honestDirectionsAndChangingVotes() throws {
        func item(_ i: Int, energy: Int?, tempo: Int, styles: [String] = []) -> SoundRecord {
            SoundRecord(
                track: TrackInfo(
                    id: TrackID(String(format: "s%021d", i))!, title: "Title \(i)", artist: "Artist \(i)"),
                tempo: tempo, energy: energy, styles: styles)
        }
        let seed = item(1, energy: 500, tempo: 123, styles: ["house"])
        let close = item(2, energy: 510, tempo: 120)
        let shared = item(3, energy: 521, tempo: 124, styles: ["house"])
        let slow = item(4, energy: 438, tempo: 118)
        let fast = item(5, energy: 574, tempo: 132)
        let next = item(6, energy: 588, tempo: 137)
        let neighbors = SoundNeighbors(seed: seed, candidates: [close, shared, slow, fast, next])
        let paths = neighbors.paths()
        #expect(paths.map(\.title) == ["Same scene", "Close in sound", "Softer", "More energy"])
        let rules = PickRules(entries: [Entry(trackID: fast.track.id, reaction: .pass)], at: testStart) { _ in nil }
        let filtered = DirectionMix.playable(paths, using: rules, skipping: [])
        #expect(filtered.last?.tracks.first?.id == next.track.id)
        #expect(filtered.last?.leadMeasurement == next.summary)
        #expect(filtered.allSatisfy { $0.source == .sound })
        let unknown = item(7, energy: nil, tempo: 0)
        #expect(SoundNeighbors(seed: unknown, candidates: [close, fast]).paths().count == 1)
    }

    @Test @MainActor func absentCatalogLeavesNormalStartupAlone() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = SoundLibrary(directory: root, recoveryFolder: nil)
        library.start()
        #expect(!library.ready && !library.busy && library.issue == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CADENCE_EMBEAT_HELPER"] != nil))
    @MainActor func bundledPreparerRejectsIncompleteInputsAndAllowsRetry() async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        let input = root.appending(path: "Music/Cadence/Embeat")
        try fs.createDirectory(at: input, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        let path = try #require(ProcessInfo.processInfo.environment["CADENCE_EMBEAT_HELPER"])
        let library = SoundLibrary(directory: root, recoveryFolder: input, executable: URL(fileURLWithPath: path))
        func attempt() async throws {
            library.start()
            #expect(library.busy)
            while library.busy { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!library.ready)
            #expect(!fs.fileExists(atPath: library.directory.appending(path: "manifest.json").path))
        }
        try await attempt()
        let filename = URL(filePath: SoundArchive.sourceParts[0].source).lastPathComponent
        #expect(library.issue?.contains(filename) == true)
        try Data().write(to: input.appending(path: filename))
        try await attempt()
        #expect(library.issue?.contains("Wrong version or incomplete file") == true)
        #expect(!fs.fileExists(atPath: library.directory.appending(path: SoundArchive.sourceParts[0].source).path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CADENCE_EMBEAT_ARCHIVE"] != nil))
    func realArchiveLookup() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["CADENCE_EMBEAT_ARCHIVE"]))
        let index = try SoundIndex(root: root)
        let row = try #require(Int(env["CADENCE_EMBEAT_SEED_ROW"] ?? "0"))
        let id = try #require(index.id(at: row).flatMap(TrackID.init))
        #expect(index.row(for: id.rawValue) == row)
        let engine = SoundEngine()
        try await engine.load(root)
        let anchor = TrackInfo(id: id, title: "")
        let result = try await engine.find(
            anchor, duration: .any, filters: .init(), avoid: [], skip: [])
        let tracks = try #require(result?.tracks)
        #expect(!tracks.isEmpty && !tracks.contains(where: { $0.id == id }))
        #expect(Set(tracks.map(\.id)).count == tracks.count)
        let codes = tracks.compactMap(\.isrc)
        #expect(Set(codes).count == codes.count)
        let blocked = Set(tracks.prefix(4).map(\.id))
        let revisit = try await engine.find(
            anchor, duration: .any, filters: .init(), avoid: [], skip: blocked)
        #expect(revisit?.tracks.allSatisfy { !blocked.contains($0.id) } == true)
        let choice = try #require(tracks.first(where: { $0.durationMS != nil }))
        let limit = DurationFilter.around(seconds: try #require(choice.durationMS) / 1000)
        let filtered = try await engine.find(
            anchor, duration: limit, filters: .init(), avoid: [], skip: [])
        #expect(filtered?.tracks.allSatisfy { limit.matches($0.durationMS) } == true)
        let cancelled = Task { () throws -> [SoundIndex.Hit] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try index.nearest(to: row)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
