import Domain
import Observation
import Spotify
import SwiftUI

extension SpotifyClient {
    func browseTracks(
        _ initial: TrackSearchResults,
        show: @escaping @MainActor @Sendable (TrackSearchResults) -> Void
    ) async throws {
        let final = try await searchTracks(initial) { partial in
            await show(partial)
            // Space out consecutive requests. Cancelling the search interrupts this pause.
            if !partial.reusedPage { try? await Task.sleep(for: .milliseconds(150)) }
        }
        try Task.checkCancellation()
        await show(final)
    }
}

@MainActor @Observable
final class SpotifyBrowser {
    @ObservationIgnored lazy var client = SpotifyClient()
    @ObservationIgnored var interpreter = MusicInterpreter()
    @ObservationIgnored private weak var searchModel: Workspace?
    @ObservationIgnored private(set) var artwork = ArtworkCache()
    private(set) var picks = PickSession()
    private(set) var albums = AlbumBrowser()
    private(set) var discovery = DiscoverySession()
    let moments = MomentSession()
    var binding: SpotifyConnection?
    var connected = false
    var signingIn = false
    var setupError: String?
    var cacheIssue: String?

    func enableCache(at url: URL) async {
        do {
            try await client.enableSearchCache(at: url)
            cacheIssue = nil
        } catch {
            cacheIssue = "Search cache unavailable. Searches will use Spotify directly."
        }
    }

    private(set) var searchID = UUID()
    private(set) var search = TrackSearch()
    private(set) var searchResults: TrackSearchResults?
    private(set) var searchIssue: String?
    private(set) var interpreting = false
    private(set) var refining = false
    var playlist: SpotifyPlaylist?
    var results: [Entry] = []
    var lists: [SpotifyPlaylist] = []
    var unavailable: String?
    var loading = false
    var loaded = false
    var offset = 0
    var next: Int?
    var skipped = 0
    var previous: [Int] = []
    private var metadata: [TrackID: TrackInfo] = [:]
    private var metadataOrder: [TrackID] = []
    private var request: Task<Void, Never>?

    var sources: [Source] {
        guard connected, let binding else { return [] }
        var values = [Source.search]
        if binding.features.contains(.saved) { values.append(.saved) }
        if binding.features.contains(.playlists) { values.append(.playlists) }
        return values
    }

    var hasPlayback: Bool { connected && binding?.features.contains(.playback) == true }

    func info(_ id: TrackID) -> TrackInfo? { metadata[id] ?? searchResults?.info(id) }

    func restore() async {
        do {
            binding = try await client.storedConnection()
            connected = try await client.restore() != nil
        } catch {
            setupError = error.localizedDescription
        }
    }

    func clearPage() {
        request?.cancel()
        request = nil
        results = []
        lists = []
        loaded = false
        loading = false
        unavailable = nil
        skipped = 0
        searchResults = nil
        searchIssue = nil
        interpreting = false
        refining = false
        next = nil
    }

    func reset() {
        clearPage()
        playlist = nil
        search = TrackSearch()
        offset = 0
        previous = []
    }

    func clearContent() {
        reset()
        albums.cancel()
        albums = AlbumBrowser()
        discovery.cancel()
        discovery = DiscoverySession()
        interpreter = MusicInterpreter()
        artwork = ArtworkCache()
        picks = PickSession()
        metadata = [:]
        metadataOrder = []
    }

    func cache(_ tracks: [TrackInfo], preservePage: Bool = true) {
        for var track in tracks {
            if preservePage {
                track.sourceAddedAt = metadata[track.id]?.sourceAddedAt
                if track.artwork == nil, let existing = info(track.id) {
                    track.artwork = existing.artwork
                    track.thumbnail = existing.thumbnail
                }
            }
            metadataOrder.removeAll { $0 == track.id }
            metadataOrder.append(track.id)
            metadata[track.id] = track
        }
        while metadataOrder.count > 400 {
            metadata.removeValue(forKey: metadataOrder.removeFirst())
        }
    }

    private func record(_ items: [TrackInfo], nextOffset: Int?, skipped: Int) {
        var seen: Set<TrackID> = []
        let tracks = items.filter { seen.insert($0.id).inserted }
        cache(tracks, preservePage: false)
        results = tracks.map { Entry(trackID: $0.id, provenance: .provider) }
        next = nextOffset
        self.skipped = skipped
    }

    func loadDetails(_ ids: [TrackID], completion: @escaping @MainActor (String?) -> Void) {
        guard connected, !loading else { return }
        loading = true
        request = Task { [weak self, client] in
            do {
                let tracks = try await client.trackDetails(ids)
                try Task.checkCancellation()
                self?.cache(tracks)
                self?.loading = false
                completion(
                    tracks.count == ids.count ? nil : "Spotify returned details for \(tracks.count) of \(ids.count) tracks."
                )
            } catch {
                guard !Task.isCancelled else { return }
                self?.loading = false
                completion(error.localizedDescription)
            }
        }
    }

