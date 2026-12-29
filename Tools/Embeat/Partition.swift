// One-time, offline preparation of an existing Cadence.Embeat.Sound.1 archive.
import Accelerate
import Foundation

let width = 64
let fanout = 128
let cells = fanout * fanout
let block = 65_536
var directory: URL {
    URL(fileURLWithPath: SoundArchive.indexFolder + "/staging", isDirectory: true)
}
func matrix(_ count: Int) -> UnsafeMutablePointer<Float> {
    .allocate(capacity: count * width)
}

func dots(
    _ x: UnsafePointer<Float>, _ n: Int, _ refs: UnsafePointer<Float>,
    _ output: UnsafeMutablePointer<Float>
) {
    cblas_sgemm(
        CblasRowMajor, CblasNoTrans, CblasTrans, Int32(n), Int32(fanout), Int32(width),
        1, x, Int32(width), refs, Int32(width), 0, output, Int32(fanout))
}

@inline(__always) func best(_ scores: UnsafePointer<Float>) -> (Int, Float) {
    var v: Float = 0
    var ix: vDSP_Length = 0
    vDSP_maxvi(scores, 1, &v, &ix, vDSP_Length(fanout))
    return (Int(ix), v)
}

// Spherical Lloyd updates. Empty cells keep the previous unit vector.
func split(
    _ input: UnsafePointer<Float>, _ n: Int, into centers: UnsafeMutablePointer<Float>, rounds: Int
) -> [Int] {
    precondition(n > 0)
    for i in 0..<fanout {
        let row = (2 * i + 1) * n / (2 * fanout)
        memcpy(centers + i * width, input + row * width, 256)
    }
    var classes = [Int](repeating: 0, count: n)
    let scores = UnsafeMutablePointer<Float>.allocate(capacity: min(n, block) * fanout)
    let sums = matrix(fanout)
    defer {
        scores.deallocate()
        sums.deallocate()
    }
    for pass in 0...rounds {
        memset(sums, 0, 256 * fanout)
        for base in stride(from: 0, to: n, by: block) {
            let size = min(block, n - base)
            dots(input + base * width, size, centers, scores)
            for j in 0..<size {
                let c = best(scores + j * fanout).0
                classes[base + j] = c
                if pass != rounds {
                    let p = sums + c * width
                    vDSP_vadd(p, 1, input + (base + j) * width, 1, p, 1, 64)
                }
            }
        }
        if pass == rounds { break }
        for c in 0..<fanout {
            let p = sums + c * width
            var len = cblas_snrm2(64, p, 1)
            if len > 1e-8 { vDSP_vsdiv(p, 1, &len, centers + c * width, 1, 64) }
        }
    }
    return classes
}

func train(_ vectors: UnsafePointer<Float>, _ count: Int) -> (
    UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>
) {
    let parents = matrix(fanout)
    let children = matrix(cells)
    // Stratify across the popularity-ordered archive without paging it all in.
    let stripes = 8192
    let perStripe = 64
    let n = stripes * perStripe
    let sample = matrix(n)
    let ordered = matrix(n)
    defer {
        sample.deallocate()
        ordered.deallocate()
    }
    for i in 0..<stripes {
        let start = (2 * i + 1) * count / (2 * stripes)
        memcpy(sample + i * perStripe * width, vectors + start * width, perStripe * 256)
    }
    let groups = split(sample, n, into: parents, rounds: 12)
    log("Coarse centroids ready")
    var bins = [[Int]](repeating: [], count: fanout)
    for i in groups.indices { bins[groups[i]].append(i) }
    for c in 0..<fanout {
        let members = bins[c].isEmpty ? [c] : bins[c]
        for (j, i) in members.enumerated() { memcpy(ordered + j * width, sample + i * width, 256) }
        _ = split(ordered, members.count, into: children + c * fanout * width, rounds: 8)
    }
    log("Leaf centroids ready")
    return (parents, children)
}

