import AppKit
import Domain
import Fixtures
import Observation
import Spotify
import Storage
import SwiftUI

enum ListeningStage { case library, nowPlaying, picks, albums, discovery, moments }

enum Sheet: Identifiable {
    case paste(String)
    case playCounts(TrackID?)
    case output(TrackStart?)
    case startAt(TrackInfo)
    case tags([Entry])
    case snooze(Set<UUID>)
    case manageTags
    case rule(SmartPlaylist, new: Bool)
    case restore(Data, Library)
    case editTag(UUID)
    var id: String {
        switch self {
        case .paste: "paste"
        case .playCounts: "playCounts"
        case .output: "output"
        case .startAt: "startAt"
        case .tags: "tags"
        case .snooze: "snooze"
        case .manageTags, .editTag: "manage"
        case .rule: "rule"
        case .restore: "restore"
        }
    }
}

struct Song: Identifiable, Sendable {
    let entry: Entry
    let info: TrackInfo?
    let tags: [Tag]
    let snoozed: Bool
    let plays: Int?
    let dateAdded: Date?
    var popularity: TrackPopularity?
    var id: UUID { entry.id }
    var title: String { entry.label.isEmpty ? info?.title ?? entry.linkTitle : entry.label }
    var artist: String { info?.artist ?? "" }
}

extension Entry {
    var linkTitle: String { "Track · \(trackID.rawValue.suffix(7))" }
}

struct ColumnSort: SortComparator, Codable {
    enum Field: String, Codable { case title, artist, album, year, number, duration, plays, popularity, added, expires }
    let field: Field
    var order: SortOrder = .forward
    func compare(_ lhs: Song, _ rhs: Song) -> ComparisonResult {
        func compare<Value: Comparable>(_ left: Value?, _ right: Value?) -> ComparisonResult {
            guard let left else { return right == nil ? .orderedSame : .orderedDescending }
            guard let right else { return .orderedAscending }
            if left == right { return .orderedSame }
            return (left < right) == (order == .forward) ? .orderedAscending : .orderedDescending
        }
        func compareText(_ left: String?, _ right: String?) -> ComparisonResult {
            guard let left, let right else { return compare(left, right) }
            return order == .forward ? left.localizedStandardCompare(right) : right.localizedStandardCompare(left)
        }
        switch field {
        case .title: return compareText(lhs.title, rhs.title)
        case .artist: return compareText(lhs.info?.artist, rhs.info?.artist)
        case .album: return compareText(lhs.info?.album, rhs.info?.album)
        case .year: return compare(lhs.info?.releaseYear, rhs.info?.releaseYear)
        case .number: return compare(lhs.info?.trackNumber, rhs.info?.trackNumber)
        case .duration: return compare(lhs.info?.durationMS, rhs.info?.durationMS)
        case .plays: return compare(lhs.plays, rhs.plays)
        case .popularity: return compare(lhs.popularity?.score, rhs.popularity?.score)
        case .added: return compare(lhs.dateAdded, rhs.dateAdded)
        case .expires: return compare(lhs.entry.snoozedUntil, rhs.entry.snoozedUntil)
        }
    }
}

@MainActor @Observable
final class Workspace {
    private(set) var snapshot = Snapshot()
    private(set) var demo = false
    private(set) var loading = false
    private(set) var now = Date()
    private(set) var songs: [Song] = []
    private(set) var ratings: [TrackID: TrackPopularity] = [:]
    private(set) var store: LibraryStore?
    private(set) var source: Source = .all
    var tableMode = false {
        didSet { defaults.set(tableMode, forKey: workspaceKey + ".tableMode") }
    }
    var stage: ListeningStage = .library {
        didSet {
            if stage != .library, source == .search { spotify.pauseSearch() }
            if oldValue == .albums, stage != .albums { spotify.albums.cancel() }
            if oldValue == .discovery, stage != .discovery { trail.cancel() }
        }
    }
    private(set) var albumOrigin: ListeningStage = .library

