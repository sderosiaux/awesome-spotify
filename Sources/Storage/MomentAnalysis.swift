import AVFoundation
import Accelerate
import Foundation
import SoundAnalysis
import os

public enum MomentError: LocalizedError {
    case unreadable, tooShort, silent, mismatched
    public var errorDescription: String? {
        switch self {
        case .unreadable: "Choose an unprotected audio file that this Mac can decode."
        case .tooShort: "Choose music at least 12 seconds long."
        case .silent: "No audible music was detected."
        case .mismatched: "The durations or recording codes differ. Choose the same version."
        }
    }
}

struct BeatGrid: Sendable {
    let bpm: Double
    let start: Double
}

enum MomentAnalysis {
    static func measure(_ url: URL, instruments: Bool) async throws -> MomentProfile {
        guard url.isFileURL, let file = try? AVAudioFile(forReading: url) else { throw MomentError.unreadable }
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate >= 8000, rate <= 192000, format.channelCount > 0, format.channelCount <= 32,
            file.length > 0
        else { throw MomentError.unreadable }
        let duration = Double(file.length) / rate
        guard duration >= 12 else { throw MomentError.tooShort }

        // A bounded, overlapping Hann window. Only five scalar envelopes survive each hop.
        let power = vDSP_Length(log2(rate * 0.046).rounded())
        let n = 1 << Int(power)
        let half = n / 2
        let hop = Int((rate / 100).rounded())
        let block = 32 * hop
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block)),
            let setup = vDSP_create_fftsetup(power, FFTRadix(kFFTRadix2))
        else { throw MomentError.unreadable }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var samples = [Float](repeating: 0, count: block + n)
        var input = window
        var real = [Float](repeating: 0, count: half)
        var imag = real
        var spectrum = real
        var last = real
        var diff = real
        let bands = [25, 120, 250, 3100, 5000, 10000].map { min(half, max(1, Int(Double($0 * n) / rate))) }
        var frames: [SIMD8<Float>] = []
        var pending = half
        let channels = Int(format.channelCount)
        let size = vDSP_Length(half)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: AVAudioFrameCount(block))
            let length = Int(buffer.frameLength)
            guard length > 0, let audio = buffer.floatChannelData else { break }
            samples.withUnsafeMutableBufferPointer { samples in
                let p = samples.baseAddress!.advanced(by: pending)
                vDSP_vclr(p, 1, vDSP_Length(length))
                var gain = 1 / Float(channels)
                for c in 0..<channels {
                    vDSP_vsma(audio[c], 1, &gain, p, 1, p, 1, vDSP_Length(length))
                }
            }
            pending += length
            var offset = 0
            while offset + n <= pending {
                samples.withUnsafeBufferPointer { p in
                    vDSP_vmul(p.baseAddress! + offset, 1, window, 1, &input, 1, vDSP_Length(n))
                }
                real.withUnsafeMutableBufferPointer { r in
                    imag.withUnsafeMutableBufferPointer { i in
                        var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                        input.withUnsafeBytes { raw in
                            vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &z, 1, size)
                        }
                        vDSP_fft_zrip(setup, &z, 1, power, FFTDirection(FFT_FORWARD))
                        z.imagp[0] = 0
                        vDSP_zvmags(&z, 1, &spectrum, 1, size)
                    }
                }
                var frame = SIMD8<Float>.zero
                spectrum.withUnsafeBufferPointer { p in
                    for band in 0..<3 {
                        let low = bands[band * 2]
                        let high = bands[band * 2 + 1]
                        if high > low {
                            vDSP_sve(p.baseAddress! + low, 1, &frame[band], vDSP_Length(high - low))
                        }
                    }
                    vDSP_sve(p.baseAddress!, 1, &frame[4], size)
                }
                var bins = Int32(half)
                vvlog1pf(&diff, spectrum, &bins)
                vDSP_vsub(last, 1, diff, 1, &spectrum, 1, size)
                swap(&last, &diff)
                var zero: Float = 0
                vDSP_vthr(spectrum, 1, &zero, &spectrum, 1, size)
                vDSP_sve(spectrum, 1, &frame[3], size)
                guard frame.sum().isFinite else { throw MomentError.unreadable }
                frames.append(frame)
                offset += hop
            }
            pending -= offset
            samples.withUnsafeMutableBufferPointer { p in
                _ = memmove(p.baseAddress!, p.baseAddress! + offset, pending * MemoryLayout<Float>.size)
            }
        }
        try Task.checkCancellation()
        let tick = Double(hop) / rate
        guard abs(Double(frames.count) * tick - duration) < 0.1 else { throw MomentError.unreadable }
        guard frames.count > 800, frames.contains(where: { $0[4] > 0.001 }) else { throw MomentError.silent }
        let timing = pulse(frames, tick: tick)
        let first = timing?.start ?? 0
        let step = timing.map { 60 / $0.bpm } ?? 0.5
        let classifier = instruments ? try await InstrumentScores.measure(url) : nil
        var beats: [SIMD8<Float>] = []
        for i in 0..<Int((Double(frames.count) * tick - first) / step) {
            let t = first + step * Double(i)
            let begin = Int((t / tick).rounded())
            let end = min(frames.count, Int(((t + step) / tick).rounded()))
            guard begin < end else { break }
            var beat = frames[begin..<end].reduce(.zero, +) / Float(end - begin)
            for channel in [0, 1, 2, 4] { beat[channel] = 10 * log10(beat[channel] + 1e-9) }
            if let tags = classifier?.at(t + step / 2) {
                beat[5] = tags.x
                beat[6] = tags.y
                beat[7] = tags.z
            }
            beats.append(beat)
        }
        guard beats.count >= 17 else { throw MomentError.tooShort }
        // Relative levels preserve headroom differences without rewarding louder masters.
        let reference = (0..<5).map { c in beats.map { $0[c] }.sorted()[beats.count * 9 / 10] }
        var compact = Data(capacity: beats.count * 8)
        for beat in beats {
            for c in 0..<8 {
                let x: Float
                switch c {
                case 3: x = beat[c] / max(0.001, reference[c] * 1.5)
                case 0, 1, 2, 4: x = (beat[c] - reference[c] + 32) / 36
                default: x = beat[c]
                }
                compact.append(UInt8((255 * max(0, min(1, x))).rounded()))
            }
        }
        return MomentProfile(
            start: first, step: step, bpm: timing?.bpm, duration: duration,
            classified: classifier != nil, frames: compact)
    }

    private static func pulse(_ frames: [SIMD8<Float>], tick: Double) -> BeatGrid? {
        var onset = frames.map { $0[3] }
        let mean = onset.reduce(0, +) / Float(onset.count)
        onset = onset.map { max(0, $0 - mean) }
        var total: Float = 0
        vDSP_svesq(onset, 1, &total, vDSP_Length(onset.count))
        guard total > 0 else { return nil }
        let lo = Int(60 / (195 * tick))
        let hi = Int(60 / (65 * tick))
        let scores = onset.withUnsafeBufferPointer { v in
            (0...hi + 1).map { lag -> Float in
                var score: Float = 0
                vDSP_dotpr(v.baseAddress!, 1, v.baseAddress! + lag, 1, &score, vDSP_Length(v.count - lag))
                return score / total
            }
        }
        guard let peak = (lo...hi).max(by: { scores[$0] < scores[$1] }),
            scores[peak] > 0.27
        else { return nil }
        let a = scores[peak - 1]
        let b = scores[peak]
        let c = scores[peak + 1]
        let spread = a - 2 * b + c
        let shift = spread < 0 ? Double(0.5 * (a - c) / spread) : 0
        let period = Double(peak) + max(-0.5, min(0.5, shift))
        var buckets = [Float](repeating: 0, count: peak)
        for (i, weight) in onset.enumerated() {
            buckets[Int(Double(i).truncatingRemainder(dividingBy: period).rounded()) % peak] += weight
        }
        let phase = buckets.indices.max { buckets[$0] < buckets[$1] } ?? 0
        return BeatGrid(bpm: 60 / (tick * period), start: Double(phase) * tick)
    }
}

