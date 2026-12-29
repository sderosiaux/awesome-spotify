import Domain
import Foundation

extension SpotifyPage where Item == TrackInfo {
    func verified(_ matches: [TrackID: TrackInfo]) -> SpotifyPage<TrackInfo> {
        let live = items.compactMap { matches[$0.id] }
        return SpotifyPage(items: live, nextOffset: nextOffset, skipped: skipped + items.count - live.count)
    }
}

/// Each pass has a budget of two Spotify searches, three indexed references and one
/// availability check. Only the original, listener-initiated query owns a search cursor.
public struct DiscoverySearch: Sendable {
    private typealias Lane = MusicRoute.Lane
    private let lanes: [Lane]
    private let words: String
    private let anchor: TrackInfo?
    private let duration: DurationFilter
    private let fields: TrackFilters
    private let avoid: Set<String>
    private let skip: Set<TrackID>
    private let refresh: Bool
    private let paged: Bool
    private let canAskAgain: Bool
    private let genre: String?
    private let order: PopularityOrder

    init?(request: TrackSearch, hidden: Set<TrackID>, refresh: Bool) {
        guard request.canExplore, let words = request.modelInput, request.validationIssue == nil,
            let genre = request.readings.first(where: { !$0.genre.isEmpty })?.genre
        else { return nil }
        self.words = words
        self.genre = genre
        order = request.popularityOrder
        anchor = nil
        duration = request.effectiveDuration
        fields = request.filters.normalized
        avoid = []
        skip = hidden
        self.refresh = refresh
        paged = true
        canAskAgain = request.intelligence == .onDevice
        var readings = request.readings
        // Give an established subgenre a chance before literal adjective/genre combinations.
        if let i = readings.indices.dropFirst().last(where: {
            readings[$0].text.isEmpty && !readings[$0].genre.isEmpty && readings[$0].genre != genre
        }) {
            readings.insert(readings.remove(at: i), at: 1)
        }
        let broad = MusicQuery(text: "", genre: genre)
        if !readings.contains(broad) { readings.append(broad) }
        lanes = readings.enumerated().compactMap { index, reading in
            if index > 0, reading.genre.isEmpty { return nil }
            if index > 0, !Self.sharesStyle(reading.genre, with: genre) { return nil }
            return Lane(
                query: request.query(for: reading), reason: "Search · \(reading.label)",
                genre: reading.genre.isEmpty ? nil : reading.genre)
        }
    }

    public init?(
        route: MusicRoute, prompts: [String], anchor: TrackInfo?, keeping genre: String?, duration: DurationFilter,
        filters: TrackFilters, skip: Set<TrackID>, interpreted: Bool, order: PopularityOrder = .relevance
    ) {
        guard !route.lanes.isEmpty else { return nil }
        self.words = prompts.suffix(3).joined(separator: " → ")
        self.lanes = route.lanes
        self.anchor = anchor
        self.genre = genre
        self.order = order
        self.duration = duration
        fields = filters.normalized
        avoid = route.avoid
        self.skip = skip.union(anchor.map { [$0.id] } ?? [])
        refresh = false
        paged = false
        canAskAgain = interpreted
    }

    private static func sharesStyle(_ style: String, with genre: String) -> Bool {
        let terms = Set(genre.nameKey.split(separator: " "))
        return !terms.isDisjoint(with: style.nameKey.split(separator: " "))
    }

    private func alternative(_ query: MusicQuery) -> Lane? {
        var filter = fields
        var style = query.genre
        guard MusicDescription.safe(query.genre), MusicDescription.safe(query.text) else { return nil }
        if style.isEmpty {
            guard filter.artist.isEmpty, !query.text.isEmpty else { return nil }
            filter.artist = query.text
            style = genre ?? ""
        } else if let genre, !Self.sharesStyle(style, with: genre) {
            return nil
        }
        let search = TrackSearch(genre: style, filters: filter)
        guard search.validationIssue == nil else { return nil }
        return Lane(query: search.query, reason: "Related · \(query.label)", genre: style.isEmpty ? nil : style)
    }

    private func accepts(_ track: TrackInfo) -> Bool {
        !skip.contains(track.id) && duration.matches(track.durationMS) && fields.includes(track)
            && avoid.isDisjoint(with: MusicRoute.artists(track))
    }

    private func page(for lane: Lane, offset: Int, client: SpotifyClient) async throws -> SpotifyPage<TrackInfo> {
        guard paged, lane.query == lanes.first?.query else {
            return try await client.fetchTrackPage(lane.query, offset: offset)
        }
        if !refresh, let cached = try await client.cachedPage(lane.query, offset: offset), !cached.items.isEmpty {
            let matches = try await client.confirm(cached.items)
            if !matches.isEmpty { return cached.verified(matches) }
        }
        return try await client.trackPage(lane.query, offset: offset, refresh: true, replaceSearch: refresh && offset == 0)
    }