    func showAlbums(artist: SpotifyArtist? = nil) {
        guard spotify.connected, !demo else { return }
        if stage != .albums { albumOrigin = stage }
        stage = .albums
        if let artist { spotify.albums.show(.appearsOn, artist: artist, in: spotify) }
    }

    var returnStage: ListeningStage { stage == .moments ? moments.origin : stage == .albums ? albumOrigin : .library }

    var following: Bool { stage == .nowPlaying }
    var offersPicks: Bool { demo || spotify.connected }
    var stageTitle: String { title(for: stage) }
    func title(for stage: ListeningStage) -> String {
        switch stage {
        case .library: title(source)
        case .nowPlaying: "Now Playing"
        case .picks: "Cadence Picks"
        case .albums: "Discover Albums"
        case .discovery: "Explore"
        case .moments: "Moments"
        }
    }
    var focusPlayback = 0

    func showPlayback() {
        stage = .nowPlaying
        focusPlayback += 1
        if player.adapter.capabilities.liveQueue, Date().timeIntervalSince(player.observedAt) > 6 {
            player.observe()
        }
    }
    private var pending: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    var sheet: Sheet? {
        didSet { if case .rule = sheet { tick() } }
    }
    var errorMessage: String?
    var reactionNotice: (id: UUID, message: String)?
    var selection: Set<UUID> = []
    var filter = "" { didSet { if oldValue != filter { refresh() } } }
    var sort: [ColumnSort] = [] {
        didSet {
            guard oldValue != sort else { return }
            let saved = source == .search && sort.first?.field == .popularity ? [] : sort
            defaults.set(try? JSONEncoder().encode(saved), forKey: sortKey)
            refresh()
        }
    }
    var inspector = false
    var focusSearch = 0
    var blendNextRequest = false
    var focusCommands = 0
    func startBlend() {
        blendNextRequest = true
        focusCommands += 1
    }
    var focusedEntry: Entry?
    var focusTable = 0
    var tableFocused = false
    let defaults: UserDefaults
    let directory: URL
    let sound: SoundLibrary
    var player = Player() {
        willSet { player.discardPendingSelection() }
    }
    var spotify = SpotifyBrowser()
    var connectOnLaunch = CommandLine.arguments.contains("--connect")

    init() {
        #if DEBUG
            if let root = ProcessInfo.processInfo.environment["CADENCE_TEST_ROOT"] {
                directory = URL(filePath: root, directoryHint: .isDirectory)
                sound = SoundLibrary(directory: directory, recoveryFolder: nil)
                defaults = UserDefaults(suiteName: "app.cadence.test." + directory.lastPathComponent)!
                return
            }
        #endif
        defaults = .standard
        directory = URL.applicationSupportDirectory.appending(path: "Cadence", directoryHint: .isDirectory)
        sound = SoundLibrary(directory: directory,
            recoveryFolder: URL.homeDirectory.appending(path: "Music/Cadence/Embeat", directoryHint: .isDirectory))
    }

    private var searchCacheURL: URL {
        #if DEBUG
            if ProcessInfo.processInfo.environment["CADENCE_TEST_ROOT"] != nil {
                return directory.appending(path: "Search.sqlite")
            }
        #endif
        return URL.cachesDirectory.appending(path: "app.cadence.organizer/Search.sqlite")
    }

