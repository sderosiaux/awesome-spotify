import Domain
import Foundation
import GRDB

/// These descriptors come exclusively from the independent, offline catalog.
struct SoundRecord: Sendable {
    var track: TrackInfo
    let tempo: Int
    let energy: Int?
    let styles: [String]
    var vector: [Float] = []
    var popularity: Int?
    var summary: String {
        [
            tempo > 0 ? "\(tempo) BPM" : nil,
            energy.map { "Energy \((Double($0) / 10).rounded().formatted())/100" },
        ]
        .compactMap { $0 }.joined(separator: " · ")
    }
}

public struct SoundNeighbors: Sendable {
    let seed: SoundRecord
    let candidates: [SoundRecord]

    public var style: String? { seed.styles.first }
    public var subtitle: String { seed.summary }
    public var tracks: [TrackInfo] { candidates.map(\.track) }

    public func confirmed(
        by client: SpotifyClient, duration: DurationFilter, filters: TrackFilters, avoid: Set<String>,
        skip: Set<TrackID>, includePaths: Bool, preferNewTo seenTracks: Set<TrackID> = []
    ) async throws -> SoundNeighbors? {
        let leads = includePaths ? paths().compactMap { $0.tracks.first } : []
        let fresh = candidates.filter { !seenTracks.contains($0.track.id) }
        let requested = leads + (fresh.isEmpty ? candidates : fresh).prefix(36).map(\.track)
        let verified = try await client.confirm(requested)
        var seen = RecordingSet()
        _ = seen.insert(seed.track)
        let fields = filters.normalized
        let available = candidates.compactMap { candidate -> SoundRecord? in
            guard let track = verified[candidate.track.id], !skip.contains(track.id),
                duration.matches(track.durationMS), fields.includes(track),
                avoid.isDisjoint(with: MusicRoute.artists(track)), seen.insert(track)
            else { return nil }
            var match = candidate
            match.track = track
            return match
        }
        return available.isEmpty ? nil : SoundNeighbors(seed: seed, candidates: available)
    }

    public func paths() -> [DirectionMix] {
        var groups: [DirectionMix] = []
        var used: Set<TrackID> = []
        func branch(_ name: String, matching: (SoundRecord) -> Bool) {
            guard groups.count < 4 else { return }
            let eligible = candidates.filter { !used.contains($0.track.id) && matching($0) }
            guard let lead = eligible.first else { return }
            used.insert(lead.track.id)
            let items = eligible.prefix(25)
            groups.append(
                DirectionMix(
                    title: name, detail: "Embeat", genre: nil, tracks: items.map(\.track), source: .sound,
                    measurements: Dictionary(uniqueKeysWithValues: items.map { ($0.track.id, $0.summary) })))
        }
        if !seed.styles.isEmpty {
            let family = Set(seed.styles)
            let artist = (seed.track.primaryArtist ?? seed.track.artist).nameKey
            branch("Same scene") {
                !family.isDisjoint(with: $0.styles)
                    && ($0.track.primaryArtist ?? $0.track.artist).nameKey != artist
            }
        }
        branch("Close in sound") { _ in true }
        if let energy = seed.energy {
            branch("Softer") { t in t.energy.map { $0 <= energy - 40 } ?? false }
            branch("More energy") { t in t.energy.map { $0 >= energy + 40 } ?? false }
        }
        if let ms = seed.track.durationMS {
            branch("Go longer") { ($0.track.durationMS ?? 0) >= ms + 60_000 }
        }
        if seed.tempo > 0 {
            branch("Same pulse") { $0.tempo > 0 && abs($0.tempo - seed.tempo) <= 2 }
            branch("Faster") { $0.tempo >= seed.tempo + 4 }
            branch("Slower") { $0.tempo > 0 && $0.tempo <= seed.tempo - 4 }
        }

        return groups
    }
}

struct LocalCatalog {
    let sound: SoundIndex
    let database: DatabaseQueue
    let popularity: PopularityIndex?

    init(_ root: URL) throws {
        let sound = try SoundIndex(root: root)
        let catalog = root.appending(path: SoundArchive.indexFolder + "/catalog.sqlite")
        var config = Configuration()
        config.readonly = true
        let db = try DatabaseQueue(path: catalog.path, configuration: config)
        try db.read { db in
            guard let r = try Row.fetchOne(db, sql: "SELECT sha256, rows FROM provenance"),
                r["sha256"] as String? == sound.archive.track_ids.sha256,
                r["rows"] as Int? == sound.archive.rows,
                try Int.fetchOne(db, sql: "SELECT max(ordinal) FROM recording") == sound.archive.rows - 1
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        self.sound = sound
        database = db
        popularity = try? PopularityIndex(
            at: root.appending(path: SoundArchive.indexFolder + "/" + PopularityIndex.filename),
            rows: sound.archive.rows, trackHash: sound.archive.track_ids.sha256)
    }

    func resolve(_ track: TrackInfo) throws -> Int? {
        if let row = sound.row(for: track.id.rawValue) { return row }
        guard let code = track.isrc else { return nil }
        return try database.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT ordinal, seconds FROM recording WHERE isrc=?", arguments: [code])
            let options = rows.map { (ordinal: $0["ordinal"] as Int, seconds: $0["seconds"] as Int?) }
            return Self.recording(options, duration: track.durationMS)
        }
    }