    func advance(source: Source) {
        guard !loading, let next else { return }
        previous.append(offset)
        offset = next
        load(source: source)
    }

    func startSearch(
        _ input: TrackSearch, hidden: Set<TrackID>, forceReload: Bool, local: TrackSearchResults?, in model: Workspace
    ) {
        clearPage()
        searchModel = model
        searchID = UUID()
        search = input
        guard sources.contains(.search), !input.isEmpty, input.validationIssue == nil else { return }
        if let local {
            showSearchResults(local)
            return
        }
        searchResults = TrackSearchResults(input, hidden: hidden, forceReload: forceReload)
        continueSearch()
    }

    func pauseSearch() {
        guard loading, searchResults != nil else { return }
        request?.cancel()
        request = nil
        interpreting = false
        refining = false
        loading = false
    }

    func continueSearch() {
        guard !loading, connected, let initial = searchResults, initial.canContinue else { return }
        loading = true
        searchIssue = nil
        interpreting = initial.examined == 0 && !initial.broadened && initial.request.intelligence != .direct
        let explore = interpreting && searchModel?.sound.ready == true && initial.request.canExplore
        let generation = searchID
        request = Task { [weak self, client, interpreter] in
            do {
                if !explore, self?.interpreting == true, let local = try await client.localSearch(initial), local.matches > 0 {
                    try Task.checkCancellation()
                    self?.interpreting = false
                    self?.showSearchResults(local)
                    self?.loading = false
                    return
                }
                var ready = try await initial.interpreted(by: interpreter)
                try Task.checkCancellation()
                guard self?.searchID == generation else { return }
                self?.search = ready.request
                self?.searchResults = ready
                self?.interpreting = false
                if explore, let discovery = ready.discoverySearch, let model = self?.searchModel {
                    self?.refining = true
                    let batch = try await discovery.run(
                        client: client, sound: model.sound, interpreter: interpreter, rules: model.pickRules
                    ) { [weak self] update in
                        await self?.showDiscovery(update, generation: generation)
                    }
                    try Task.checkCancellation()
                    guard self?.searchID == generation else { return }
                    ready.receive(batch)
                    self?.showSearchResults(ready)
                    self?.refining = false
                }
                if !explore || !ready.reachedTarget, ready.canContinue {
                    try await client.browseTracks(ready) { [weak self] update in
                        self?.showSearchResults(update)
                    }
                }
                try Task.checkCancellation()
            } catch {
                guard !Task.isCancelled else { return }
                self?.searchIssue = error.localizedDescription
                if error as? SpotifyError == .reauthorize { self?.setupError = error.localizedDescription }
            }
            self?.interpreting = false
            self?.refining = false
            self?.loading = false
        }
    }

    private func showDiscovery(_ batch: DiscoveryBatch, generation: UUID) {
        guard generation == searchID, !Task.isCancelled, var update = searchResults else { return }
        update.receive(batch)
        showSearchResults(update)
    }

    private func showSearchResults(_ update: TrackSearchResults) {
        guard !Task.isCancelled, search == update.request else { return }
        searchResults = update
        let additional = update.items.dropFirst(results.count)
        guard !additional.isEmpty else { return }
        // Keep the same entry IDs as pages arrive so playing or selecting a cover stays stable.
        cache(Array(additional), preservePage: false)
        results.append(contentsOf: additional.map { Entry(trackID: $0.id, provenance: .provider) })
    }

    func load(source: Source) {
        guard source != .search else { return }
        clearPage()
        guard sources.contains(source) else { return }
        loading = true
        request = Task { [weak self, offset, playlist, client] in
            do {
                try Task.checkCancellation()
                if source == .playlists, playlist == nil {
                    let page = try await client.playlists(offset: offset)
                    try Task.checkCancellation()
                    self?.lists = page.items
                    self?.skipped = page.skipped
                    self?.next = page.nextOffset
                } else {
                    let page: SpotifyPage<TrackInfo>
                    if let playlist {
                        page = try await client.playlistItems(playlist.id, offset: offset)
                    } else {
                        page = try await client.savedTracks(offset: offset)
                    }
                    try Task.checkCancellation()
                    self?.record(page.items, nextOffset: page.nextOffset, skipped: page.skipped)
                }
                self?.loaded = true
            } catch {
                guard !Task.isCancelled else { return }
                self?.unavailable = error.localizedDescription
                if error as? SpotifyError == .reauthorize { self?.setupError = error.localizedDescription }
            }
            self?.loading = false
        }
    }
}

