import Foundation

/// Seconds are the playback coordinate. A beat grid is only used to compare the
/// shape on either side of a point, independently of the recording's tempo.
public struct MomentProfile: Sendable, Codable {
    public let start: Double
    public let step: Double
    public let bpm: Double?
    public let duration: Double
    public let classified: Bool
    // One byte per feature per beat. Bass, body, highs, attack density, level,
    // voice, guitar and keys. No audio or reconstruction data.
    let frames: Data

    public var count: Int { frames.count / 8 }
    public func time(_ index: Int) -> Double { start + Double(index) * step }
    public func beat(_ seconds: Double) -> Int {
        min(count - 1, max(0, Int(((seconds - start) / step).rounded())))
    }
    func value(_ index: Int, _ channel: Int) -> Float {
        Float(frames[min(count - 1, max(0, index)) * 8 + channel]) / 255
    }
    public func level(_ index: Int) -> Double { Double(value(index, 4)) }
    public func bass(_ index: Int) -> Double { Double(value(index, 0)) }

    public func description(at seconds: Double) -> String {
        let v = signature(beat(nearbyChange(seconds)))
        var details: [String] = []
        if v[6] > 0.25 {
            details.append(v[13] > 0.2 ? "break and drop" : "bass returns")
        } else if v[6] < -0.25 {
            details.append("bass drops out")
        }
        if v[5] - v[0] > 0.25 { details.append("rising bass") }
        if v[26] - v[21] > 0.18 { details.append("building rhythm") }
        if v[26] < 0.18 { details.append("sparse rhythm") }
        if classified {
            for (i, label) in ["vocals", "guitar", "keys"].enumerated() where v[28 + i] > 0.3 { details.append(label) }
        }
        return details.joined(separator: ", ")
    }

    // A listener may click just after the change. Only the comparison window
    // can snap backwards. Playback and saved positions stay exact.
    public func nearbyChange(_ seconds: Double) -> Double {
        let current = beat(seconds)
        let range = max(1, current - Int(3 / step))...max(1, current)
        let best = range.max { salience($0) < salience($1) } ?? current
        return salience(best) > 0.34 ? time(best) : time(current)
    }

    func salience(_ i: Int) -> Float {
        let bass = value(i, 0) - value(i - 1, 0)
        let change = abs(value(i, 4) - value(i - 1, 4))
        return abs(bass) + change * 0.7 + max(0, bass) * 0.45 + value(i, 3) * 0.12
    }

    /// Keep both the strongest event and the interior of longer, steady
    /// sections. A single average would erase the break in an extended mix.
    var landmarks: [Int] {
        let end = count - 8
        guard end > 8 else { return [] }
        var ranked = (8..<end).filter { value($0, 4) > 0.04 }.sorted {
            let a = salience($0)
            let b = salience($1)
            return a == b ? $0 < $1 : a > b
        }
        guard !ranked.isEmpty else { return [] }
        var occupied = [Bool](repeating: false, count: count)
        let spacing = max(4, Int(6 / step))
        ranked = ranked.filter { i in
            guard !occupied[i] else { return false }
            for j in max(0, i - spacing)..<min(i + spacing + 1, count) { occupied[j] = true }
            return true
        }
        return ranked
    }

    func signature(_ i: Int) -> SIMD32<Float> {
        var result = SIMD32<Float>.zero
        let slices = [-8, -4, -1, 0, 1, 4, 8]
        for channel in 0..<4 {
            for s in 0..<6 {
                var total: Float = 0
                for j in slices[s]..<slices[s + 1] { total += value(i + j, channel) }
                result[7 * channel + s] = total / Float(slices[s + 1] - slices[s])
            }
            result[7 * channel + 6] = value(i, channel) - value(i - 1, channel)
        }
        for channel in 5...7 {
            for j in -4..<8 { result[23 + channel] += value(i + j, channel) / 12 }
        }
        result[31] = Float(bpm ?? 0) / 200
        return result
    }
}

public enum MomentDirection: String, Sendable, CaseIterable {
    case similar, driving, quieter, contrast, build, guitars, instrumental, vocals, keys

    public var title: String {
        switch self {
        case .similar: "Same shape"
        case .driving: "More drive"
        case .quieter: "Softer"
        case .contrast: "After a break"
        case .build: "Longer build"
        case .guitars: "More guitar"
        case .instrumental: "Less voice"
        case .vocals: "More voice"
        case .keys: "More keys"
        }
    }

    func cost(_ v: SIMD32<Float>, comparedTo source: SIMD32<Float>, classified: Bool) -> Float? {
        let following = (v[4] + v[5]) / 2
        let energy = (following + v[26] + v[19]) / 3
        let original = ((source[4] + source[5]) / 2 + source[26] + source[19]) / 3
        switch self {
        case .similar: return 0
        case .driving:
            guard following > 0.6, energy > min(0.77, original + 0.035) else { return nil }
            return -energy * 1.3
        case .quieter:
            guard energy < max(0.2, original - 0.06) else { return nil }
            return energy * 1.3
        case .contrast:
            guard v[6] > 0.25, v[13] > 0.2 else { return nil }
            return -(v[6] + v[13]) * 1.4
        case .build:
            let lift = v[5] + v[12] + v[19] + v[26] - v[0] - v[7] - v[14] - v[21]
            guard lift > 0.35, v[1] + v[8] + v[15] > v[0] + v[7] + v[14] else { return nil }
            return -lift
        case .guitars, .keys, .vocals:
            let score = v[self == .guitars ? 29 : self == .keys ? 30 : 28]
            guard classified, score >= 0.18 else { return nil }
            return -score * 2.5
        case .instrumental:
            guard classified, v[28] < 0.08 else { return nil }
            return v[28] * 3
        }
    }
}