/// Apple's built-in classifier is advisory. A failed classification leaves the
/// acoustic measurements usable, but cannot justify an instrument suggestion.
private final class InstrumentScores: NSObject, SNResultsObserving {
    private var rows: [(Double, Double, SIMD3<Float>)] = []
    private var failed = false
    private var cursor = 0
    private weak var analyzer: SNAudioFileAnalyzer?
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    static func measure(_ url: URL) async throws -> InstrumentScores? {
        try Task.checkCancellation()
        guard let file = try? SNAudioFileAnalyzer(url: url),
            let request = try? SNClassifySoundRequest(classifierIdentifier: .version1)
        else { return nil }
        let result = InstrumentScores()
        result.analyzer = file
        request.overlapFactor = 0
        do { try file.add(request, withObserver: result) } catch { return nil }
        // SoundAnalysis delivers results on its own queue, outside the Swift task.
        let flag = result.cancelled
        let finished = await withTaskCancellationHandler {
            await file.analyze()
        } onCancel: {
            flag.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return !finished || result.failed || result.rows.isEmpty ? nil : result
    }

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        if cancelled.withLock({ $0 }) {
            analyzer?.cancelAnalysis()
            return
        }
        guard let result = result as? SNClassificationResult else { return }
        var scores = SIMD3<Float>.zero
        for item in result.classifications {
            let score = Float(item.confidence)
            switch item.identifier {
            case "singing", "choir_singing", "rapping": scores.x = max(scores.x, score)
            case "guitar", "electric_guitar", "acoustic_guitar", "guitar_strum": scores.y = max(scores.y, score)
            case "keyboard_musical", "piano", "electric_piano", "synthesizer": scores.z = max(scores.z, score)
            default: break
            }
        }
        rows.append((result.timeRange.start.seconds, result.timeRange.end.seconds, scores))
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) { failed = true }
    func requestDidComplete(_ request: any SNRequest) {}

    func at(_ seconds: Double) -> SIMD3<Float> {
        while cursor < rows.count && rows[cursor].1 <= seconds { cursor += 1 }
        return cursor < rows.count && rows[cursor].0 <= seconds ? rows[cursor].2 : .zero
    }
}
