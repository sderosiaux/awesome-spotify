import Accelerate
import Foundation
import simd

/// An inverted file over unit vectors. Probe nearby cells in half precision, then score
/// the shortlist against the original vectors. All large files are mapped read-only.
struct SoundIndex: Sendable {
    struct Hit: Sendable {
        let row: Int
        let cosine: Float
    }
    let archive: SoundArchive
    let partitions: SoundPartitions
    private let ids, vectors, centers, packed, rows: Data
    private let filters: Data

    init(root: URL) throws {
        let folder = root.appending(path: SoundArchive.indexFolder)
        let source = try SoundArchive.open(root)
        archive = source
        partitions = try SoundPartitions.open(folder, for: source)
        ids = try Data(contentsOf: root.appending(path: source.track_ids.path), options: .alwaysMapped)
        vectors = try Data(
            contentsOf: root.appending(path: source.vectors.path), options: .alwaysMapped)
        centers = try Data(contentsOf: folder.appending(path: "centers.f32"), options: .alwaysMapped)
        packed = try Data(contentsOf: folder.appending(path: "cells.f16"), options: .alwaysMapped)
        rows = try Data(contentsOf: folder.appending(path: "rows.u32"), options: .alwaysMapped)
        filters = try Data(contentsOf: folder.appending(path: "filters.u32"), options: .alwaysMapped)
        guard ids.count == source.track_ids.bytes, vectors.count == source.vectors.bytes,
            packed.count == source.rows * 128, rows.count == source.rows * 4,
            centers.count == (partitions.boundaries.count - 1) * 256,
            filters.count == rows.count
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    func id(at row: Int) -> String? {
        guard (0..<archive.rows).contains(row) else { return nil }
        return ids.withUnsafeBytes { raw in
            let start = 128 + row * 22
            return String(decoding: raw[start..<(start + 22)], as: UTF8.self)
        }
    }

    func row(for id: String) -> Int? {
        guard id.utf8.count == 22 else { return nil }
        return ids.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let keys = raw.baseAddress! + 128
            return id.withCString { target in
                let bounds = archive.idRunBoundaries
                for (first, end) in zip(bounds, bounds.dropFirst()) {
                    var lo = first
                    var hi = end
                    while lo < hi {
                        let i = (lo + hi) / 2
                        let match = memcmp(keys + i * 22, target, 22)
                        if match == 0 { return i }
                        if match < 0 { lo = i + 1 } else { hi = i }
                    }
                }
                return nil
            }
        }
    }

    private func probes(_ q: [Float], count: Int) -> [Int] {
        let n = partitions.boundaries.count - 1
        var scores = [Float](repeating: 0, count: n)
        centers.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            vDSP_mmul(
                raw.bindMemory(to: Float.self).baseAddress!, 1, q, 1, &scores, 1, vDSP_Length(n), 1, 64)
        }
        return Array(scores.indices.sorted { scores[$0] > scores[$1] }.prefix(count))
    }

    func vector(at row: Int) -> [Float] {
        precondition((0..<archive.rows).contains(row))
        let start = 32 + row * 64
        return vectors.withUnsafeBytes { Array($0.bindMemory(to: Float.self)[start..<(start + 64)]) }
    }

    func nearest(
        to seed: Int, limit: Int = 96, probes count: Int = 48,
        seconds: ClosedRange<Int>? = nil, years: ClosedRange<Int>? = nil
    ) throws -> [Hit] {
        guard (0..<archive.rows).contains(seed), (1...512).contains(limit), (1...512).contains(count)
        else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let query = vector(at: seed)
        let cells = probes(query, count: count)
        let bounds = partitions.boundaries
        let capacity = limit + 24
        var best: [Hit] = []
        best.reserveCapacity(capacity + 1)
        var floor = -Float.infinity
        let filter = seconds == nil && years == nil ? Data() : filters
        try packed.withUnsafeBytes { data in
            try rows.withUnsafeBytes { order in
                try filter.withUnsafeBytes { mask in
                    try query.withUnsafeBytes { input in
                        let matrix = data.baseAddress!.assumingMemoryBound(to: SoundRow.PackedLane.self)
                        let rowNumbers = order.bindMemory(to: UInt32.self)
                        let facets = mask.bindMemory(to: UInt32.self)
                        let x = input.baseAddress!.assumingMemoryBound(to: SIMD8<Float>.self)
                        for c in cells {
                            try Task.checkCancellation()
                            for i in bounds[c]..<bounds[c + 1] {
                                if !facets.isEmpty {
                                    let f = facets[i]
                                    if let seconds, !seconds.contains(Int(f & 0xfffff)) { continue }
                                    if let years, !years.contains(Int(f >> 20)) { continue }
                                }
                                let score = try SoundRow.dot(x, matrix + i * 8)
                                guard score > floor else { continue }
                                let row = Int(rowNumbers[i])
                                guard row < archive.rows else { throw CocoaError(.fileReadCorruptFile) }
                                if row == seed { continue }
                                let pos = best.firstIndex { score > $0.cosine } ?? best.count
                                best.insert(Hit(row: row, cosine: score), at: pos)
                                if best.count > capacity { best.removeLast() }
                                if best.count == capacity { floor = best[capacity - 1].cosine }
                            }
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()
        return try vectors.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Float.self).baseAddress! + 32
            let refined = try best.map { item in
                try Task.checkCancellation()
                // Only the shortlist needs this precision. A Float reduction can
                // change the last match by one ULP between Intel and Apple silicon.
                let candidate = p + item.row * 64
                var sum = 0.0
                for i in query.indices { sum += Double(query[i]) * Double(candidate[i]) }
                let score = Float(sum)
                guard score.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                return Hit(row: item.row, cosine: max(-1, min(1, score)))
            }
            return Array(
                refined.sorted {
                    $0.cosine == $1.cosine ? $0.row < $1.row : $0.cosine > $1.cosine
                }.prefix(limit))
        }
    }
}
