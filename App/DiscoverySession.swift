import Domain
import Observation
import Spotify
import SwiftUI

/// A listening trail is transient. Back and forward restore covers, selection and constraints
/// without replaying audio, running inference or hitting Spotify again.
struct DiscoveryPage: Identifiable {
    let id = UUID()
    var title: String
    var tracks: [TrackInfo] = []
    var focus: TrackID?
    var reasons: [TrackID: String] = [:]
    var origins: [TrackID: String] = [:]
    var prompts: [String] = []
    var genre: String?
    var avoid: Set<String> = []
    var duration: DurationFilter = .any
    var filters = TrackFilters()
    var issue: String?
    var deck: ListeningDeck?
    var similarTo: TrackInfo?
    var colorIndex: Int?
    var discovery: DiscoveryBatch?
    var order: PopularityOrder = .relevance
}

@Observable @MainActor
final class DiscoverySession {
    private(set) var previous: [DiscoveryPage] = []
    private(set) var next: [DiscoveryPage] = []
    private(set) var current = DiscoveryPage(title: "Explore")
    private(set) var loading = false
    var home: [TrackInfo] = []
    var homeIssue: String?
    var ready = false
    var deck: ListeningDeck? {
        willSet { if deck !== newValue { deck?.cancel() } }
    }
    @ObservationIgnored private var work: Task<Void, Never>?

    func setOrder(_ order: PopularityOrder) { current.order = order }

    func cancel() {
        work?.cancel()
        work = nil
        deck?.cancel()
        loading = false
    }

    func save(_ page: DiscoveryPage?) {
        cancel()
        next.removeAll()
        guard let page, !page.tracks.isEmpty else { return }
        previous.append(page)
        if previous.count > 16 { previous.removeFirst() }
    }

    func move(forward: Bool, leaving page: DiscoveryPage?) -> Bool {
        guard let destination = forward ? next.popLast() : previous.popLast() else { return false }
        cancel()
        if let page, !page.tracks.isEmpty {
            if forward { previous.append(page) } else { next.append(page) }
        }
        current = destination
        deck = destination.deck
        return true
    }

    func visit(_ page: DiscoveryPage, leaving origin: DiscoveryPage?) {
        save(origin)
        current = page
        deck = nil
    }

    private func show(_ batch: DiscoveryBatch, for id: UUID, in model: Workspace) {
        guard !Task.isCancelled, current.id == id, model.trail === self, model.spotify.connected else { return }
        current.discovery = batch
        current.tracks = batch.tracks
        current.reasons = batch.reasons
        current.origins = batch.origins
        model.spotify.cache(batch.tracks)
    }

