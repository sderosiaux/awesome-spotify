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
}

@Observable @MainActor
final class DiscoverySession {
    private(set) var previous: [DiscoveryPage] = []
    private(set) var next: [DiscoveryPage] = []
    private(set) var current = DiscoveryPage(title: "Explore")
    private(set) var loading = false
    @ObservationIgnored private var work: Task<Void, Never>?

    func cancel() {
        work?.cancel()
        work = nil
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
        return true
    }

    func start(_ turn: MusicTurn, from page: DiscoveryPage, anchor: TrackInfo?, in model: Workspace) {
        save(page)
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
            avoid: page.avoid, duration: page.duration, filters: page.filters)
        let id = current.id
        loading = true
        let client = model.spotify.client
        work = Task { [weak self, weak model] in
            guard let self, let model else { return }
            defer { if current.id == id { loading = false } }
            do {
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
                        let response = try await client.search(lane.query, offset: position)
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

    func listeningPage(focus: TrackInfo? = nil) -> DiscoveryPage? {
        guard spotify.connected else { return nil }
        let anchor = focus ?? commandEntries.first.flatMap { info(for: $0.trackID) }
        if exploring {
            var page = trail.current
            page.focus = anchor?.id ?? page.focus
            if let focus = page.focus, let genre = page.origins[focus] { page.genre = genre }
            return page
        }
        var page = DiscoveryPage(title: stageTitle, focus: anchor?.id)
        switch stage {
        case .library:
            page.tracks = songs.prefix(60).compactMap(\.info)
            if source == .search {
                if let phrase = spotify.search.modelInput { page.prompts = [phrase] }
                page.genre = spotify.searchResults?.detectedGenre
                page.duration = spotify.search.effectiveDuration
                page.filters = spotify.search.filters
                page.title = spotify.search.text.cleanedName.isEmpty ? stageTitle : spotify.search.text
            }
        case .picks: page.tracks = pickRules.rank(spotify.picks.batch).map(\.track)
        case .albums: page.tracks = spotify.albums.tracks
        case .nowPlaying, .discovery: break
        }
        if let anchor, !page.tracks.contains(where: { $0.id == anchor.id }) { page.tracks.insert(anchor, at: 0) }
        return page
    }

    func steer(_ turn: MusicTurn, from track: TrackInfo? = nil) {
        guard let page = listeningPage(focus: track) else { return }
        let anchor = track ?? page.tracks.first { $0.id == page.focus } ?? page.tracks.first
        stage = .discovery
        trail.start(turn, from: page, anchor: anchor, in: self)
        focusedEntry = nil
        focusTable += 1
    }

    func travel(forward: Bool) {
        guard canTravel, trail.move(forward: forward, leaving: listeningPage()) else { return }
        stage = .discovery
        focusedEntry = nil
        spotify.cache(trail.current.tracks)
        focusTable += 1
    }
}
