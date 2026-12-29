import Domain
import Observation
import Spotify
import Storage
import SwiftUI

/// Keep the choices alongside a history entry. Rewinding should never re-roll the music.
@MainActor @Observable
final class ListeningDeck {
    let anchor: TrackID
    private(set) var mixes: [DirectionMix] = []
    private(set) var loading = true
    private(set) var issue: String?
    private(set) var basis: String?
    private(set) var soundLabel: String?
    private(set) var checkedSound = false
    private var pastLeads: Set<TrackID> = []
    private var attempt = 0
    @ObservationIgnored private var work: Task<Void, Never>?

    init(anchor: TrackID) { self.anchor = anchor }

    func visible(in model: Workspace) -> [DirectionMix] {
        let recentlyVisited = model.trail.previous.compactMap(\.focus)
        return DirectionMix.playable(mixes, using: model.pickRules, skipping: Set(recentlyVisited + [anchor]))
    }

    // A playback update can replace the view while the user is still on the same record.
    // Keep this search with the record and cancel it on the next navigation.
    func start(for track: TrackInfo, page: DiscoveryPage, in model: Workspace, shuffle: Bool) {
        cancel()
        loading = true
        work = Task { [weak self, weak model] in
            guard let self, let model, !Task.isCancelled, model.trail.deck === self else { return }
            await prepare(for: track, page: page, in: model, shuffle: shuffle)
        }
    }

    func cancel() {
        work?.cancel()
        work = nil
        attempt += 1
        loading = false
    }