    func start(_ turn: MusicTurn, from page: DiscoveryPage, anchor: TrackInfo?, in model: Workspace) {
        save(page)
        deck = nil
        let anchorName = anchor?.title ?? page.title
        var prompts = page.prompts
        let title: String
        switch turn {
        case .closer: title = "More like \(anchorName)"
        case .away: title = "Beyond \(anchor?.primaryArtist ?? anchorName)"
        case .blend(let words) where turn.pair != nil:
            title = words
            prompts = [words]
        case .blend(let words), .twist(let words):
            title = (page.genre ?? prompts.last ?? anchor?.primaryArtist).map { "\($0) → \(words)" } ?? words
            prompts.append(words)
        }
        current = DiscoveryPage(
            title: title, prompts: Array(prompts.suffix(3)), genre: page.genre,
            avoid: page.avoid, duration: page.duration, filters: page.filters, order: page.order)
        if turn == .closer { current.similarTo = anchor }
        let id = current.id
        loading = true
        let client = model.spotify.client
        work = Task { [weak self, weak model] in
            guard let self, let model else { return }
            defer { if current.id == id { loading = false } }
            do {
                if turn == .closer, let anchor, model.sound.ready {
                    let seen = Set(page.tracks.map(\.id))
                    let skipped = Set(previous.compactMap(\.focus)).union(model.library.entries.compactMap {
                        $0.reaction != nil || $0.isSnoozed(at: model.now) ? $0.trackID : nil
                    })
                    let neighbors = try? await model.sound.find(
                        from: anchor, duration: page.duration, filters: page.filters, avoid: page.avoid, skip: skipped)
                    try Task.checkCancellation()
                    guard current.id == id, model.trail === self, model.spotify.connected else { return }
                    if let nearby = try await neighbors?.confirmed(
                        by: client, duration: page.duration, filters: page.filters, avoid: page.avoid,
                        skip: skipped.union([anchor.id]), includePaths: false, preferNewTo: seen)
                    {
                        try Task.checkCancellation()
                        guard current.id == id, model.trail === self, model.spotify.connected else { return }
                        let picks = model.pickRules.rank(nearby.tracks)
                        let fresh = picks.filter { !seen.contains($0.track.id) }
                        let chosen = (fresh.isEmpty ? picks : fresh).prefix(25)
                        if !chosen.isEmpty {
                            current.tracks = chosen.map(\.track)
                            current.reasons = Dictionary(uniqueKeysWithValues: chosen.map {
                                ($0.track.id, $0.reason ?? "Similar sound · Embeat")
                            })
                            current.genre = nearby.style ?? page.genre
                            model.spotify.cache(current.tracks)
                            loading = false
                            return
                        }
                    }
                }
                let styles: StyleRoute?
                if case .blend(let words) = turn {
                    styles = try await StyleRoute.blend(
                        from: turn.pair?.start ?? page.genre ?? page.prompts.last ?? "",
                        to: turn.pair?.target ?? words)
                } else if !page.prompts.isEmpty || (turn != .closer && turn != .away) {
                    styles = try await StyleRoute.suggest(from: page.prompts, change: turn.request)
                } else {
                    styles = nil
                }
                try Task.checkCancellation()
                let hidden = model.library.entries.compactMap {
                    $0.reaction == .pass || $0.isSnoozed(at: model.now) ? $0.trackID : nil
                }
                let route = MusicRoute(
                    turn: turn, anchor: anchor, suggested: styles, baseGenre: page.genre,
                    avoid: page.avoid, skip: Set(hidden), duration: page.duration, filters: page.filters)
                current.avoid = route.avoid
                let keepGenre: String? = if case .twist = turn { page.genre } else { nil }
                if turn != .away, turn != .closer, model.sound.ready,
                    let discovery = DiscoverySearch(
                        route: route, prompts: current.prompts, anchor: turn.pair == nil ? anchor : nil,
                        keeping: keepGenre, duration: page.duration, filters: page.filters, skip: Set(hidden),
                        interpreted: styles != nil, order: page.order)
                {
                    let batch = try await discovery.run(
                        client: client, sound: model.sound, interpreter: model.spotify.interpreter, rules: model.pickRules
                    ) { update in
                        await self.show(update, for: id, in: model)
                    }
                    try Task.checkCancellation()
                    show(batch, for: id, in: model)
                    return
                }
                var batches: [[TrackInfo]] = Array(repeating: [], count: route.lanes.count)
                var cursors = [Int?](repeating: 0, count: route.lanes.count)
                let seen = Set(page.tracks.map(\.id))
                @MainActor func publish() {
                    let found = route.combine(batches)
                    let fresh = found.filter { !seen.contains($0.track.id) }
                    let selected = fresh.isEmpty ? found : fresh
                    current.tracks = selected.map(\.track)
                    current.reasons = Dictionary(uniqueKeysWithValues: selected.map { ($0.track.id, $0.reason) })
                    current.origins = Dictionary(uniqueKeysWithValues: selected.map { ($0.track.id, $0.genre) })
                        .compactMapValues { $0 }
                    model.spotify.cache(current.tracks)
                }
                // Limit one turn to two passes, including sparse results after duration filtering.
                for pass in 0..<2 {
                    for (index, lane) in route.lanes.enumerated() {
                        guard let position = cursors[index] else { continue }
                        try Task.checkCancellation()
                        let response = try await client.fetchTrackPage(lane.query, offset: position)
                        try Task.checkCancellation()
                        batches[index] += response.items
                        cursors[index] = response.nextOffset
                        if pass == 0 && index == 0
                            && response.items.contains(where: { !seen.contains($0.id) && route.accepts($0) })
                        {
                            publish()
                        }
                    }
                    publish()
                    if current.tracks.count >= TrackSearchResults.batchSize || cursors.allSatisfy({ $0 == nil }) { break }
                }
                if turn == .away && current.tracks.isEmpty {
                    var alternatives = page.tracks
                    if alternatives.filter(route.accepts).isEmpty && model.player.adapter.capabilities.liveQueue {
                        alternatives += try await client.queue()
                        try Task.checkCancellation()
                    }
                    var unique = Set<TrackID>()
                    current.tracks = alternatives.filter { route.accepts($0) && unique.insert($0.id).inserted }
                    current.reasons = Dictionary(
                        uniqueKeysWithValues: current.tracks.map { ($0.id, "Other artists in your selection") })
                    model.spotify.cache(current.tracks)
                }
            } catch {
                guard !Task.isCancelled else { return }
                current.issue = error.localizedDescription
            }
        }
    }
}

extension Workspace {
    var trail: DiscoverySession { spotify.discovery }
    var exploring: Bool { stage == .discovery }
    var canTravel: Bool { exploring || (stage == .library && source == .search) }

