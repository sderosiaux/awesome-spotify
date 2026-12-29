// Read the pinned EmbeatMLP numeric buffers. Never loads objects or executes a checkpoint.
// GD Studio/Embeat e3a32a64003f3ae1c7118ac3bbc576e56bcec9c7.
// GD-Studio/embeat-track2vec 69b0e6caa428b7415f72ea7ce8df53732e10cbad.
import Accelerate
import CryptoKit
import Foundation

struct Invalid: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
func check(_ ok: Bool, _ message: String) throws { if !ok { throw Invalid(message) } }

func verified(_ path: String, _ sha256: String) throws -> Data {
    let file = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    let fingerprint = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
    try check(fingerprint == sha256, "Unsupported revision of \(path)")
    return file
}

func write<T: Encodable>(_ value: T, _ path: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(value).write(to: URL(fileURLWithPath: path), options: .atomic)
}

func norm(_ x: [Float]) throws -> [Float] {
    let n = cblas_snrm2(Int32(x.count), x, 1)
    try check(n.isFinite && n >= 1e-8, "Invalid vector")
    return x.map { $0 / n }
}

func dot(_ x: [Float], _ y: [Float]) -> Float {
    precondition(x.count == y.count)
    return min(1, max(-1, cblas_sdot(Int32(x.count), x, 1, y, 1)))
}

// Only the uncompressed float buffers of the pinned zip are needed. The pickle inside is never read.
struct MLP {
    let data: [[Float]]
    init() throws {
        let file = try verified(SoundArchive.weights, SoundArchive.weightHash)
        data = try file.withUnsafeBytes { raw in
            func u16(_ i: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: i, as: UInt16.self)) }
            func u32(_ i: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: i, as: UInt32.self)) }
            let end = file.count - 22
            try check(u32(end) == 0x0605_4b50, "Expected zip directory")
            var pos = u32(end + 16)
            var map = [Int: [Float]]()
            for _ in 0..<u16(end + 10) {
                try check(u32(pos) == 0x0201_4b50 && u16(pos + 10) == 0, "Expected stored zip member")
                let key = String(decoding: raw[(pos + 46)..<(pos + 46 + u16(pos + 28))], as: UTF8.self)
                let count = u32(pos + 24)
                let local = u32(pos + 42)
                pos += 46 + u16(pos + 28) + u16(pos + 30) + u16(pos + 32)
                guard key.hasPrefix("step_330/data/"), let i = Int(key.dropFirst("step_330/data/".count)),
                    i < 54, ![10, 18, 26, 34, 42, 50].contains(i)
                else { continue }
                let start = local + 30 + u16(local + 26) + u16(local + 28)
                try check(
                    u32(local) == 0x0403_4b50 && count % 4 == 0 && start + count <= raw.count, "Bad tensor")
                let values = (0..<(count / 4)).map {
                    raw.loadUnaligned(fromByteOffset: start + 4 * $0, as: Float.self)
                }
                try check(values.allSatisfy(\.isFinite) && map[i] == nil, "Duplicate or invalid tensor")
                map[i] = values
            }
            try check(map.count == 48, "Expected 48 model buffers")
            return (0..<54).map { map[$0] ?? [] }
        }
    }
    func layer(_ x: [Float], _ base: Int, _ activate: Bool = true) -> [Float] {
        let w = data[base]
        var y = data[base + 1]
        precondition(w.count == x.count * y.count)
        cblas_sgemv(
            CblasRowMajor, CblasNoTrans, Int32(y.count), Int32(x.count), 1, w, Int32(x.count), x, 1, 1,
            &y, 1)
        if activate {
            let slope = data[base + 7][0]
            for j in y.indices {
                let z = (y[j] - data[base + 4][j]) / sqrt(data[base + 5][j] + 1e-5)
                let a = z * data[base + 2][j] + data[base + 3][j]
                y[j] = a >= 0 ? a : slope * a
            }
        }
        return y
    }
    func encode(_ fields: [String: Double]) throws -> [Float] {
        guard fields.values.allSatisfy({ $0.isFinite && abs($0) < 1e9 }) else {
            throw Invalid("Invalid feature")
        }
        let key = Int(fields["key"] ?? -1)
        let mode = Int(fields["mode"] ?? -1)
        let beats = Int(fields["time_signature"] ?? 0)
        let tempo = Int(fields["tempo"] ?? 0)
        let bpm = tempo >= 170 ? tempo / 2 : tempo
        let indices = [
            (0...11).contains(key) ? key + 1 : 0, (0...1).contains(mode) ? mode + 1 : 0,
            (3...7).contains(beats) ? beats - 2 : 0, bpm > 0 ? max(1, min(11, bpm / 10 - 5)) : 0,
        ]
        var discrete: [Float] = []
        for (i, index) in indices.enumerated() {
            let width = i == 0 ? 8 : 4
            discrete += data[i][(index * width)..<((index + 1) * width)]
        }
        let dense = [
            "danceability", "energy", "valence", "acousticness", "liveness", "speechiness",
            "instrumentalness",
        ]
        .map { Float((fields[$0] ?? 0.5) - 0.5) }
        let acoustic = layer(layer(dense, 20), 28)
        let category = layer(layer(discrete, 4), 12)
        return try norm(layer(layer(layer(acoustic + category, 36), 44), 52, false))
    }
}
