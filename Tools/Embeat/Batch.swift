import Accelerate
import DuckLocal
import Foundation
import simd

// Float32 row-major scratch reused across Parquet batches. Every output width is divisible by 4.
final class Matrix {
    let rows: Int, cols: Int
    let storage: UnsafeMutableRawPointer
    let f: UnsafeMutablePointer<Float>
    let v: UnsafeMutablePointer<SIMD4<Float>>
    init(_ r: Int, _ n: Int) {
        rows = r
        cols = n
        storage = .allocate(byteCount: r * n * 4, alignment: 64)
        f = storage.assumingMemoryBound(to: Float.self)
        v = storage.assumingMemoryBound(to: SIMD4<Float>.self)
    }
    deinit { storage.deallocate() }
}

struct Dense {
    let n: Int, m: Int
    let w: Matrix, b: Matrix
    let slope: Float?
    init(_ mlp: MLP, _ base: Int, linear: Bool = false) {
        let data = mlp.data
        m = data[base + 1].count
        n = data[base].count / m
        w = Matrix(m, n)
        b = Matrix(1, m)
        slope = linear ? nil : data[base + 7][0]
        for j in 0..<m {
            let gain: Float = linear ? 1 : data[base + 2][j] / sqrt(data[base + 5][j] + 1e-5)
            b.f[j] =
                linear
                ? data[base + 1][j] : (data[base + 1][j] - data[base + 4][j]) * gain + data[base + 3][j]
            for k in 0..<n { w.f[j * n + k] = data[base][j * n + k] * gain }
        }
    }
    func apply(_ x: Matrix, _ y: Matrix, _ count: Int) {
        precondition(x.rows >= count && y.rows >= count && x.cols == n && y.cols == m)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasTrans, Int32(count), Int32(m), Int32(n),
            1, x.f, Int32(n), w.f, Int32(n), 0, y.f, Int32(m))
        let width = m / 4
        let bias = b.v
        let p = y.v
        if let a = slope {
            let alpha = SIMD4<Float>(repeating: a)
            for r in 0..<count {
                let row = p.advanced(by: r * width)
                for j in 0..<width {
                    let z = row[j] + bias[j]
                    row[j] = z.replacing(with: z * alpha, where: z .< .zero)
                }
            }
        } else {
            for r in 0..<count {
                let row = p.advanced(by: r * width)
                for j in 0..<width { row[j] += bias[j] }
            }
        }
    }
}

final class Engine {
    let mlp: MLP
    let acousticA: Dense, acousticB: Dense, mixA: Dense, mixB: Dense, projection: Dense
    let lookup: Matrix
    let input: Matrix, a: Matrix, b: Matrix, fusion: Matrix, h1: Matrix, h2: Matrix, output: Matrix
    let capacity: Int
    init() throws {
        let weights = try MLP()
        mlp = weights
        acousticA = Dense(weights, 20)
        acousticB = Dense(weights, 28)
        mixA = Dense(weights, 36)
        mixB = Dense(weights, 44)
        projection = Dense(weights, 52, linear: true)
        let cap = Int(duckdb_vector_size())
        capacity = cap
        input = Matrix(cap, 7)
        a = Matrix(cap, 64)
        b = Matrix(cap, 64)
        fusion = Matrix(cap, 128)
        h1 = Matrix(cap, 256)
        h2 = Matrix(cap, 256)
        output = Matrix(cap, 64)
        // The discrete tower has only 2,808 possible inputs, including all unknown buckets.
        let n = 13 * 3 * 6 * 12
        lookup = Matrix(n, 64)
        let categorical = Matrix(n, 20)
        for i in 0..<n {
            let bins = [i / (3 * 6 * 12), i / (6 * 12) % 3, i / 12 % 6, i % 12]
            var offset = 0
            for k in 0..<4 {
                let width = k == 0 ? 8 : 4
                for j in 0..<width {
                    categorical.f[20 * i + offset + j] = weights.data[k][bins[k] * width + j]
                }
                offset += width
            }
        }
        let tmp = Matrix(n, 64)
        Dense(weights, 4).apply(categorical, tmp, n)
        Dense(weights, 12).apply(tmp, lookup, n)
    }

    func encode(_ integers: [UnsafePointer<Int32>], _ dense: [UnsafePointer<Float>], _ count: Int)
        throws
    {
        precondition(count > 0 && count <= capacity)
        let x = input.f
        for j in 0..<7 {
            let col = dense[j]
            for r in 0..<count {
                let f = col[r]
                guard f.isFinite else { throw Invalid("Non-finite source descriptor") }
                x[7 * r + j] = f - 0.5
            }
        }
        acousticA.apply(input, a, count)
        acousticB.apply(a, b, count)
        let key = integers[0]
        let mode = integers[1]
        let time = integers[2]
        let tempo = integers[3]
        let joined = fusion.f
        for i in 0..<count {
            let k = Int(key[i])
            let m = Int(mode[i])
            let t = Int(time[i])
            let raw = Int(tempo[i])
            let bpm = raw >= 170 ? raw / 2 : raw
            let slotK = (0...11).contains(k) ? k + 1 : 0
            let slotM = (0...1).contains(m) ? m + 1 : 0
            let slotT = (3...7).contains(t) ? t - 2 : 0
            let slotBPM = bpm > 0 ? max(1, min(11, bpm / 10 - 5)) : 0
            let idx = ((slotK * 3 + slotM) * 6 + slotT) * 12 + slotBPM
            let destination = joined.advanced(by: 128 * i)
            memcpy(destination, b.f.advanced(by: 64 * i), 256)
            memcpy(destination.advanced(by: 64), lookup.f.advanced(by: 64 * idx), 256)
        }
        mixA.apply(fusion, h1, count)
        mixB.apply(h1, h2, count)
        projection.apply(h2, output, count)
        let p = output.v
        for i in 0..<count {
            let row = p.advanced(by: i * 16)
            var sum = SIMD4<Float>.zero
            for j in 0..<16 { sum.addProduct(row[j], row[j]) }
            let ss = simd_reduce_add(sum)
            guard ss.isFinite && ss >= 1e-16 else { throw Invalid("Nonfinite or degenerate projection") }
            let scale = SIMD4<Float>(repeating: 1 / sqrt(ss))
            for j in 0..<16 { row[j] *= scale }
        }
    }
}