    var exploreHome: Bool { stage == .library && source == .search && spotify.search.isEmpty }
    var musicMap: Bool { canTravel || (following && spotify.connected && player.state.track != nil) }

    func listeningPage(focus: TrackInfo? = nil) -> DiscoveryPage? {
        guard spotify.connected else { return nil }
        let id = focus?.id ?? commandEntries.first?.trackID
        let anchor = focus ?? id.flatMap { info(for: $0) }
        let deck = trail.deck.flatMap { $0.anchor == id ? $0 : nil }
        if exploring {
            var page = trail.current
            page.focus = id ?? page.focus
            page.deck = deck
            if let focus = page.focus, let genre = page.origins[focus] { page.genre = genre }
            return page
        }
        var page = DiscoveryPage(title: stageTitle, focus: id, deck: deck)
        switch stage {
        case .library:
            page.tracks = exploreHome ? trail.home : songs.prefix(60).compactMap(\.info)
            if source == .search {
                page.order = popularityOrder
                // Keep the original relevance order so Back can undo a popularity sort.
                if page.order != .relevance, !exploreHome, let results = spotify.searchResults {
                    let visible = Set(page.tracks.map(\.id))
                    page.tracks = results.items.filter { visible.contains($0.id) }
                }
                if let phrase = spotify.search.modelInput { page.prompts = [phrase] }
                page.genre = spotify.searchResults?.detectedGenre
                if let batch = spotify.searchResults?.discovery {
                    page.discovery = batch
                    page.reasons = batch.reasons
                    page.origins = batch.origins
                }
                page.duration = spotify.search.effectiveDuration
                page.filters = spotify.search.filters
                page.title = exploreHome ? "Your music" : spotify.search.text.cleanedName.isEmpty ? stageTitle : spotify.search.text
            }
        case .picks: page.tracks = pickRules.rank(spotify.picks.batch).map(\.track)
        case .albums: page.tracks = spotify.albums.tracks
        case .nowPlaying, .discovery, .moments: break
        }
        if let anchor, !page.tracks.contains(where: { $0.id == anchor.id }) { page.tracks.insert(anchor, at: 0) }
        return page
    }

    func explore(from track: TrackInfo) {
        guard let page = listeningPage(focus: track) else { return }
        trail.visit(page, leaving: nil)
        stage = .discovery
        focusedEntry = nil
        focusTable += 1
    }

    func liftDuration(from track: TrackInfo) {
        guard let origin = listeningPage(focus: track) else { return }
        let page = DiscoveryPage(
            title: origin.title, tracks: origin.tracks, focus: track.id, reasons: origin.reasons,
            origins: origin.origins, prompts: origin.prompts, genre: origin.genre, avoid: origin.avoid,
            filters: origin.filters, colorIndex: origin.colorIndex, discovery: origin.discovery, order: origin.order)
        trail.visit(page, leaving: origin)
        stage = .discovery
    }

    func follow(_ mix: DirectionMix, colorIndex: Int, from anchor: TrackInfo) {
        guard let track = mix.tracks.first, let origin = listeningPage(focus: anchor) else { return }
        let page = DiscoveryPage(
            title: mix.title + " · " + mix.detail, tracks: mix.tracks, focus: track.id,
            prompts: mix.genre.map { [$0] } ?? origin.prompts, genre: mix.genre ?? origin.genre, avoid: origin.avoid,
            duration: origin.duration, filters: origin.filters, colorIndex: colorIndex)
        trail.visit(page, leaving: origin)
        spotify.cache(mix.tracks)
        stage = .discovery
        focusedEntry = nil
        focusTable += 1
        if player.state.track?.id != track.id || !player.state.isPlaying {
            playOrPause(track.id, info: track)
        }
    }

    func steer(_ turn: MusicTurn, from track: TrackInfo? = nil) {
        guard spotify.connected, var page = listeningPage(focus: track) else { return }
        if let basis = page.deck?.basis, page.genre == nil {
            page.genre = basis
        }
        let anchor = track ?? page.tracks.first { $0.id == page.focus } ?? page.tracks.first
        stage = .discovery
        trail.start(turn, from: page, anchor: anchor, in: self)
        focusedEntry = nil
        focusTable += 1
    }

    func travel(forward: Bool, to id: UUID? = nil) {
        guard canTravel else { return }
        if let id, !(forward ? trail.next : trail.previous).contains(where: { $0.id == id }) { return }
        var leaving = listeningPage()
        repeat {
            guard trail.move(forward: forward, leaving: leaving) else { return }
            leaving = trail.current
        } while id != nil && trail.current.id != id
        stage = .discovery
        focusedEntry = nil
        spotify.cache(trail.current.tracks)
        focusTable += 1
    }
}