    private func prepare(for track: TrackInfo, page: DiscoveryPage, in model: Workspace, shuffle: Bool) async {
        let browser = model.spotify
        let request = attempt
        issue = nil
        defer { if request == attempt { loading = false } }
        guard track.id == anchor, model.demo || browser.connected else { return }
        if model.demo {
            // Demo music is silent. Its own Mood and Activity tags are the only source of relationships.
            let tracks = model.library.entries.filter { $0.trackID != anchor }.shuffled()
            mixes = model.library.tags.compactMap { tag in
                let matches = tracks.filter { $0.tagIDs.contains(tag.id) }.compactMap { model.info(for: $0.trackID) }
                guard !matches.isEmpty else { return nil }
                return DirectionMix(title: tag.name, detail: "Demo tag", genre: nil, tracks: matches)
            }.prefix(4).map { $0 }
            return
        }
        do {
            // Rapid arrow-key browsing should not launch model or catalog work for each intermediate cover.
            if !shuffle { try await Task.sleep(for: .milliseconds(model.sound.ready ? 65 : 250)) }
            try Task.checkCancellation()
            guard request == attempt, model.spotify === browser else { return }
            var skip = Set(model.trail.previous.compactMap(\.focus))
            skip.formUnion(model.library.entries.compactMap {
                $0.reaction != nil || $0.isSnoozed(at: model.now) ? $0.trackID : nil
            })
            if shuffle {
                pastLeads.formUnion(visible(in: model).compactMap { $0.tracks.first?.id })
                skip.formUnion(pastLeads)
            }
            checkedSound = model.sound.ready
            let neighbors = try? await model.sound.find(
                from: track, duration: page.duration, filters: page.filters, avoid: page.avoid, skip: skip)
            try Task.checkCancellation()
            guard request == attempt, model.spotify === browser, browser.connected else { return }
            if let nearby = try await neighbors?.confirmed(
                by: browser.client, duration: page.duration, filters: page.filters, avoid: page.avoid,
                skip: skip.union([anchor]), includePaths: true)
            {
                try Task.checkCancellation()
                guard request == attempt, model.spotify === browser, browser.connected else { return }
                let paths = nearby.paths()
                if !paths.isEmpty {
                    basis = nearby.style ?? page.genre
                    mixes = paths
                    soundLabel = nearby.subtitle
                    loading = false
                    return
                }
            }
            soundLabel = nil
            let mark = model.moments.firstLove(on: track.id)
            let position = model.player.state.track?.id == track.id ? model.player.positionMS : nil
            let seconds = position.map { Double($0) / 1000 } ?? mark?.point.seconds ?? 0
            let song = model.song(for: track)
            let notes = [song.entry.label, mark?.note ?? ""] + song.tags.map(\.name)
            let profile = try? await model.moments.store?.profile(for: track.id)
            try Task.checkCancellation()
            let sound = [profile?.description(at: seconds), profile?.bpm.map { "\(Int($0.rounded())) BPM" }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            let seed = await RecommendationSeed.lookup(
                id: track.id, credits: track.credits, notes: notes, sound: sound.isEmpty ? nil : sound,
                intent: page.prompts.isEmpty ? nil : page.prompts.joined(separator: " → "), genre: page.genre)
            try Task.checkCancellation()
            guard attempt == request, model.spotify === browser else { return }
            basis = seed.styles.first ?? page.genre
            let search = DirectionSearch(
                anchor: track, filters: page.filters, duration: page.duration, avoid: page.avoid, skip: skip)
            let received = try await search.find(from: seed, using: browser.client, variation: shuffle) {
                [weak self] found in
                guard !Task.isCancelled, let self, self.attempt == request,
                    model.spotify === browser, browser.connected
                else { return }
                self.mixes = found
            }
            try Task.checkCancellation()
            guard request == attempt, model.spotify === browser else { return }
            if !received {
                mixes = []
                issue =
                    page.duration == .any
                    ? "No fresh matches. Try another starting track or change your filters."
                    : "No fresh matches at this length. Try another track or lift the duration limit."
            }
        } catch {
            guard !Task.isCancelled, request == attempt else { return }
            issue = error.localizedDescription
        }
    }
}

extension DiscoverySession {
    func prepareHome(in model: Workspace, reload: Bool = false) async {
        let browser = model.spotify
        guard browser.connected, !model.demo, reload || !ready else { return }
        homeIssue = nil
        let entries = model.library.entries.reversed().filter { $0.reaction != .pass && !$0.isSnoozed(at: model.now) }
        let ids = Array(
            (entries.filter { $0.reaction == .love } + entries.filter { $0.reaction != .love })
                .prefix(PickSession.referenceLimit).map(\.trackID))
        var unknown = Set(ids + model.pickReferences).filter { model.info(for: $0) == nil }
        var saved: [TrackInfo] = []
        let loves = Set(entries.filter { $0.reaction == .love }.map(\.trackID))
        func showTracks() async throws {
            var seen = Set<TrackID>()
            let playing = model.player.state.track.map { [$0] } ?? []
            let choices = playing + ids.compactMap { model.info(for: $0) } + saved
            var tracks = choices.filter {
                seen.insert($0.id).inserted && ListeningFilter.explore.includes(model.song(for: $0))
            }
            // Prefer a known style within the listener's Loves. Don't move a record already on screen.
            var first = home.first?.id ?? playing.first?.id
            if first == nil, !tracks.isEmpty {
                let favorites = tracks.filter { loves.contains($0.id) }
                first = await ArtistStyles.firstWithStyle(in: favorites.isEmpty ? tracks : favorites)
            }
            try Task.checkCancellation()
            if let first, let index = tracks.firstIndex(where: { $0.id == first }), index > 0 {
                tracks.insert(tracks.remove(at: index), at: 0)
            }
            home = tracks
        }
        do {
            if !unknown.isEmpty {
                let cached = try await browser.client.cachedDetails(Array(unknown))
                try Task.checkCancellation()
                browser.cache(cached)
                unknown.subtract(cached.map(\.id))
            }
            if !reload {
                let hidden = model.library.entries.compactMap {
                    $0.reaction == .pass || $0.isSnoozed(at: model.now) ? $0.trackID : nil
                }
                saved = try await browser.client.recentSearchTracks(excluding: Set(hidden))
            }
            try await showTracks()
            if !saved.isEmpty && !home.isEmpty {
                browser.cache(home)
                ready = true
                return
            }
            if !unknown.isEmpty {
                do {
                    let details = try await browser.client.trackDetails(Array(unknown.prefix(100)))
                    try Task.checkCancellation()
                    browser.cache(details)
                    try await showTracks()
                } catch SpotifyError.restricted {
                    // Access to bulk track details and to the listener's saved tracks is independent.
                    homeIssue = "Spotify denied access to details for some library tracks."
                }
            }
            if browser.sources.contains(.saved) {
                let response = try await browser.client.savedTracks()
                try Task.checkCancellation()
                saved = response.items
                try await showTracks()
            }
            if home.isEmpty {
                let year = Calendar(identifier: .gregorian).component(.year, from: Date())
                let response = try await browser.client.fetchTrackPage("year:\(year)")
                try Task.checkCancellation()
                saved = response.items
                try await showTracks()
            }
            browser.cache(home)
            if home.isEmpty { homeIssue = "No available tracks. Search for an artist or style to start exploring." }
        } catch {
            guard !Task.isCancelled else { return }
            homeIssue = error.localizedDescription
        }
        ready = true
    }
}