    public func run(
        client: SpotifyClient, sound: SoundLibrary, interpreter: MusicInterpreter, rules: PickRules,
        progress: @Sendable (DiscoveryBatch) async -> Void
    ) async throws -> DiscoveryBatch {
        let reference = try? await sound.reference(genre: genre, duration: duration, filters: fields)
        var batch = try await run(
            client: client, rules: rules, reference: reference,
            lookup: { seed in
                try await sound.find(from: seed, duration: duration, filters: fields, avoid: avoid, skip: skip)
            },
            reconsider: { problem in
                guard canAskAgain else { return [] }
                return try await interpreter.reconsider(words, problem: problem)
            }, progress: progress)
        let missing = (batch.tracks + batch.remaining).filter { batch.vectors[$0.id] == nil }
        if !missing.isEmpty, let vectors = try? await sound.vectors(for: missing) {
            batch.vectors.merge(vectors) { current, _ in current }
        }
        try Task.checkCancellation()
        return batch
    }

    func run(
        client: SpotifyClient, rules: PickRules, reference: PopularityDistribution? = nil,
        lookup: @Sendable (TrackInfo) async throws -> SoundNeighbors?,
        reconsider: @Sendable (DiscoveryProblem) async throws -> [MusicQuery],
        progress: @Sendable (DiscoveryBatch) async -> Void
    ) async throws -> DiscoveryBatch {
        var mix = DiscoveryMix(
            genres: lanes.compactMap(\.genre), rules: rules, anchor: anchor, order: order, reference: reference)
        var tried = Set<String>()
        var recordings = RecordingSet()
        var artists = Set<String>()
        var pending = lanes
        var nextPage: (Lane, Int)?
        let size = TrackSearchResults.batchSize
        for round in 1...2 {
            try Task.checkCancellation()
            var requests: [(Lane, Int)] = []
            while !pending.isEmpty, requests.count < 2 {
                let lane = pending.removeFirst()
                if lane.query.count <= 250, tried.insert(lane.query.nameKey).inserted { requests.append((lane, 0)) }
            }
            if requests.isEmpty, let nextPage { requests = [nextPage] }
            guard !requests.isEmpty else { break }
            mix.batch.round = round
            var groups: [[TrackInfo]] = []
            for (lane, offset) in requests {
                try Task.checkCancellation()
                let page = try await page(for: lane, offset: offset, client: client)
                try Task.checkCancellation()
                if paged, lane.query == lanes.first?.query { mix.batch.nextOffset = page.nextOffset }
                if let cursor = page.nextOffset, nextPage == nil { nextPage = (lane, cursor) }
                mix.batch.examined += page.items.count + page.skipped
                mix.batch.skipped += page.skipped
                mix.add(page.items.filter(accepts), from: lane)
                // A short radio edit can lead to a long mix. Only the latter may pass the final duration filter.
                let available = page.items.filter {
                    !skip.contains($0.id) && avoid.isDisjoint(with: MusicRoute.artists($0))
                }
                groups.append(available.sorted { accepts($0) && !accepts($1) })
                if mix.batch.tracks.count < 3 {
                    mix.publish(upTo: 3)
                    await progress(mix.batch)
                }
            }
            var seeds: [TrackInfo] = []
            if round == 1, let anchor { seeds.append(anchor) }
            for position in 0..<(groups.map(\.count).max() ?? 0) {
                for group in groups where group.indices.contains(position) { seeds.append(group[position]) }
            }
            let previousCount = mix.references.count
            var attempts = 0
            for seed in seeds {
                try Task.checkCancellation()
                let artist = (seed.primaryArtist ?? seed.artist).nameKey
                guard !artists.contains(artist), recordings.insert(seed) else { continue }
                attempts += 1
                if let neighbors = try? await lookup(seed) {
                    artists.insert(artist)
                    mix.add(neighbors, for: seed)
                }
                if attempts >= 6 || mix.references.count - previousCount >= 3 { break }
            }
            try Task.checkCancellation()
            let shortlist = mix.shortlist(limit: size + 4)
            if !shortlist.isEmpty {
                let confirmed = try await client.confirm(shortlist.map(\.track), refresh: refresh)
                try Task.checkCancellation()
                mix.accept(shortlist, verified: confirmed, accepts: accepts)
                mix.batch.skipped += shortlist.count - confirmed.count
                mix.batch.examined += shortlist.count
            }
            guard round == 1, let problem = mix.problem else { break }
            mix.publish(upTo: 8)
            await progress(mix.batch)
            try Task.checkCancellation()
            let suggestions = try await reconsider(problem)
            pending.insert(contentsOf: suggestions.compactMap(alternative), at: 0)
            // A speculative subgenre and artist can both be absent from Spotify.
            // Keep one usable route through the listener's genre when every query was empty.
            if paged, mix.batch.tracks.isEmpty, let genre,
                let broad = alternative(MusicQuery(text: "", genre: genre))
            {
                pending.insert(broad, at: min(1, pending.count))
            }
        }
        try Task.checkCancellation()
        mix.publish(upTo: size)
        if paged { mix.keepRemainingHits() }
        return mix.batch
    }
}