    var library: Library { snapshot.library }
    var editable: Bool { snapshot.readOnlyReason == nil && store != nil && !loading }
    var selected: [Entry] { entries(for: selection) }
    var playlist: SmartPlaylist? {
        guard case .playlist(let id) = source else { return nil }
        return library.playlists.first { $0.id == id }
    }
    var single: Song? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return songs.first { $0.id == id }
    }
    var locations: [Source] {
        let local: [Source] = [.all, .untagged, .snoozed] + Reaction.allCases.map(Source.reaction)
        return local + library.playlists.map { .playlist($0.id) } + library.tags.map { .tag($0.id) } + spotify.sources
    }
    private var workspaceKey: String { demo ? "demo" : "personal" }
    private var sortKey: String { workspaceKey + ".sort." + titleKey }
    private var titleKey: String { (try? JSONEncoder().encode(source))?.base64EncodedString() ?? "all" }

    func start() async {
        guard store == nil, !loading else { return }
        await open(demo: defaults.bool(forKey: "demo") || CommandLine.arguments.contains("--demo"))
    }

    func open(demo requested: Bool) async {
        guard !loading, !spotify.signingIn else { return }
        loading = true
        defer { loading = false }
        await pending?.value
        do {
            let url = directory.appending(path: requested ? "Demo.sqlite" : "Library.sqlite")
            let newStore = try await LibraryStore.open(at: url, seed: requested ? Demo.library(at: Date()) : nil)
            var initial = await newStore.snapshot()
            let browser = SpotifyBrowser()
            if !requested, initial.readOnlyReason == nil {
                let hasProviderData =
                    initial.library.entries.contains { $0.provenance == .provider }
                    || initial.library.pins.contains(where: \.isProviderSource)
                if defaults.bool(forKey: "spotify-linked") || hasProviderData {
                    await browser.restore()
                    if let grant = browser.binding {
                        await browser.enableCache(at: searchCacheURL)
                        await browser.moments.open(url: momentURL, account: grant.accountID)
                    }
                    if browser.binding == nil && browser.setupError == nil {
                        if FileManager.default.fileExists(atPath: momentURL.path) {
                            try await MomentStore(at: momentURL).erase()
                        }
                        if hasProviderData { initial = try await newStore.disconnect() }
                        defaults.removeObject(forKey: "spotify-linked")
                    }
                }
            }
            timer?.cancel()
            try await moments.clear()
            spotify.clearContent()
            spotify = browser
            demo = requested
            if !demo { sound.start() }
            store = newStore
            defaults.set(demo, forKey: "demo")
            player = Player(demo: demo)
            snapshot = initial
            sheet = nil
            errorMessage = nil
            reactionNotice = nil
            inspector = defaults.bool(forKey: workspaceKey + ".inspector")
            tableMode = defaults.bool(forKey: workspaceKey + ".tableMode")
            let last = defaults.data(forKey: workspaceKey + ".view").flatMap {
                try? JSONDecoder().decode(Source.self, from: $0)
            }
            let fallback: Source = initial.library.entries.isEmpty && browser.sources.contains(.saved) ? .saved : .all
            let restored = last.flatMap { locations.contains($0) ? $0 : nil }
            if browser.connected {
                navigate(to: .search)
            } else {
                navigate(to: restored == .all && initial.library.entries.isEmpty ? fallback : restored ?? fallback)
            }
            tick()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func navigate(to next: Source) {
        guard locations.contains(next) else { return }
        stage = .library
        focusedEntry = nil
        spotify.reset()
        trail.deck = nil
        source = next
        defaults.set(try? JSONEncoder().encode(next), forKey: workspaceKey + ".view")
        filter = ""
        selection.removeAll()
        sort = defaults.data(forKey: sortKey).flatMap { try? JSONDecoder().decode([ColumnSort].self, from: $0) } ?? []
        refresh()
        focusTable += 1
        if next == .search { return }
        if next.isProviderSource {
            spotify.load(source: next)
        } else if spotify.connected {
            let missing = songs.lazy.filter { $0.info == nil && $0.entry.provenance == .provider }
            loadDetails(for: Set(missing.prefix(100).map(\.id)))
        }
    }

    func toggleInspector() {
        inspector.toggle()
        defaults.set(inspector, forKey: workspaceKey + ".inspector")
    }

    func title(_ location: Source) -> String {
        switch location {
        case .all: "All Tracks"
        case .untagged: "Untagged"
        case .snoozed: "Snoozed"
        case .reaction(let reaction): reaction.collection
        case .tag(let id): library.tags.first { $0.id == id }?.name ?? "Tag"
        case .playlist(let id): library.playlists.first { $0.id == id }?.name ?? "Smart Playlist"
        case .search: "Explore"
        case .saved: "Saved Tracks"
        case .playlists: "Playlists"
        }
    }

    func entries(for ids: Set<UUID>) -> [Entry] {
        songs.compactMap { ids.contains($0.id) ? $0.entry : nil }
    }

    func info(for id: TrackID) -> TrackInfo? {
        if demo { return Demo.info(for: id) }
        return spotify.info(id) ?? player.state.track.flatMap { $0.id == id ? $0 : nil }
    }

    func entry(for track: TrackInfo) -> Entry? {
        if let entry = library.entries.first(where: { $0.trackID == track.id }) { return entry }
        guard spotify.connected, !track.id.isDemo else { return nil }
        return spotify.results.first { $0.trackID == track.id } ?? Entry(trackID: track.id, provenance: .provider)
    }

    func react(_ reaction: Reaction, to entry: Entry) {
        guard canKeep(entry), entry.trackID.isDemo == demo else { return }
        let instant = Date()
        edit(
            { library in
                var value = entry
                value.addedAt = instant
                let existing = library.entries.first { $0.trackID == entry.trackID }
                library.setReaction(existing?.reaction == reaction ? nil : reaction, for: value)
            },
            then: {
                let updated = self.library.entries.first { $0.trackID == entry.trackID }?.reaction
                if updated == .love || updated == .pass { self.spotify.picks.remember(entry.trackID) }
                let message = updated.map { "Moved to \($0.collection)" } ?? "Reaction removed"
                self.reactionNotice = (UUID(), message)
            })
    }

    func refresh() {
        let tags = Dictionary(uniqueKeysWithValues: library.tags.map { ($0.id, $0) })
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries: [Entry]
        if source.isProviderSource {
            let known = Dictionary(uniqueKeysWithValues: library.entries.map { ($0.trackID, $0) })
            entries = spotify.results.map { known[$0.trackID] ?? $0 }
        } else {
            entries = library.results(for: source, at: now)
        }
        var rows = entries.compactMap { entry -> Song? in
            let details = info(for: entry.trackID)
            let row = Song(
                entry: entry, info: details,
                tags: entry.tagIDs.compactMap { tags[$0] }.sorted { $0.name < $1.name },
                snoozed: entry.isSnoozed(at: now), plays: library.playCounts?[entry.trackID],
                dateAdded: source.isProviderSource ? details?.sourceAddedAt : entry.addedAt,
                popularity: ratings[entry.trackID])
            return query.isEmpty || row.title.localizedCaseInsensitiveContains(query)
                || row.artist.localizedCaseInsensitiveContains(query)
                || row.info?.album?.localizedCaseInsensitiveContains(query) == true ? row : nil
        }
        if !sort.isEmpty { rows.sort(using: sort) }
        selection.formIntersection(rows.map(\.id))
        songs = rows
    }

    var popularityOrder: PopularityOrder {
        if exploring { return trail.current.order }
        guard sort.first?.field == .popularity else { return .relevance }
        return sort.first?.order == .reverse ? .popular : .rare
    }

    func orderByPopularity(_ value: PopularityOrder) {
        if exploring {
            trail.setOrder(value)
        } else {
            sort = value == .relevance ? [] : [ColumnSort(field: .popularity, order: value == .popular ? .reverse : .forward)]
        }
    }

    struct RatingRequest: Equatable {
        var tracks: [TrackID: TrackInfo?]
        var genre: String?
        var duration: DurationFilter = .any
        var filters = TrackFilters()
        var scores: [TrackID: Int] = [:]
    }

    // Use the underlying set instead of display order. Reranking never starts another lookup.
    var ratingRequest: RatingRequest? {
        guard sound.popularityReady, !demo, stage == .library || exploring else { return nil }
        if exploring {
            let page = trail.current
            return RatingRequest(
                tracks: Dictionary(page.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                genre: page.genre, duration: page.duration, filters: page.filters,
                scores: page.discovery?.sourceScores ?? [:])
        }
        if exploreHome {
            return RatingRequest(tracks: Dictionary(trail.home.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        guard source == .search || tableMode || popularityOrder != .relevance else { return nil }
        var request = RatingRequest(
            tracks: Dictionary(songs.map { ($0.entry.trackID, $0.info) }, uniquingKeysWith: { first, _ in first }))
        if source == .search {
            request.genre = spotify.searchResults?.detectedGenre
            request.duration = spotify.search.effectiveDuration
            request.filters = spotify.search.filters
            request.scores = spotify.searchResults?.discovery?.sourceScores ?? [:]
        }
        return request
    }

    func loadRatings(_ request: RatingRequest?) async {
        var result: [TrackID: TrackPopularity] = [:]
        if let request, !request.tracks.isEmpty {
            result = (try? await sound.ratings(
                request.tracks, genre: request.genre, duration: request.duration, filters: request.filters,
                sourceScores: request.scores)) ?? [:]
        }
        guard !Task.isCancelled, result != ratings else { return }
        ratings = result
        if stage == .library { refresh() }
    }

    func tick() {
        timer?.cancel()
        now = Date()
        refresh()
        guard let boundary = library.nextBoundary(after: now) else { return }
        let interval = max(0.001, min(boundary.timeIntervalSince(now), 31_536_000))
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            self?.tick()
        }
    }

    func perform(
        _ action: @escaping @Sendable (LibraryStore) async throws -> Snapshot,
        then: @escaping @MainActor () -> Void = {}
    ) {
        guard editable, let store else { return }
        let previous = pending
        pending = Task { [weak self] in
            await previous?.value
            guard let self, store === self.store else { return }
            do {
                snapshot = try await action(store)
                reactionNotice = nil
                if !locations.contains(source) { navigate(to: .all) }
                tick()
                then()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func edit(
        _ mutate: @escaping @Sendable (inout Library) throws -> Void,
        then: @escaping @MainActor () -> Void = {}
    ) {
        perform({ try await $0.edit(mutate) }, then: then)
    }

    func undo() { perform { try await $0.undo() } }
    func redo() { perform { try await $0.redo() } }

    func togglePin(_ location: Source) {
        edit { library in
            if library.pins.contains(location) {
                library.pins.removeAll { $0 == location }
            } else {
                library.pins.append(location)
            }
        }
    }

    func movePins(_ indices: IndexSet, to index: Int) {
        var order = library.pins
        order.move(fromOffsets: indices, toOffset: index)
        edit { [order] in $0.pins = order }
    }

    func newPlaylist() {
        guard editable else { return }
        var conditions: [Rule] = []
        switch source {
        case .untagged: conditions.append(.untagged)
        case .snoozed: conditions.append(.snoozed(true))
        case .tag(let id): conditions.append(.tagsAll([id]))
        case .playlist: if let playlist { conditions.append(playlist.rule) }
        default: break
        }
        if !filter.cleanedName.isEmpty { conditions.append(.contains(filter)) }
        if conditions.isEmpty { conditions.append(library.tags.isEmpty ? .allTracks : .tagsAll([])) }
        let draft = SmartPlaylist(
            name: "", rule: .all(conditions), includeSnoozed: playlist?.includeSnoozed ?? false,
            sort: playlist?.sort ?? [.init(field: .addedAt, direction: .desc)], limit: playlist?.limit)
        sheet = .rule(draft, new: true)
    }

    func save(_ playlist: SmartPlaylist, pinned: Bool) {
        let target = Source.playlist(playlist.id)
        edit(
            { library in
                library.upsert(playlist)
                if !pinned {
                    library.pins.removeAll { $0 == target }
                } else if !library.pins.contains(target) {
                    library.pins.append(target)
                }
            }, then: { self.navigate(to: target) })
    }

    func importTracks(_ entries: [Entry]) {
        guard !demo else { return }
        let tracks = Set(entries.map(\.trackID))
        edit(
            { $0.add(entries) },
            then: {
                self.navigate(to: .all)
                self.selection = Set(self.library.entries.filter { tracks.contains($0.trackID) }.map(\.id))
            })
    }

    func changeTags(_ entries: [Entry], adding: [Tag], removing: Set<UUID>) {
        let ids = Set(entries.map(\.trackID))
        let instant = Date()
        edit { library in
            if !adding.isEmpty {
                library.add(
                    entries.map { entry in
                        var value = entry
                        value.addedAt = instant
                        return value
                    })
            }
            for tag in adding where !library.tags.contains(where: { $0.id == tag.id }) { library.tags.append(tag) }
            for i in library.entries.indices where ids.contains(library.entries[i].trackID) {
                library.entries[i].tagIDs.subtract(removing)
                library.entries[i].tagIDs.formUnion(adding.map(\.id))
            }
        }
    }

    func rename(_ id: UUID, to label: String) {
        edit { library in
            if let i = library.entries.firstIndex(where: { $0.id == id }) {
                library.entries[i].label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    func snooze(_ ids: Set<UUID>, until date: Date?) {
        edit { library in
            for i in library.entries.indices where ids.contains(library.entries[i].id) {
                library.entries[i].snoozedUntil = date
            }
        }
    }

    func remove(_ ids: Set<UUID>) {
        edit { $0.entries.removeAll { ids.contains($0.id) } }
    }

    func connect(clientID: String, port: UInt16, features: Set<SpotifyFeature>) async {
        guard !demo, editable, !spotify.signingIn else { return }
        defaults.set(clientID.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "spotify-client-id")
        spotify.setupError = nil
        spotify.signingIn = true
        defer { spotify.signingIn = false }
        do {
            let prior = try await spotify.client.storedConnection()
            if prior == nil,
                library.entries.contains(where: { $0.provenance == .provider })
                    || library.pins.contains(where: \.isProviderSource)
            {
                throw LibraryError("Disconnect the previous library before linking a new account.")
            }
            let grant = try await spotify.client.connect(clientID: clientID, port: port, features: features)
            defaults.set(true, forKey: "spotify-linked")
            try await moments.clear()
            await moments.open(url: momentURL, account: grant.accountID)
            spotify.clearContent()
            spotify.binding = grant
            await spotify.enableCache(at: searchCacheURL)
            spotify.connected = true
            if !player.onDesktop { player = Player() }
            navigate(to: .search)
        } catch is CancellationError {
        } catch { spotify.setupError = error.localizedDescription }
    }

    func disconnect() async {
        guard !demo, editable, let store, !spotify.signingIn else { return }
        loading = true
        defer { loading = false }
        await pending?.value
        do {
            try await moments.clear(erasing: momentURL)
            snapshot = try await store.disconnect()
            spotify.clearContent()
            spotify.connected = false
            player = Player()
            navigate(to: .all)
            tick()
            try await spotify.client.disconnect()
            defaults.removeObject(forKey: "spotify-linked")
            defaults.removeObject(forKey: "spotify-client-id")
            defaults.removeObject(forKey: "personal.preferConnect")
            spotify = SpotifyBrowser()
        } catch { spotify.setupError = error.localizedDescription }
    }

    func eraseLocalData() async -> String {
        guard editable, let store else { return "This library is read-only." }
        loading = true
        defer { loading = false }
        await pending?.value
        do {
            if demo {
                snapshot = try await store.resetDemo(to: Demo.library(at: Date()))
            } else {
                try await spotify.client.clearSearchCache()
                try await moments.clear(erasing: momentURL)
                if let account = spotify.binding?.accountID { await moments.open(url: momentURL, account: account) }
                snapshot = try await store.erase()
            }
            player = Player(demo: demo)
            spotify.clearContent()
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(workspaceKey + ".") {
                defaults.removeObject(forKey: key)
            }
            tableMode = false
            navigate(to: .all)
            tick()
            return demo ? "Demo library reset." : "Local data erased."
        } catch { return error.localizedDescription }
    }
}
