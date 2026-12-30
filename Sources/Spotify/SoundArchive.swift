import Accelerate
import Foundation

// Also compiled into the bundled offline preparer. Offsets are zero-based physical Parquet rows.
struct SoundArchive: Codable {
    struct ArrayInfo: Codable {
        let sha256: String
        let dataOffset: Int
        let bytes: Int
        let path: String
        let dtype: String
        let shape: [Int]
    }
    struct Dataset: Codable {
        struct Shard: Codable, Equatable {
            let source: String
            let firstRow: Int
            let rows: Int
            let sourceSHA256: String
        }
        let revision: String
        let shards: [Shard]
    }
    struct Model: Codable {
        let revision: String
        let sha256: String
    }
    let format: String
    let rows: Int
    let dimensions: Int
    let vectors: ArrayInfo
    let track_ids: ArrayInfo
    let dataset: Dataset
    let model: Model
    let idRunBoundaries: [Int]

    static let revision = "ae53c75e3ebc1c22de80d56abc179cdaf9efba2a"
    static let modelRevision = "69b0e6caa428b7415f72ea7ce8df53732e10cbad"
    static let weightHash = "d284ab6e4f37e08c43fca5dfab792fa1bcc28009485ced09bd23f3e575f3e452"
    static let idHash = "4f73d38a8c495021a2111066437babae596c9d07c074b4b11489b3e67baf16b7"
    static let count = 45_059_660
    static let sourceParts = [
        Dataset.Shard(
            source: "source/train-00000-of-00003.parquet", firstRow: 0, rows: 15_019_887,
            sourceSHA256: "c368a02ed6622dd8ccf0850d358532765bae64c19e2a6dcc6b9f552db576f51e"),
        Dataset.Shard(
            source: "source/train-00001-of-00003.parquet", firstRow: 15_019_887, rows: 15_019_887,
            sourceSHA256: "7a2ffdca34486275f8ae4a2564192bb05aaca55f9f578a3cbc6f2f9070c5b840"),
        Dataset.Shard(
            source: "source/train-00002-of-00003.parquet", firstRow: 30_039_774, rows: 15_019_886,
            sourceSHA256: "6ff7d4f905f6cea3575a5fab679d4c9a01b51c8fcb3539e5bb9eac6d903dc72c"),
    ]
    static let weights = "checkpoints/EmbeatMLP/model.pt"
    static let indexFolder = "index-v1"
    static func size(_ url: URL) -> Int? {
        // A URL caches the first size it reads, even after a resumed write through FileHandle.
        var current = url
        current.removeCachedResourceValue(forKey: .fileSizeKey)
        return try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    static func open(_ root: URL) throws -> Self {
        let file = root.appending(path: "manifest.json")
        guard let size = size(file), size < 1_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        let a = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let b = a.idRunBoundaries
        guard a.format == "Cadence.Embeat.Sound.1", a.dimensions == 64,
            a.rows == count, a.dataset.revision == revision, a.dataset.shards == sourceParts,
            a.model.revision == modelRevision,
            a.model.sha256 == weightHash, a.track_ids.sha256 == idHash, b.first == 0, b.last == a.rows, b.count < 1024,
            zip(b, b.dropFirst()).allSatisfy({ $0 < $1 })
        else { throw CocoaError(.fileReadCorruptFile) }
        for (info, path, width, dtype) in [
            (a.vectors, "sound/vectors.npy", 256, "<f4"),
            (a.track_ids, "sound/track_ids.npy", 22, "|S22"),
        ] {
            guard info.path == path, info.bytes == a.rows * width + 128, info.dataOffset == 128,
                info.dtype == dtype, info.shape == (width == 22 ? [a.rows] : [a.rows, 64]),
                info.sha256.count == 64, self.size(root.appending(path: path)) == info.bytes
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        return a
    }
}

struct SoundPartitions: Codable {
    let version: Int
    let vectorSHA256: String
    let trackSHA256: String
    let boundaries: [Int]

    static func open(_ directory: URL, for archive: SoundArchive) throws -> Self {
        let file = directory.appending(path: "cells.json")
        guard let size = SoundArchive.size(file), size < 1_000_000 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let cells = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let b = cells.boundaries
        guard cells.version == 1, cells.vectorSHA256 == archive.vectors.sha256,
            cells.trackSHA256 == archive.track_ids.sha256, b.count == 16_385,
            b.first == 0, b.last == archive.rows, zip(b, b.dropFirst()).allSatisfy({ $0 <= $1 }),
            SoundArchive.size(directory.appending(path: "cells.f16")) == archive.rows * 128,
            SoundArchive.size(directory.appending(path: "rows.u32")) == archive.rows * 4,
            SoundArchive.size(directory.appending(path: "centers.f32")) == (b.count - 1) * 256
        else { throw CocoaError(.fileReadCorruptFile) }
        return cells
    }
}

// cells.f16 stores one 64-component IEEE binary16 vector per row. Swift has no
// Float16 SIMD on Intel Macs, so use Accelerate there for the same on-disk format.
enum SoundRow {
    #if arch(x86_64)
        typealias PackedLane = SIMD8<UInt16>

        private static func buffer<T>(_ lanes: UnsafePointer<T>) -> vImage_Buffer {
            vImage_Buffer(data: UnsafeMutableRawPointer(mutating: lanes), height: 1, width: 64,
                          rowBytes: 8 * MemoryLayout<T>.stride)
        }

        static func pack(_ source: UnsafePointer<SIMD8<Float>>, into target: UnsafeMutablePointer<PackedLane>) throws {
            var input = buffer(source), output = buffer(target)
            guard vImageConvert_PlanarFtoPlanar16F(&input, &output, vImage_Flags(kvImageDoNotTile)) == kvImageNoError
            else { throw CocoaError(.fileWriteUnknown) }
        }

        static func dot(_ query: UnsafePointer<SIMD8<Float>>, _ row: UnsafePointer<PackedLane>) throws -> Float {
            try withUnsafeTemporaryAllocation(of: SIMD8<Float>.self, capacity: 8) { values in
                var input = buffer(row), output = buffer(values.baseAddress!)
                guard vImageConvert_Planar16FtoPlanarF(&input, &output, vImage_Flags(kvImageDoNotTile)) == kvImageNoError
                else { throw CocoaError(.fileReadCorruptFile) }
                var acc = SIMD8<Float>.zero
                for j in 0..<8 { acc.addProduct(query[j], values[j]) }
                return acc.sum()
            }
        }
    #else
        typealias PackedLane = SIMD8<Float16>

        @inline(__always)
        static func pack(_ source: UnsafePointer<SIMD8<Float>>, into target: UnsafeMutablePointer<PackedLane>) throws {
            for j in 0..<8 { target[j] = PackedLane(source[j]) }
        }

        @inline(__always)
        static func dot(_ query: UnsafePointer<SIMD8<Float>>, _ row: UnsafePointer<PackedLane>) throws -> Float {
            var acc = SIMD8<Float>.zero
            for j in 0..<8 { acc.addProduct(query[j], SIMD8<Float>(row[j])) }
            return acc.sum()
        }
    #endif
}