extension Workspace {
    func loadDetails(for ids: Set<UUID>) {
        guard !demo, !source.isProviderSource, !ids.isEmpty else { return }
        guard ids.count <= 100 else {
            errorMessage = "Select up to 100 tracks to look up their details."
            return
        }
        spotify.loadDetails(entries(for: ids).map(\.trackID)) { [weak self] message in
            self?.refresh()
            self?.errorMessage = message
        }
    }

    func searchSpotify(_ query: String) {
        searchSpotify(TrackSearch(text: query))
    }

    private var hiddenSearchTracks: Set<TrackID> {
        guard !tableMode || exploreHome || exploring else { return [] }
        return Set(library.entries.compactMap {
            $0.reaction == .pass || $0.isSnoozed(at: now) ? $0.trackID : nil
        })
    }

    // A matching local search can render without waiting for either language model.
    func searchOnMac(_ input: TrackSearch) async throws -> Bool {
        guard input.popularityOrder == .relevance, !sound.ready || !input.canExplore else { return false }
        let browser = spotify
        let initial = TrackSearchResults(input, hidden: hiddenSearchTracks)
        guard let hits = try await browser.client.localSearch(initial), hits.matches > 0 else { return false }
        try Task.checkCancellation()
        guard spotify === browser, browser.connected, source == .search, stage == .library else { return false }
        searchSpotify(input, local: hits)
        return true
    }

    func searchSpotify(_ input: TrackSearch, forceReload: Bool = false, local: TrackSearchResults? = nil) {
        guard spotify.connected else { return }
        let previous = spotify.search.text
        let editing = local != nil && (input.text.hasPrefix(previous) || previous.hasPrefix(input.text))
        if exploring || source != .search || (!editing && previous != input.text && !input.text.isEmpty) {
            trail.save(listeningPage())
        }
        if exploring || exploreHome { tableMode = false }
        if source != .search { navigate(to: .search) }
        if input != spotify.search || forceReload { trail.deck = nil }
        stage = .library
        filter = ""
        if (input.text != previous || input.popularityOrder != spotify.search.popularityOrder),
            input.popularityOrder != .relevance || popularityOrder != .relevance
        {
            orderByPopularity(input.popularityOrder)
        }
        spotify.startSearch(input, hidden: hiddenSearchTracks, forceReload: forceReload, local: local, in: self)
        refresh()
    }

    func addToLibrary(_ entries: [Entry]) {
        guard !demo, spotify.connected, !entries.isEmpty else { return }
        let instant = Date()
        edit { library in
            library.add(
                entries.map { entry in
                    var value = entry
                    value.addedAt = instant
                    return value
                })
        }
    }

    func isPersonal(_ entry: Entry) -> Bool {
        !source.isProviderSource || library.entries.contains { $0.id == entry.id }
    }

    var canSnooze: Bool {
        editable && !selection.isEmpty && (!source.isProviderSource || selected.allSatisfy(isPersonal))
    }
}

struct BrowseBar: View {
    let model: Workspace
    var browser: SpotifyBrowser { model.spotify }

    var body: some View {
        if model.source != .search {
            HStack(spacing: 10) {
                if model.tableMode || browser.results.isEmpty { SpotifyCredit() }
                if let playlist = browser.playlist {
                    Button("Playlists", systemImage: "chevron.left") {
                        browser.reset()
                        browser.load(source: model.source)
                    }
                    Link(playlist.name, destination: playlist.url).lineLimit(1)
                }
                Spacer(minLength: 0)
                SpotifyPageButtons(model: model)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .background(model.tableMode ? Color(nsColor: .windowBackgroundColor) : Ink.paper)
        }
        if model.tableMode { Divider() }
    }
}

struct SpotifyPageButtons: View {
    let model: Workspace
    private var browser: SpotifyBrowser { model.spotify }

