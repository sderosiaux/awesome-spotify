import Accelerate
import Domain
import Foundation

/// A published prefix is immutable while background work fills the rest of the shelf.
public struct DiscoveryBatch: Sendable {
    public internal(set) var tracks: [TrackInfo] = []
    public internal(set) var reasons: [TrackID: String] = [:]
    public internal(set) var origins: [TrackID: String] = [:]
    public internal(set) var soundMatches = 0
    public internal(set) var round = 1
    var vectors: [TrackID: [Float]] = [:]
    public internal(set) var sourceScores: [TrackID: Int] = [:]
    var remaining: [TrackInfo] = []
    var nextOffset: Int?
    var examined = 0
    var skipped = 0

    /// Only an explicit vote changes the published order. Keep the user's selection in place.
    /// No new inference or network requests. Removing a vote restores the original order.
    public func order(votes: [TrackID: Reaction], keeping focus: TrackID?) -> [TrackID] {
        let ids = (tracks + remaining).map(\.id)
        let examples = ids.compactMap { id -> (vector: [Float], weight: Float)? in
            guard let vector = vectors[id], let vote = votes[id], vote != .later else { return nil }
            return (vector, vote == .love ? 1 : -1)
        }
        guard !examples.isEmpty else { return ids }
        let positions = ids.indices.filter { ids[$0] != focus && votes[ids[$0]] == nil && vectors[ids[$0]] != nil }
        let ranked = positions.map { index in
            let v = vectors[ids[index]]!
            let affinity = examples.reduce(Float.zero) { $0 + $1.weight * cosine(v, $1.vector) }
            return (id: ids[index], affinity: affinity)
        }.sorted { $0.affinity > $1.affinity }
        var order = ids
        for (index, item) in zip(positions, ranked) { order[index] = item.id }
        return order
    }
}

private func cosine(_ x: [Float], _ y: [Float]) -> Float {
    guard x.count == 64, y.count == x.count else { return 0 }
    var value: Float = 0
    vDSP_dotpr(x, 1, y, 1, &value, 64)
    return value
}

enum DiscoveryProblem: Sendable {
    case sparse, repetitive, scattered

    var instruction: String {
        switch self {
        case .sparse: "Too few matches. Try a broader established style and a well-known reference artist."
        case .repetitive: "Too little variety. Try a neighboring scene with a different characteristic artist."
        case .scattered: "The sound references disagree. Pick a more specific subgenre and one representative artist."
        }
    }
}

struct DiscoveryMix {
    struct Choice {
        var track: TrackInfo
        var reason: String
        var genre: String?
        var vector: [Float]?
        var sources = 1
        var isNeighbor = false
        var affinity: Float = 0
        var popularity: Int?
    }

    var batch = DiscoveryBatch()
    private(set) var references: [SoundRecord] = []
    private var direct: [Choice] = []
    private var discoveries: [Choice] = []
    private var neighborhoods: [[SoundRecord]] = []
    private var checked = Set<TrackID>()
    private var published = RecordingSet()
    private var referenceIDs = RecordingSet()
    private var artists = Set<String>()
    private var hasOverlap = false
    private let genres: [String]
    private let rules: PickRules
    private let popularityOrder: PopularityOrder
    private let reference: PopularityDistribution?

    init(
        genres: [String], rules: PickRules, anchor: TrackInfo?,
        order: PopularityOrder = .relevance, reference: PopularityDistribution? = nil
    ) {
        self.genres = genres.filter { !$0.isEmpty }.map(\.nameKey)
        self.rules = rules
        popularityOrder = order
        self.reference = reference
        if let anchor { _ = published.insert(anchor) }
    }

    mutating func add(_ items: [TrackInfo], from lane: MusicRoute.Lane) {
        for track in items {
            if let i = discoveries.firstIndex(where: { $0.track.id == track.id }) {
                discoveries[i].reason = "Found by search and sound"
                discoveries[i].sources += 1
                continue
            }
            if let i = direct.firstIndex(where: { $0.track.id == track.id }) {
                direct[i].sources += 1
            } else {
                direct.append(Choice(track: track, reason: lane.reason, genre: lane.genre))
            }
        }
    }

    mutating func add(_ neighbors: SoundNeighbors, for track: TrackInfo) {
        let seed = neighbors.seed
        batch.vectors[track.id] = seed.vector
        guard referenceIDs.insert(seed.track) else { return }
        references.append(seed)
        neighborhoods.append(neighbors.candidates)
        let nearby = Set(neighbors.candidates.map(\.track.id))
        for i in direct.indices where nearby.contains(direct[i].track.id) {
            direct[i].sources += 1
            direct[i].reason = "Found by search and sound"
        }
        for i in discoveries.indices where nearby.contains(discoveries[i].track.id) {
            hasOverlap = true
            discoveries[i].sources += 1
            discoveries[i].reason = "Close in sound to \(discoveries[i].sources) references"
        }
    }