    static func recording(_ options: [(ordinal: Int, seconds: Int?)], duration: Int?) -> Int? {
        if options.count == 1 { return options.first?.ordinal }
        guard let duration, duration > 0 else { return nil }
        let matches = options.filter { option in
            guard let seconds = option.seconds, (1...1_000_000).contains(seconds) else { return false }
            return abs(seconds * 1000 - duration) <= 2000
        }
        return matches.count == 1 ? matches.first?.ordinal : nil
    }

    func metadata(_ ordinals: [Int]) throws -> [SoundRecord] {
        guard !ordinals.isEmpty else { return [] }
        return try database.read { db in
            let marks = Array(repeating: "?", count: ordinals.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db, sql: "SELECT * FROM recording WHERE ordinal IN (\(marks))",
                arguments: StatementArguments(ordinals))
            var result = [Int: SoundRecord]()
            for row in rows {
                try Task.checkCancellation()
                guard let i: Int = row["ordinal"], let raw = sound.id(at: i), let id = TrackID(raw),
                    !id.isDemo,
                    let title: String = row["title"], let artist: String = row["artist"]
                else { continue }
                let albumID: String? = row["albumID"]
                let artistID: String? = row["artistID"]
                let credits = [
                    ArtistCredit(id: artistID.flatMap { validCatalogID($0) ? $0 : nil }, name: artist)
                ]
                let duration: Int? = row["seconds"]
                let explicit: Int? = row["explicit"]
                let track = TrackInfo(
                    id: id, title: title, artist: artist, album: row["album"], releaseYear: row["year"],
                    durationMS: duration.flatMap { (1...1_000_000).contains($0) ? $0 * 1000 : nil },
                    explicit: explicit.map { $0 != 0 }, credits: credits, isrc: row["isrc"],
                    albumID: albumID.flatMap { validCatalogID($0) ? $0 : nil })
                let styles: String? = row["styles"]
                result[i] = SoundRecord(
                    track: track, tempo: row["bpm"] ?? 0, energy: row["energy"],
                    styles: (styles ?? "").split(separator: ",").map { String($0).cleanedName }.filter {
                        !$0.isEmpty
                    }, vector: sound.vector(at: i), popularity: popularity?.score(at: i))
            }
            return ordinals.compactMap { result[$0] }
        }
    }
}

