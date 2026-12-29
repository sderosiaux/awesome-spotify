import Foundation

/// This pinned revision is sorted by descending popularity, with gaps in the 0…100 scale.
/// Use the actual score at each transition. ID sort runs need not coincide with these boundaries.
struct PopularityIndex: Sendable {
    static let filename = "popularity-v1.bin"
    struct Band: Codable, Sendable {
        let start: Int
        let score: Int
    }
    struct Directory: Codable, Sendable {
        let revision: String
        let trackHash: String
        let rows: Int
        let bands: [Band]
        let styles: [String: Range<Int>]
    }
    private let directory: Directory
    private let data: Data

    /// One posting per distinct artist genre and recording. Ordinals allow deduplication when
    /// a family such as trance matches both "trance" and "progressive trance" on the same row.
    static func posting(row: Int, seconds: Int, year: Int) -> UInt64 {
        let time = (1...0xfffff).contains(seconds) ? UInt64(seconds) : 0
        let date = (1...4095).contains(year) ? UInt64(year) : 0
        return (UInt64(row) << 32) | (date << 20) | time
    }

    static func finish(_ directory: Directory, writing file: FileHandle) throws {
        let json = try JSONEncoder().encode(directory)
        try file.write(contentsOf: json)
        var size = UInt64(json.count).littleEndian
        try withUnsafeBytes(of: &size) { try file.write(contentsOf: Data($0)) }
        try file.synchronize()
    }

    init(at url: URL, rows: Int, trackHash: String) throws {
        let error = CocoaError(.fileReadCorruptFile)
        let bytes = try Data(contentsOf: url, options: .alwaysMapped)
        guard bytes.count > 8 else { throw error }
        let length = bytes.withUnsafeBytes {
            UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: bytes.count - 8, as: UInt64.self))
        }
        guard length <= 4_000_000, length <= bytes.count - 8 else { throw error }
        let end = bytes.count - 8 - Int(length)
        let d = try JSONDecoder().decode(Directory.self, from: bytes[end..<(bytes.count - 8)])
        guard end % 8 == 0, d.rows == rows, d.revision == SoundArchive.revision, d.trackHash == trackHash,
            d.bands.first?.start == 0, !d.styles.isEmpty,
            d.bands.allSatisfy({ (0..<rows).contains($0.start) && (0...100).contains($0.score) }),
            zip(d.bands, d.bands.dropFirst()).allSatisfy({ $0.start < $1.start && $0.score > $1.score })
        else { throw error }
        var offset = 0
        for range in d.styles.values.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard !range.isEmpty, range.lowerBound == offset, range.upperBound <= end / 8 else { throw error }
            offset = range.upperBound
        }
        guard offset == end / 8 else { throw error }
        directory = d
        data = bytes
    }

    func score(at row: Int) -> Int? {
        guard (0..<directory.rows).contains(row) else { return nil }
        var lower = 0, upper = directory.bands.count
        while lower + 1 < upper {
            let mid = (lower + upper) / 2
            if directory.bands[mid].start <= row { lower = mid } else { upper = mid }
        }
        return directory.bands[lower].score
    }

    func distribution(
        genre: String, seconds: ClosedRange<Int>?, years: ClosedRange<Int>?
    ) throws -> PopularityDistribution? {
        let term = genre.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !term.isEmpty else { return nil }
        let styles = directory.styles.filter { " \($0.key) ".contains(" \(term) ") }
        guard !styles.isEmpty else { return nil }
        var counts = [Int](repeating: 0, count: 101)
        var seen = [UInt64](repeating: 0, count: (directory.rows + 63) / 64)
        try data.withUnsafeBytes { raw in
            let records = raw.bindMemory(to: UInt64.self)
            for range in styles.values {
                var band = 0
                for i in range {
                    if i & 0x3fff == 0 { try Task.checkCancellation() }
                    let record = UInt64(littleEndian: records[i])
                    let row = Int(record >> 32)
                    guard row < directory.rows else { throw CocoaError(.fileReadCorruptFile) }
                    if let seconds, !seconds.contains(Int(record & 0xfffff)) { continue }
                    if let years, !years.contains(Int((record >> 20) & 0xfff)) { continue }
                    let mask = UInt64(1) << (row & 63)
                    guard seen[row >> 6] & mask == 0 else { continue }
                    seen[row >> 6] |= mask
                    while band + 1 < directory.bands.count, directory.bands[band + 1].start <= row { band += 1 }
                    counts[directory.bands[band].score] += 1
                }
            }
        }
        return PopularityDistribution(genre: genre, counts: counts)
    }
}

struct PopularityDistribution: Sendable {
    let genre: String
    let count: Int
    private let percentiles: [Double]

    init?(genre: String, counts: [Int]) {
        let total = counts.reduce(0, +)
        guard total > 0 else { return nil }
        self.genre = genre
        count = total
        var below = 0
        percentiles = counts.map { tied in
            defer { below += tied }
            return (Double(below) + 0.5 * Double(tied)) / Double(total)
        }
    }

    func percentile(_ score: Int) -> Double { percentiles[score] }
}