    var body: some View {
        HStack(spacing: 9) {
            if browser.skipped > 0 {
                Text("\(browser.skipped) unavailable").font(.caption)
                    .help("Unavailable tracks, episodes, local files and inaccessible items are skipped.")
            }
            if !browser.previous.isEmpty || browser.next != nil {
                Button("Previous Page", systemImage: "chevron.left") {
                    guard let offset = browser.previous.popLast() else { return }
                    browser.offset = offset
                    browser.load(source: model.source)
                }.disabled(browser.previous.isEmpty).labelStyle(.iconOnly)
                Text("Page \(browser.previous.count + 1)").font(.caption).monospacedDigit()
                Button("Next Page", systemImage: "chevron.right") {
                    browser.advance(source: model.source)
                }.disabled(browser.next == nil).labelStyle(.iconOnly)
            }
            Button("Reload Source", systemImage: "arrow.clockwise") {
                browser.load(source: model.source)
            }
            .labelStyle(.iconOnly).disabled(browser.loading)
        }
    }
}

struct ProviderContent: View {
    let model: Workspace
    var browser: SpotifyBrowser { model.spotify }
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if model.source == .search, let issue = browser.search.validationIssue {
            ContentUnavailableView("Check your search", systemImage: "magnifyingglass", description: Text(issue))
        } else if model.source == .search, let issue = browser.searchIssue {
            ContentUnavailableView {
                Label("Search paused", systemImage: "exclamationmark.circle")
            } description: {
                Text(issue)
            } actions: {
                Button("Resume Search") { browser.continueSearch() }
                Button("Spotify Settings…") { openSettings() }
            }
        } else if browser.loading {
            ProgressView(
                browser.interpreting && SearchIntelligence.current == .onDevice
                    ? "Interpreting on this Mac…" : "Loading from Spotify…"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let issue = browser.unavailable {
            ContentUnavailableView {
                Label("Source unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(issue)
            } actions: {
                Button("Try Again") { browser.load(source: model.source) }
                Button("Spotify Settings…") { openSettings() }
            }
        } else if model.source == .search, let state = browser.searchResults {
            ContentUnavailableView {
                Label(
                    state.canContinue ? "Search paused" : "No matching tracks",
                    systemImage: state.canContinue ? "pause.circle" : "magnifyingglass")
            } description: {
                if state.canContinue {
                    Text("Checked \(state.examined) results. Resume to keep looking.")
                } else if state.examined == 0 {
                    Text("Spotify returned no tracks. Try fewer words or a broader genre.")
                } else if state.examined >= 1000 {
                    Text("Reached Spotify’s 1,000-result limit. Narrow your search by year, artist or version.")
                } else {
                    Text("Checked \(state.examined) results. Try changing the genre or removing a filter.")
                }
            } actions: {
                if state.canContinue {
                    Button("Resume Search") { browser.continueSearch() }.buttonStyle(.borderedProminent)
                } else if let genre = state.broaderGenre {
                    Button("Explore \(genre)") {
                        var input = browser.search
                        input.setDuration(input.effectiveDuration)
                        input.text = genre
                        model.searchSpotify(input)
                    }.buttonStyle(.borderedProminent)
                }
                if browser.search.filters != TrackFilters() {
                    Button("Clear Filters") {
                        var input = browser.search
                        input.filters = TrackFilters()
                        model.searchSpotify(input)
                    }
                }
                if state.examined > 0, browser.search.effectiveDuration != .any {
                    Button("Any Duration") {
                        var input = browser.search
                        input.setDuration(.any)
                        model.searchSpotify(input)
                    }
                }
                Button("New Search") {
                    model.searchSpotify(TrackSearch())
                    model.focusSearch += 1
                }
            }
        } else if !browser.loaded {
            ContentUnavailableView {
                Label(model.title(model.source), systemImage: model.source.symbol)
            } actions: {
                Button("Load from Spotify") { browser.load(source: model.source) }
            }
        } else if !browser.lists.isEmpty {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 234), spacing: 20)], spacing: 18) {
                    ForEach(browser.lists) { list in
                        PlaylistChoice(browser: browser, list: list)
                    }
                }.padding(26)
            }.background(Ink.paper)
        } else {
            ContentUnavailableView {
                Label("No matches", systemImage: "music.note.list")
            } description: {
                Text(
                    model.source == .search
                        ? "Try a different title or artist." : "There are no available items on this page.")
            } actions: {
                Button("All Tracks") { model.navigate(to: .all) }
            }
        }
    }
}

private struct PlaylistChoice: View {
    let browser: SpotifyBrowser
    let list: SpotifyPlaylist
    @State private var hover = false

    var body: some View {
        HStack(spacing: 12) {
            Button {
                browser.playlist = list
                browser.offset = 0
                browser.previous = []
                browser.load(source: .playlists)
            } label: {
                HStack(spacing: 14) {
                    Sleeve(browser: browser, playlistArt: list.artwork, size: 78)
                        .shadow(color: Ink.shadow.opacity(0.48), radius: 5, y: 3)
                    Text(list.name).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(hover ? Ink.action : Ink.type).lineLimit(3)
                        .multilineTextAlignment(.leading).help(list.name)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).onHover { hover = $0 }
            Link(destination: list.url) { Image(systemName: "arrow.up.right") }
                .accessibilityLabel("Open \(list.name) in Spotify").help("Open in Spotify")
        }
    }
}