actor SoundEngine {
    private var catalog: LocalCatalog?
    private struct Request: Equatable {
        let row: Int
        let seconds: ClosedRange<Int>?
        let years: ClosedRange<Int>?
    }
    // No votes, availability, user IDs or playback state are cached. Apply those anew on each visit.
    private var recent: [(Request, [SoundRecord])] = []
    private struct Population: Equatable {
        let genre: String
        let duration: DurationFilter
        let years: ClosedRange<Int>?
    }
    private var references: [(Population, PopularityDistribution?)] = []
    var hasPopularity: Bool { catalog?.popularity != nil }

    func unload() {
        catalog = nil
        recent.removeAll()
        references.removeAll()
    }

    func load(_ root: URL) throws {
        catalog = try LocalCatalog(root)
        recent.removeAll()
        references.removeAll()
    }

    func reference(genre: String?, duration: DurationFilter, filters: TrackFilters) throws -> PopularityDistribution? {
        guard let index = catalog?.popularity, let genre, !genre.isEmpty else { return nil }
        let key = Population(genre: genre, duration: duration, years: filters.years)
        if let cached = references.first(where: { $0.0 == key }) { return cached.1 }
        let seconds = duration.milliseconds.map { $0.lowerBound / 1000...$0.upperBound / 1000 }
        let result = try index.distribution(genre: genre, seconds: seconds, years: key.years)
        try Task.checkCancellation()
        references.append((key, result))
        if references.count > 12 { references.removeFirst() }
        return result
    }

    func ratings(
        _ tracks: [TrackID: TrackInfo?], genre: String?, duration: DurationFilter, filters: TrackFilters,
        sourceScores: [TrackID: Int] = [:]
    ) throws -> [TrackID: TrackPopularity] {
        guard let catalog, let index = catalog.popularity else { return [:] }
        let distribution = try reference(genre: genre, duration: duration, filters: filters)
        var ratings = [TrackID: TrackPopularity]()
        var checks: [Int: [(TrackID, String, Int)]] = [:]
        for (id, info) in tracks {
            try Task.checkCancellation()
            if let score = sourceScores[id], (0...100).contains(score) {
                ratings[id] = TrackPopularity(score: score, reference: distribution)
                continue
            }
            let row: Int?
            if let info { row = try catalog.resolve(info) } else { row = catalog.sound.row(for: id.rawValue) }
            guard let row, let score = index.score(at: row) else { continue }
            if let code = info?.isrc {
                checks[row, default: []].append((id, code, score))
            } else {
                ratings[id] = TrackPopularity(score: score, reference: distribution)
            }
        }
        let keys = Array(checks.keys)
        for start in stride(from: 0, to: keys.count, by: 500) {
            try Task.checkCancellation()
            let batch = keys[start..<min(start + 500, keys.count)]
            let marks = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let records = try catalog.database.read { db in
                try Row.fetchAll(db, sql: "SELECT ordinal, isrc FROM recording WHERE ordinal IN (\(marks))",
                    arguments: StatementArguments(batch))
            }
            for record in records {
                let row: Int = record["ordinal"]
                let code: String? = record["isrc"]
                for (id, expected, score) in checks[row] ?? [] where code == nil || code == expected {
                    ratings[id] = TrackPopularity(score: score, reference: distribution)
                }
            }
        }
        return ratings
    }

    /// Direct Spotify hits can be voted on too. Resolve their descriptors in one read,
    /// without running a neighborhood search for every cover.
    func vectors(for tracks: [TrackInfo]) throws -> [TrackID: [Float]] {
        guard let catalog else { return [:] }
        var rows: [Int: [TrackInfo]] = [:]
        for track in tracks {
            try Task.checkCancellation()
            if let row = try catalog.resolve(track) { rows[row, default: []].append(track) }
        }
        var result: [TrackID: [Float]] = [:]
        for record in try catalog.metadata(Array(rows.keys)) {
            guard let row = catalog.sound.row(for: record.track.id.rawValue), let matches = rows[row] else { continue }
            for match in matches where match.agrees(with: record.track) { result[match.id] = record.vector }
        }
        return result
    }

    func find(
        _ anchor: TrackInfo, duration: DurationFilter, filters: TrackFilters,
        avoid: Set<String>, skip: Set<TrackID>
    ) throws -> SoundNeighbors? {
        try Task.checkCancellation()
        guard let catalog, let row = try catalog.resolve(anchor) else { return nil }
        let fields = filters.normalized
        let yearRange = fields.years
        guard fields.year.isEmpty || yearRange != nil else { return nil }
        let seconds = duration.milliseconds.map { $0.lowerBound / 1000...$0.upperBound / 1000 }
        let request = Request(row: row, seconds: seconds, years: yearRange)
        let items: [SoundRecord]
        if let cached = recent.first(where: { $0.0 == request }) {
            items = cached.1
        } else {
            let hits = try catalog.sound.nearest(to: row, seconds: seconds, years: yearRange)
            try Task.checkCancellation()
            items = try catalog.metadata([row] + hits.map(\.row))
            guard items.first?.track.id.rawValue == catalog.sound.id(at: row) else { return nil }
            recent.append((request, items))
            if recent.count > 8 { recent.removeFirst() }
        }
        guard let seed = items.first else { return nil }
        if let expected = anchor.isrc, let actual = seed.track.isrc, actual != expected { return nil }
        var seen = RecordingSet()
        _ = seen.insert(seed.track)
        _ = seen.insert(anchor)
        let selected = items.dropFirst().filter { item in
            let t = item.track
            return !t.title.isEmpty && !t.artist.isEmpty && !skip.contains(t.id)
                && duration.matches(t.durationMS) && avoid.isDisjoint(with: MusicRoute.artists(t))
                && fields.includes(t) && seen.insert(t)
        }
        guard !selected.isEmpty else { return nil }
        return SoundNeighbors(seed: seed, candidates: selected)
    }
}

/// A reissue can have a different Spotify ID. Never merge tracks just because both lack a code.
struct RecordingSet {
    private var ids = Set<TrackID>()
    private var codes = Set<String>()
    private var titles = Set<String>()

    mutating func insert(_ track: TrackInfo) -> Bool {
        let id = ids.insert(track.id).inserted
        let code = track.isrc.map { codes.insert($0).inserted } ?? true
        let title = track.title.isEmpty || track.artist.isEmpty || titles.insert(track.recordingKey).inserted
        return id && code && title
    }
}

extension TrackFilters {
    func includes(_ track: TrackInfo) -> Bool {
        if !year.isEmpty {
            let range = year.split(separator: "-").compactMap { Int($0) }
            guard let lower = range.first, let upper = range.last, let y = track.releaseYear,
                y >= lower, y <= upper else { return false }
        }
        return (artist.isEmpty || track.artist.nameKey.contains(artist.nameKey))
            && (title.isEmpty || track.title.nameKey.contains(title.nameKey))
            && (album.isEmpty || track.album?.nameKey.contains(album.nameKey) == true)
            && (isrc.isEmpty || track.isrc == isrc)
    }
}