    /// Cross-score the union, even if a candidate narrowly missed another seed's nearest 96.
    /// Recompute after a second pass so its references also affect previously verified candidates.
    private func rankedBySound(_ choices: [Choice]) -> [Choice] {
        choices.map { candidate in
            var choice = candidate
            if let vector = choice.vector, !references.isEmpty {
                choice.affinity = references.reduce(Float.zero) { $0 + cosine(vector, $1.vector) } / Float(references.count)
                // Within one scene and agreement tier, popularity may break a near tie.
                // No penalty for a missing score or a track in the lower half of its scene.
                if popularityOrder == .relevance, let score = choice.popularity, let reference {
                    choice.affinity += Float(max(0, reference.percentile(score) - 0.5)) * 0.004
                }
            }
            return choice
        }.sorted { a, b in
            if (a.genre != nil) != (b.genre != nil) { return a.genre != nil }
            if popularityOrder != .relevance, a.popularity != b.popularity {
                guard let left = a.popularity else { return false }
                guard let right = b.popularity else { return true }
                return popularityOrder == .popular ? left > right : left < right
            }
            if a.sources != b.sources { return a.sources > b.sources }
            return a.affinity > b.affinity
        }
    }

    mutating func shortlist(limit: Int) -> [Choice] {
        var pool: [TrackID: Choice] = [:]
        var order: [TrackID] = []
        let excluded = checked.union(direct.map(\.track.id)).union(references.map(\.track.id))
        for (reference, candidates) in zip(references, neighborhoods) {
            var seen = RecordingSet()
            for item in candidates {
                let id = item.track.id
                guard !excluded.contains(id), seen.insert(item.track) else { continue }
                if pool[id] != nil {
                    pool[id]?.sources += 1
                    hasOverlap = true
                    continue
                }
                let shared = item.styles.first { style in
                    genres.contains { style.nameKey.contains($0) } || reference.styles.contains(style)
                }
                order.append(id)
                pool[id] = Choice(
                    track: item.track, reason: "Close in sound to \(reference.track.title)", genre: shared,
                    vector: item.vector, isNeighbor: true, popularity: item.popularity)
            }
        }
        let candidates = order.compactMap { id -> Choice? in
            guard var choice = pool[id] else { return nil }
            if choice.sources > 1 { choice.reason = "Close in sound to \(choice.sources) references" }
            return choice
        }
        let choices = Array(varied(rankedBySound(candidates)).prefix(limit))
        checked.formUnion(choices.map(\.track.id))
        return choices
    }

    mutating func accept(_ choices: [Choice], verified: [TrackID: TrackInfo], accepts: (TrackInfo) -> Bool) {
        for var choice in choices {
            guard let live = verified[choice.track.id], accepts(live) else { continue }
            choice.track = live
            discoveries.append(choice)
        }
    }

    var problem: DiscoveryProblem? {
        var seen = RecordingSet()
        let candidates = (direct + discoveries).filter { seen.insert($0.track) }
        if candidates.count < TrackSearchResults.batchSize || references.count < 2 { return .sparse }
        if Set(candidates.prefix(10).map { artist($0.track) }).count < 4 { return .repetitive }
        if !hasOverlap, references.count > 1 {
            let pairs = references.indices.flatMap { i in
                references[..<i].map { cosine(references[i].vector, $0.vector) }
            }
            let neighbors = zip(references, neighborhoods).compactMap { reference, candidates in
                candidates.last.map { cosine(reference.vector, $0.vector) }
            }
            if let nearestPair = pairs.max(), let radius = neighbors.min(), nearestPair < radius { return .scattered }
        }
        return nil
    }

    /// Reactions break ties within each pool. Avoid a run of the same artist and keep an
    /// occasional opening for a different search interpretation, even with strong consensus.
    mutating func publish(upTo limit: Int) {
        var catalog = varied(direct.sorted { $0.sources > $1.sources }).makeIterator()
        var sound = varied(rankedBySound(discoveries)).makeIterator()
        while batch.tracks.count < limit {
            let index = batch.tracks.count
            let preferCatalog = discoveries.isEmpty || index < 3 || index % 3 == 1
            guard let item = preferCatalog ? (catalog.next() ?? sound.next()) : (sound.next() ?? catalog.next())
            else { break }
            let track = item.track
            guard published.insert(track) else { continue }
            batch.tracks.append(track)
            batch.reasons[track.id] = item.reason
            batch.origins[track.id] = item.genre
            if let vector = item.vector { batch.vectors[track.id] = vector }
            batch.sourceScores[track.id] = item.popularity
            if item.isNeighbor { batch.soundMatches += 1 }
            artists.insert(artist(track))
        }
    }

    /// Keep displaced search hits ahead of the next Spotify page without moving the cursor backwards.
    mutating func keepRemainingHits() {
        for item in direct where published.insert(item.track) {
            batch.remaining.append(item.track)
            batch.reasons[item.track.id] = item.reason
            batch.origins[item.track.id] = item.genre
        }
    }

    private func artist(_ track: TrackInfo) -> String {
        (track.primaryArtist ?? track.artist).nameKey
    }

    private func varied(_ choices: [Choice]) -> [Choice] {
        let byID = Dictionary(choices.map { ($0.track.id, $0) }, uniquingKeysWith: { a, _ in a })
        let picks = rules.rank(choices.map(\.track), includeDecided: true)
        var seen = artists
        var fresh: [Choice] = []
        var repeated: [Choice] = []
        for pick in picks {
            guard var item = byID[pick.track.id] else { continue }
            if let reason = pick.reason { item.reason = reason }
            if seen.insert(artist(item.track)).inserted { fresh.append(item) } else { repeated.append(item) }
        }
        return fresh + repeated
    }
}
