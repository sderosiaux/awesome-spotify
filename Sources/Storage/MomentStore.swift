import AVFoundation
import Domain
import Foundation
import GRDB

public struct MomentPoint: Hashable, Sendable, Identifiable {
    public let track: TrackID
    public let milliseconds: Int
    public var seconds: Double { Double(milliseconds) / 1000 }
    public var id: String { "\(track.rawValue)#\(milliseconds)" }
    public var startMS: Int { max(0, milliseconds - 7_000) }
    public var clock: String { String(format: "%d:%02d", milliseconds / 60_000, milliseconds / 1_000 % 60) }

    public init(track: TrackID, milliseconds: Int) {
        self.track = track
        self.milliseconds = max(0, min(milliseconds, Int(Int32.max)))
    }

    public func overlaps(_ other: Self) -> Bool {
        other.track == track && abs(other.milliseconds - milliseconds) <= 2000
    }
}

public struct MomentMark: Sendable, Identifiable, Equatable {
    public let point: MomentPoint
    public let loved: Bool
    public let direction: MomentDirection
    public let note: String
    public var id: String { point.id }
}

extension MomentProfile {
    /// A user can associate their own copy with a particular edition. The caller
    /// identifies the version when the file has no embedded recording code.
    public static func analyze(_ file: URL, durationMS: Int, isrc: String?) async throws -> MomentProfile {
        guard file.isFileURL, let reader = try? AVAudioFile(forReading: file) else { throw MomentError.unreadable }
        let duration = Double(reader.length) / reader.processingFormat.sampleRate
        guard abs(duration * 1_000 - Double(durationMS)) <= 1_500 else { throw MomentError.mismatched }
        if let isrc, let metadata = try? await AVURLAsset(url: file).load(.metadata),
            let tag = AVMetadataItem.metadataItems(
                from: metadata,
                filteredByIdentifier: .id3MetadataInternationalStandardRecordingCode
            ).first,
            let raw = try? await tag.load(.stringValue), let code = RecordingCode.normalized(raw), code != isrc
        {
            throw MomentError.mismatched
        }
        try Task.checkCancellation()
        return try await MomentAnalysis.measure(file, instruments: true)
    }
}

private struct Landmark: Sendable {
    let seconds: Float
    let descriptor: SIMD32<Float>
}

private struct IndexedSound: Sendable {
    let classified: Bool
    let points: [Landmark]

    init(_ profile: MomentProfile) {
        classified = profile.classified
        points = profile.landmarks.map { Landmark(seconds: Float(profile.time($0)), descriptor: profile.signature($0)) }
    }

    // Padding-free rows, so a cold search reads only the index rather than all timelines.
    var packed: Data {
        var data = Data(capacity: points.count * 33 * MemoryLayout<Float>.size)
        for point in points {
            withUnsafeBytes(of: point.seconds) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: point.descriptor) { data.append(contentsOf: $0) }
        }
        return data
    }

    init(classified: Bool, data: Data) throws {
        self.classified = classified
        let width = 33 * MemoryLayout<Float>.size
        guard data.count.isMultiple(of: width) else { throw LibraryError("Invalid sound index.") }
        points = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: width).map { offset in
                Landmark(
                    seconds: bytes.loadUnaligned(fromByteOffset: offset, as: Float.self),
                    descriptor: bytes.loadUnaligned(fromByteOffset: offset + 4, as: SIMD32<Float>.self))
            }
        }
    }
}

