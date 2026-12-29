import Domain
import Observation
import Spotify
import SwiftUI

extension Workspace {
    // Keep lookups bounded even in a large library. A new vote on an old entry counts immediately.
    var pickReferences: [TrackID] {
        let rated = library.entries.reversed().filter { $0.reaction == .love || $0.reaction == .pass }
        let limit = PickSession.referenceLimit
        guard rated.count > limit else { return rated.map(\.trackID) }
        let recent = spotify.picks.recentChoices.filter(Set(rated.map(\.trackID)).contains)
        var seen = Set(recent)
        var references = recent
        for entry in rated {
            guard references.count < limit else { break }
            if seen.insert(entry.trackID).inserted { references.append(entry.trackID) }
        }
        if let seed = rated.first(where: { $0.reaction == .love }),
            !rated.contains(where: { $0.reaction == .love && seen.contains($0.trackID) })
        {
            references[limit - 1] = seed.trackID
        }
        return references
    }

    var pickRules: PickRules {
        let references = Set(pickReferences)
        return PickRules(entries: library.entries, at: now) { references.contains($0) ? info(for: $0) : nil }
    }
}

@MainActor @Observable
final class PickSession {
    static let referenceLimit = 50
    private(set) var recentChoices: [TrackID] = []
    private(set) var batch: [TrackInfo] = []
    private(set) var loading = false
    private(set) var issue: String?
    private(set) var noNewMatches = false
    private(set) var missing = 0
    private var next: [String: Int] = [:]
    private var exhausted: Set<String> = []
    private var batchQueries: Set<String> = []
    private var request = 0

    func remember(_ id: TrackID) {
        recentChoices.removeAll { $0 == id }
        recentChoices.insert(id, at: 0)
        if recentChoices.count > Self.referenceLimit { recentChoices.removeLast() }
    }

    func canContinue(_ queries: [String]) -> Bool {
        queries.contains { !exhausted.contains($0) }
    }

    // A button or entering Picks initiates a search. Rating a track only reorders the current set.
    func load(_ model: Workspace, catalog: Bool, more: Bool) async {
        let browser = model.spotify
        guard browser.connected, !model.demo else { return }
        request += 1
        let current = request
        loading = true
        issue = nil
        noNewMatches = false
        defer { if current == request { loading = false } }
        func isCurrent() -> Bool {
            !Task.isCancelled && request == current && model.spotify === browser && browser.picks === self
                && browser.connected
        }

        do {
            let references = model.pickReferences
            let unknown = references.filter { model.info(for: $0) == nil }
            if !unknown.isEmpty {
                let cached = try await browser.client.cachedDetails(unknown)
                let found = Set(cached.map(\.id))
                let remaining = unknown.filter { !found.contains($0) }
                let details = remaining.isEmpty ? cached : try await browser.client.trackDetails(remaining) + cached
                guard isCurrent() else { return }
                browser.cache(details)
                model.refresh()
            }
            missing = references.count { model.info(for: $0) == nil }
            guard catalog else { return }

            let rules = model.pickRules
            let queries = rules.queries
            let active = Set(queries)
            next = next.filter { active.contains($0.key) }
            exhausted.formIntersection(active)
            if batchQueries.isDisjoint(with: active) {
                batch = []
                batchQueries = []
            } else if !more && !rules.rank(batch).isEmpty {
                return
            }
            let plan = queries.filter { !exhausted.contains($0) }
                .sorted { next[$0, default: 0] < next[$1, default: 0] }
            var seen = Set(batch.map(\.id))
            var fresh: [TrackInfo] = []
            var sources = Set<String>()
            var updates: [(query: String, offset: Int?)] = []
            if !more {
                for query in plan.prefix(3) {
                    let hits = try await browser.client.localTracks(query, excluding: seen)
                    guard isCurrent() else { return }
                    if !hits.isEmpty { sources.insert(query) }
                    fresh.append(contentsOf: hits.filter { seen.insert($0.id).inserted })
                }
                if !rules.rank(fresh).isEmpty {
                    batch = fresh
                    batchQueries = sources
                    browser.cache(fresh)
                    model.refresh()
                    return
                }
            }
            // Keep one batch finite. A failure, especially a quota error, stops the whole batch.
            for query in plan.prefix(3) {
                guard isCurrent() else { return }
                do {
                    let page = try await browser.client.search(query, offset: next[query, default: 0])
                    guard isCurrent() else { return }
                    updates.append((query, page.nextOffset))
                    if !page.items.isEmpty { sources.insert(query) }
                    fresh.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
                } catch {
                    guard isCurrent() else { return }
                    issue = error.localizedDescription
                    break
                }
            }
            // A cancelled load must not advance past results the user never saw.
            for update in updates {
                next[update.query] = update.offset
                if update.offset == nil { exhausted.insert(update.query) }
            }
            if !fresh.isEmpty {
                browser.cache(fresh)
                batch = fresh
                batchQueries = sources
                model.refresh()
            } else if issue == nil && !plan.isEmpty && !batch.isEmpty {
                noNewMatches = true
            }
        } catch {
            guard isCurrent() else { return }
            issue = error.localizedDescription
        }
    }
}

struct PickExplanation: View {
    @State private var open = false
    var body: some View {
        Button("How Picks works", systemImage: "info.circle") { open.toggle() }
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Ink.quiet)
            .help("How Cadence Picks uses your choices")
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("How Picks works").font(.title3.bold())
                    Label("Love asks for more by the credited artists, with the same version first.", systemImage: "heart")
                    Label(
                        "Pass moves similar versions by the same artist down. Other versions still get a chance.",
                        systemImage: "hand.thumbsdown")
                    Label("Later keeps a track out of Picks without changing the order.", systemImage: "bookmark")
                    Divider()
                    Text(
                        "Cadence uses artist credits and words like Remix, Extended and Edit from up to \(PickSession.referenceLimit) tracks. Your choices this session come first, then your latest additions. Your Spotify queue keeps its order."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true).frame(width: 305).padding(18)
            }
    }
}

struct PickPrompt: View {
    let model: Workspace
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "heart").font(.system(size: 38, weight: .medium)).foregroundStyle(Ink.action)
            Text("Start with a track you love").font(.system(size: 30, weight: .bold))
            Text("Love a recording to find more by its artists. Pass on a version to see fewer like it.")
                .foregroundStyle(Ink.quiet).frame(maxWidth: 400, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if model.spotify.sources.contains(.saved) {
                    Button("Saved Tracks") { model.navigate(to: .saved) }.buttonStyle(PressStyle(prominent: true))
                } else {
                    Button("All Tracks") { model.navigate(to: .all) }.buttonStyle(PressStyle(prominent: true))
                }
                if model.player.state.track != nil {
                    Button("Now Playing", action: model.showPlayback).buttonStyle(PressStyle())
                } else if model.spotify.connected {
                    Button("Search Spotify") { model.navigate(to: .search) }.buttonStyle(PressStyle())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(36).background(ListeningBackdrop())
    }
}