func assign(
    _ data: UnsafePointer<Float>, _ n: Int, _ parents: UnsafePointer<Float>,
    _ leaves: UnsafePointer<Float>
) -> [UInt16] {
    var result = [UInt16](repeating: 0, count: n)
    let scores = UnsafeMutablePointer<Float>.allocate(capacity: block * fanout)
    let ordered = matrix(block)
    defer {
        scores.deallocate()
        ordered.deallocate()
    }
    var maxima = [Float](repeating: -Float.infinity, count: block)
    var bins = [[Int]](repeating: [], count: fanout)
    // Compare two parent branches per row to reduce boundary errors. Queries probe leaves globally.
    for base in stride(from: 0, to: n, by: block) {
        let length = min(block, n - base)
        let input = data + base * width
        dots(input, length, parents, scores)
        for j in 0..<length {
            let row = scores + j * fanout
            let first = best(row).0
            row[first] = -.infinity
            bins[first].append(j)
            bins[best(row).0].append(j)
            maxima[j] = -.infinity
        }
        for c in 0..<fanout {
            let indexes = bins[c]
            if indexes.isEmpty { continue }
            for (j, i) in indexes.enumerated() { memcpy(ordered + j * width, input + i * width, 256) }
            dots(ordered, indexes.count, leaves + c * fanout * width, scores)
            for (j, i) in indexes.enumerated() {
                let (k, score) = best(scores + j * fanout)
                if score > maxima[i] {
                    maxima[i] = score
                    result[base + i] = UInt16(c * fanout + k)
                }
            }
            bins[c].removeAll(keepingCapacity: true)
        }
        if base % (block * 64) == 0 { log("Assigned \(base + length) / \(n)") }
    }
    return result
}

func pack(
    _ src: UnsafePointer<Float>, labels: [UInt16], centers: UnsafePointer<Float>,
    archive: SoundArchive
) throws {
    var bounds = [Int](repeating: 0, count: cells + 1)
    for bin in labels { bounds[Int(bin) + 1] += 1 }
    for i in 1...cells { bounds[i] += bounds[i - 1] }
    var offsets = bounds
    var ordinals = [UInt32](repeating: 0, count: labels.count)
    for (row, bin) in labels.enumerated() {
        ordinals[offsets[Int(bin)]] = UInt32(row)
        offsets[Int(bin)] += 1
    }
    let path = directory.appendingPathComponent("cells.f16")
    let stage = path.appendingPathExtension("tmp")
    let rows = labels.count
    // Scatter into bounded RAM once, then write sequentially. Avoid millions of random disk reads.
    let packed = UnsafeMutablePointer<SIMD8<Float16>>.allocate(capacity: rows * 8)
    defer { packed.deallocate() }
    var cursor = bounds
    let vectors = UnsafeRawPointer(src).assumingMemoryBound(to: SIMD8<Float>.self)
    for row in 0..<rows {
        let bin = Int(labels[row])
        let dest = packed + cursor[bin] * 8
        let source = vectors + row * 8
        for j in 0..<8 { dest[j] = SIMD8<Float16>(source[j]) }
        cursor[bin] += 1
    }
    log("Writing \(rows) half precision rows")
    try Data(bytesNoCopy: packed, count: rows * 128, deallocator: .none).write(to: stage)
    try FileManager.default.moveItem(at: stage, to: path)
    try ordinals.withUnsafeBytes {
        try Data($0).write(to: directory.appendingPathComponent("rows.u32"), options: .atomic)
    }
    try Data(bytes: centers, count: cells * 256).write(
        to: directory.appendingPathComponent("centers.f32"), options: .atomic)
    let meta = SoundPartitions(
        version: 1, vectorSHA256: archive.vectors.sha256, trackSHA256: archive.track_ids.sha256,
        boundaries: bounds)
    try JSONEncoder().encode(meta).write(
        to: directory.appendingPathComponent("cells.json"), options: .atomic)
    log(
        "Completed \(cells) cells, max occupancy \(zip(bounds,bounds.dropFirst()).map { $1 - $0 }.max()!)"
    )
}

func partition() throws {
    let archive = try SoundArchive.open(URL(fileURLWithPath: "."))
    guard archive.format == "Cadence.Embeat.Sound.1", archive.dimensions == width,
        (1_048_576...Int(UInt32.max)).contains(archive.rows), archive.vectors.dataOffset == 128
    else { throw CocoaError(.fileReadCorruptFile) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("cells.f16").path)
    else { throw CocoaError(.fileWriteFileExists) }
    let vectors = try Data(
        contentsOf: URL(fileURLWithPath: "sound/vectors.npy"), options: .alwaysMapped)
    guard vectors.count == 128 + archive.rows * 256 else { throw CocoaError(.fileReadCorruptFile) }
    try vectors.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let src = (raw.baseAddress! + 128).assumingMemoryBound(to: Float.self)
        log("Clustering \(archive.rows) existing embeddings")
        let (parents, leaves) = train(src, archive.rows)
        defer {
            parents.deallocate()
            leaves.deallocate()
        }
        let labels = assign(src, archive.rows, parents, leaves)
        try pack(src, labels: labels, centers: leaves, archive: archive)
    }
}