/// The only provider reference here is a track ID chosen by the listener.
/// No file paths, recordings, listening activity or provider metadata are retained.
public actor MomentStore {
    private let db: DatabaseQueue
    private static let revision = 1
    private var index: [TrackID: IndexedSound]?

    public init(at url: URL? = nil, owner: String = "") throws {
        var config = Configuration()
        config.prepareDatabase { try $0.execute(sql: "PRAGMA secure_delete = ON") }
        if let url {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            db = try DatabaseQueue(path: url.path, configuration: config)
        } else {
            db = try DatabaseQueue(configuration: config)
        }
        try db.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE IF NOT EXISTS account (id TEXT PRIMARY KEY);
                    CREATE TABLE IF NOT EXISTS sound (
                        track TEXT PRIMARY KEY, revision INTEGER NOT NULL, profile BLOB NOT NULL,
                        classified INTEGER NOT NULL, landmarks BLOB NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS cue (
                        track TEXT NOT NULL, ms INTEGER NOT NULL, love INTEGER NOT NULL,
                        direction TEXT NOT NULL, note TEXT NOT NULL, PRIMARY KEY(track, ms)
                    );
                    """)
            if try String.fetchOne(db, sql: "SELECT id FROM account") != owner {
                try db.execute(sql: "DELETE FROM account; DELETE FROM cue; DELETE FROM sound")
                try db.execute(sql: "INSERT INTO account VALUES(?)", arguments: [owner])
            }
        }
    }

    public func setProfile(_ profile: MomentProfile?, for track: TrackID) throws {
        try Task.checkCancellation()
        guard let profile else {
            try db.write { db in try db.execute(sql: "DELETE FROM sound WHERE track=?", arguments: [track.rawValue]) }
            index?[track] = nil
            return
        }
        let data = try JSONEncoder().encode(profile)
        let sound = IndexedSound(profile)
        let packed = sound.packed
        try db.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO sound VALUES(?,?,?,?,?)",
                arguments: [track.rawValue, Self.revision, data, profile.classified, packed])
        }
        if index != nil { index?[track] = sound }
    }

    public func profile(for track: TrackID) throws -> MomentProfile? {
        try db.read { db in
            guard
                let data = try Data.fetchOne(
                    db, sql: "SELECT profile FROM sound WHERE track=? AND revision=?",
                    arguments: [track.rawValue, Self.revision])
            else { return nil }
            let profile = try JSONDecoder().decode(MomentProfile.self, from: data)
            guard profile.count >= 17, profile.step > 0 else { throw LibraryError("Re-analyze this recording.") }
            return profile
        }
    }

    public func marks() throws -> [MomentMark] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM cue ORDER BY rowid DESC").compactMap { row in
                guard let id = TrackID(row["track"]), let direction = MomentDirection(rawValue: row["direction"]) else {
                    return nil
                }
                return MomentMark(
                    point: MomentPoint(track: id, milliseconds: row["ms"]),
                    loved: row["love"], direction: direction, note: row["note"])
            }
        }
    }

    public func mark(_ point: MomentPoint, loved: Bool?, direction: MomentDirection = .similar, note: String = "")
        throws
    {
        try Task.checkCancellation()
        try db.write { db in
            // Match the one mark displayed by the editor, even between two adjacent cues.
            let ms = try Int.fetchOne(
                db, sql: "SELECT ms FROM cue WHERE track=? AND abs(ms - ?) <= 2000 ORDER BY rowid DESC LIMIT 1",
                arguments: [point.track.rawValue, point.milliseconds]) ?? point.milliseconds
            try db.execute(sql: "DELETE FROM cue WHERE track=? AND ms=?", arguments: [point.track.rawValue, ms])
            if let loved {
                try db.execute(
                    sql: "INSERT INTO cue VALUES(?,?,?,?,?)",
                    arguments: [
                        point.track.rawValue, ms, loved, direction.rawValue,
                        String(note.cleanedName.prefix(300)),
                    ])
            }
        }
    }

    public func erase() throws {
        try db.write { db in try db.execute(sql: "DELETE FROM cue; DELETE FROM sound") }
        index = nil
    }

    private func loadIndex() throws {
        if index != nil { return }
        var result: [TrackID: IndexedSound] = [:]
        try db.read { db in
            let rows = try Row.fetchCursor(
                db, sql: "SELECT track,classified,landmarks FROM sound WHERE revision=?",
                arguments: [Self.revision])
            while let row = try rows.next() {
                try Task.checkCancellation()
                if let id = TrackID(row["track"]) {
                    result[id] = try IndexedSound(classified: row["classified"], data: row["landmarks"])
                }
            }
        }
        index = result
    }

    public func matches(
        from point: MomentPoint, direction: MomentDirection, excluding skip: Set<TrackID> = [],
        limit: Int = 6
    ) throws -> [MomentPoint] {
        guard limit > 0, let source = try profile(for: point.track) else { return [] }
        try loadIndex()
        let t = source.nearbyChange(point.seconds)
        let anchor = source.signature(source.beat(t))
        let feedback = try marks()
        let votes = Dictionary(grouping: feedback, by: { $0.point.track })
        var preference = SIMD32<Float>.zero
        var strength: Float = 0
        // Ignore votes and candidates outside the same acoustic neighborhood.
        let radiusSquared: Float = 3
        for vote in feedback.prefix(50) {
            guard let song = index?[vote.point.track],
                let nearest = song.points.min(by: {
                    abs(Double($0.seconds) - vote.point.seconds) < abs(Double($1.seconds) - vote.point.seconds)
                }), abs(Double(nearest.seconds) - vote.point.seconds) < 4
            else { continue }
            let d = nearest.descriptor - anchor
            let affinity = max(0, 1 - (d * d).sum() / radiusSquared)
            preference += d * (vote.loved ? affinity : -affinity)
            strength += affinity
        }
        let target = anchor + preference * (0.25 / max(1, strength))
        var best: [(Float, MomentPoint)] = []
        for (id, item) in index ?? [:] where id != point.track && !skip.contains(id) {
            try Task.checkCancellation()
            var closest: (score: Float, time: Float)?
            let excluded = votes[id]?.filter { !$0.loved } ?? []
            for landmark in item.points {
                let v = landmark.descriptor
                guard let change = direction.cost(v, comparedTo: anchor, classified: item.classified) else { continue }
                var diff = v - target
                if !(item.classified && source.classified) {
                    diff[28] = 0
                    diff[29] = 0
                    diff[30] = 0
                }
                if v[31] == 0 || anchor[31] == 0 { diff[31] = 0 }
                let distance = (diff * diff).sum()
                guard distance < radiusSquared else { continue }
                let score = distance + change
                guard score < (closest?.score ?? .infinity),
                    !excluded.contains(where: { abs($0.point.seconds - Double(landmark.seconds)) < 8 })
                else { continue }
                closest = (score, landmark.seconds)
            }
            if let closest, best.count < limit || closest.score <= (best.last?.0 ?? .infinity) {
                best.append((closest.score, MomentPoint(track: id, milliseconds: Int((closest.time * 1000).rounded()))))
                best.sort { $0.0 == $1.0 ? $0.1.id < $1.1.id : $0.0 < $1.0 }
                if best.count > limit { best.removeLast() }
            }
        }
        return best.map(\.1)
    }
}
