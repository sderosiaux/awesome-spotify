import Domain
import Observation
import Spotify
import SwiftUI

enum AlbumShelf: String, CaseIterable {
    case newReleases = "New Releases"
    case hiddenGems = "Hidden Gems"
    case appearsOn = "Appears On"
}

/// Album browsing has its own cursor so a track search and its current selection survive the trip.
@MainActor @Observable
final class AlbumBrowser {
    private(set) var shelf: AlbumShelf = .newReleases
    private(set) var artist: SpotifyArtist?
    private(set) var text = ""
    private(set) var releases: [SpotifyAlbum] = []
    private(set) var genreSearch: TrackSearchResults?
    private(set) var intelligence: SearchIntelligence?
    private(set) var artists: [SpotifyArtist] = []
    private(set) var offset = 0
    private(set) var next: Int?
    private(set) var previous: [Int] = []
    private(set) var loading = false
    private(set) var issue: String?
    private(set) var selected: SpotifyAlbum?
    private(set) var showingTracks = false
    private(set) var tracks: [TrackInfo] = []
    private(set) var nextTrack: Int?
    private(set) var loadingTracks = false
    private(set) var trackIssue: String?
    private var loaded = false
    private var work: Task<Void, Never>?

    var choosingArtist: Bool { shelf == .appearsOn && artist == nil }

    func cancel() {
        work?.cancel()
        work = nil
        loading = false
        loadingTracks = false
    }

    func startIfNeeded(in browser: SpotifyBrowser) {
        if !loaded && !loading { reload(in: browser) }
    }

    func show(_ next: AlbumShelf, artist: SpotifyArtist? = nil, in browser: SpotifyBrowser) {
        if next == .appearsOn || shelf == .appearsOn || genreSearch != nil { text = "" }
        self.artist = artist
        shelf = next
        resetPage(in: browser)
    }

    func showNewReleases(matching query: String, in browser: SpotifyBrowser) {
        shelf = .newReleases
        artist = nil
        text = query
        resetPage(in: browser)
    }

    func search(_ term: String, in browser: SpotifyBrowser) {
        guard text != term else { return }
        text = term
        resetPage(in: browser)
    }

    private func resetPage(in browser: SpotifyBrowser) {
        offset = 0
        previous = []
        reload(in: browser)
    }

    func turnPage(forward: Bool, in browser: SpotifyBrowser) {
        if forward {
            guard let next else { return }
            previous.append(offset)
            offset = next
        } else {
            guard let prior = previous.popLast() else { return }
            offset = prior
        }
        reload(in: browser)
    }

    func reload(in browser: SpotifyBrowser) {
        cancel()
        issue = nil
        clearResults()
        guard browser.connected else { return }
        if choosingArtist && text.cleanedName.isEmpty {
            loaded = true
            return
        }
        loaded = false
        loading = true
        work = Task { [weak self, weak browser, shelf, text, artist, offset] in
            guard let self, let browser else { return }
            do {
                try Task.checkCancellation()
                if shelf == .newReleases {
                    let prepared = try await TrackSearch(text: text).interpreted(by: browser.interpreter)
                    try Task.checkCancellation()
                    intelligence = prepared.intelligence
                    if let search = TrackSearchResults(newReleases: prepared) {
                        loaded = true
                        loading = false
                        genreSearch = search
                        if let error = search.request.validationIssue {
                            issue = error
                        } else {
                            continueGenreSearch(in: browser)
                        }
                        return
                    }
                }
                let client = browser.client
                if shelf == .appearsOn && artist == nil {
                    let page = try await client.artists(text, offset: offset)
                    try Task.checkCancellation()
                    var seen = Set<String>()
                    artists = page.items.filter { seen.insert($0.id).inserted }
                    next = page.nextOffset
                } else {
                    let page: SpotifyPage<SpotifyAlbum>
                    if let artist {
                        page = try await client.appearances(of: artist, offset: offset)
                    } else {
                        let tag: AlbumTag = shelf == .newReleases ? .newReleases : .hiddenGems
                        page = try await client.albums(tag, text: text, offset: offset)
                    }
                    try Task.checkCancellation()
                    var seen = Set<String>()
                    releases = page.items.filter { seen.insert($0.id).inserted }
                    next = page.nextOffset
                }
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            loading = false
            loaded = true
        }
    }

    func continueGenreSearch(in browser: SpotifyBrowser) {
        guard browser.connected, !loading, let initial = genreSearch, initial.canContinue,
            initial.request.validationIssue == nil
        else { return }
        loading = true
        issue = nil
        work = Task { [weak self, client = browser.client] in
            do {
                try await client.browseTracks(initial) { [weak self] update in
                    guard let self, !Task.isCancelled, genreSearch?.request == update.request else { return }
                    genreSearch = update
                    if releases.count != update.releases.count { releases = update.releases }
                }
                try Task.checkCancellation()
            } catch {
                guard !Task.isCancelled else { return }
                self?.issue = error.localizedDescription
            }
            self?.loading = false
        }
    }

    private func clearResults() {
        releases = []
        genreSearch = nil
        intelligence = nil
        artists = []
        next = nil
        selected = nil
        tracks = []
        nextTrack = nil
        trackIssue = nil
        showingTracks = false
    }

    func closeTracks() {
        guard showingTracks else { return }
        cancel()
        showingTracks = false
        trackIssue = nil
    }

    enum Selection {
        case browse, play, skipIntro

        static var coverClick: Self { NSEvent.modifierFlags.contains(.option) ? .skipIntro : .play }
    }

    func select(_ album: SpotifyAlbum, action: Selection, model: Workspace) {
        guard model.spotify.connected, releases.contains(where: { $0.id == album.id }) else { return }
        if selected?.id != album.id {
            selected = album
            tracks = []
            nextTrack = 0
        }
        if action != .browse, let track = genreSearch?.highlight(for: album) {
            // A compilation may open on a completely different genre. The search hit is already playable.
            model.spotify.cache([track])
            model.playOrPause(track.id, info: track, skipIntro: action == .skipIntro)
            return
        }
        cancel()
        showingTracks = action == .browse
        trackIssue = nil
        if !tracks.isEmpty {
            if action != .browse { playFirst(in: model, action: action) }
        } else if nextTrack != nil {
            loadTracks(model, action: action)
        } else {
            showingTracks = true
        }
    }

    func loadTracks(_ model: Workspace, action: Selection = .browse) {
        guard let album = selected, let start = nextTrack, !loadingTracks else { return }
        cancel()
        loadingTracks = true
        trackIssue = nil
        let browser = model.spotify
        work = Task { [weak self, weak model, artist] in
            guard let self, let model else { return }
            do {
                var position = start
                // Look beyond the first 50 tracks for a guest credit. Stop on the first useful page.
                while true {
                    try Task.checkCancellation()
                    let page = try await browser.client.albumTracks(album, featuring: artist, offset: position)
                    try Task.checkCancellation()
                    guard browser === model.spotify, browser.albums === self, browser.connected,
                        model.stage == .albums
                    else { return }
                    nextTrack = page.items.isEmpty && page.skipped == 0 ? nil : page.nextOffset
                    var seen = Set(tracks.map(\.id))
                    let additions = page.items.filter { seen.insert($0.id).inserted }
                    if !additions.isEmpty {
                        tracks.append(contentsOf: additions)
                        browser.cache(additions)
                        model.refresh()
                        if action != .browse { playFirst(in: model, action: action) }
                        break
                    }
                    guard let nextTrack else {
                        if tracks.isEmpty { showingTracks = true }
                        break
                    }
                    position = nextTrack
                    try await Task.sleep(for: .milliseconds(150))
                }
            } catch {
                guard !Task.isCancelled else { return }
                trackIssue = error.localizedDescription
            }
            loadingTracks = false
        }
    }

    private func playFirst(in model: Workspace, action: Selection) {
        guard let first = tracks.first else { return }
        model.playOrPause(first.id, info: first, skipIntro: action == .skipIntro)
    }
}

struct ArtistAppearances: View {
    let model: Workspace
    let credits: [ArtistCredit]
    var compact: Bool?

    private var artists: [SpotifyArtist] {
        var seen = Set<String>()
        return credits.compactMap { SpotifyArtist($0) }.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        if let compact {
            action
                .buttonStyle(PressStyle(compact: true))
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .labelStyle(AdaptiveLabelStyle(compact: compact)).fixedSize()
                .help("Explore releases featuring this artist")
        } else {
            action
        }
    }

    @ViewBuilder private var action: some View {
        let options = artists
        if options.count == 1, let first = options.first {
            Button("Appears On", systemImage: "person.2") { model.showAlbums(artist: first) }
        } else if !options.isEmpty {
            Menu("Appears On", systemImage: "person.2") {
                ForEach(options) { artist in
                    Button(artist.name) { model.showAlbums(artist: artist) }
                }
            }
        }
    }
}

struct AlbumDiscoveryView: View {
    let model: Workspace
    private var browser: SpotifyBrowser { model.spotify }
    private var albums: AlbumBrowser { browser.albums }
    @State private var scrollID: String?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let margin = max(16, min(42, width * 0.038))
            let available = width - 2 * margin
            VStack(spacing: 0) {
                if albums.showingTracks, let release = albums.selected {
                    AlbumDetail(model: model, album: release, width: available)
                        .onExitCommand { albums.closeTracks() }
                } else {
                    controls(width: available)
                        .padding(.top, 18).padding(.bottom, 14)
                    if albums.loading && albums.releases.isEmpty {
                        ProgressView(albums.choosingArtist ? "Finding artists…" : "Finding albums…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let issue = albums.issue, albums.releases.isEmpty {
                        ContentUnavailableView {
                            Label("Search paused", systemImage: "exclamationmark.circle")
                        } description: {
                            Text(issue)
                        } actions: {
                            if albums.genreSearch == nil {
                                Button("Try Again") { albums.reload(in: browser) }
                            } else {
                                Button("Clear Search") { albums.search("", in: browser) }
                            }
                        }
                    } else if albums.choosingArtist {
                        artistList
                    } else if albums.releases.isEmpty {
                        ContentUnavailableView {
                            Label(
                                albums.genreSearch?.canContinue == true ? "Search paused" : "No releases here",
                                systemImage: "opticaldisc")
                        } description: {
                            if let search = albums.genreSearch {
                                Text(
                                    search.canContinue
                                        ? "Resume to check more tracks."
                                        : "No releases from the last 14 days in these Spotify results. Try a broader genre."
                                )
                            } else {
                                Text(
                                    albums.artist == nil
                                        ? "Try a different artist or album title." : "Try a different artist.")
                            }
                        } actions: {
                            if let genre = albums.genreSearch?.broaderGenre {
                                Button("Explore \(genre)") { albums.showNewReleases(matching: genre, in: browser) }
                            }
                            if albums.next != nil {
                                Button("Next Page") { albums.turnPage(forward: true, in: browser) }
                            }
                            if albums.artist != nil {
                                Button("Choose Artist") { albums.show(.appearsOn, in: browser) }
                            } else if !albums.text.isEmpty {
                                Button("Clear Search") { albums.search("", in: browser) }
                            }
                        }
                    } else {
                        if let issue = albums.issue {
                            Label(issue, systemImage: "exclamationmark.circle")
                                .font(.callout).foregroundStyle(Ink.quiet).padding(.bottom, 9)
                        }
                        if let error = albums.trackIssue {
                            HStack {
                                Label(error, systemImage: "exclamationmark.circle")
                                    .font(.callout).foregroundStyle(Ink.quiet)
                                Spacer()
                                Button("View Tracks") {
                                    if let album = albums.selected { albums.select(album, action: .browse, model: model) }
                                }
                            }.padding(.bottom, 9)
                        }
                        gallery(width: available)
                    }
                }
            }
            .padding(.horizontal, margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(alignment: .top) { ListeningBackdrop().frame(height: 285) }
        .background(Ink.paper)
        .foregroundStyle(Ink.type)
        .onAppear { albums.startIfNeeded(in: browser) }
    }

    private var description: String {
        switch albums.shelf {
        case .newReleases: "Last 14 days"
        case .hiddenGems: "Albums in the lowest 10% of popularity on Spotify."
        case .appearsOn:
            albums.artist.map { "Only tracks that credit \($0.name) will play." }
                ?? "Pick an artist to find their guest spots, remixes and compilations."
        }
    }

    @ViewBuilder private func searchProgress(_ results: TrackSearchResults) -> some View {
        if results.examined > 0 {
            Text("\(results.examined) checked")
                .monospacedDigit().font(.caption).foregroundStyle(Ink.quiet).lineLimit(1)
                .help("\(results.matches) releases in the last 14 days")
        }
        if albums.loading {
            Button("Stop", systemImage: "stop.fill") { albums.cancel() }.fixedSize()
        } else if results.canContinue && results.request.validationIssue == nil {
            Button(results.reachedTarget ? "+\(TrackSearchResults.batchSize)" : "Resume") {
                albums.continueGenreSearch(in: browser)
            }.fixedSize().buttonStyle(PressStyle(selected: true, compact: true))
        }
    }

    private func controls(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker(
                    "Browse albums",
                    selection: Binding(
                        get: { albums.shelf },
                        set: { if $0 != albums.shelf { albums.show($0, in: browser) } }
                    )
                ) {
                    ForEach(AlbumShelf.allCases, id: \.self) { shelf in
                        Text(shelf.rawValue).tag(shelf)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 364)
                Spacer(minLength: 0)
                if width > 405 {
                    SpotifyCredit(destination: albums.artist?.url)
                }
            }
            HStack(spacing: 12) {
                if let artist = albums.artist {
                    Button {
                        albums.show(.appearsOn, in: browser)
                    } label: {
                        Label(artist.name, systemImage: "chevron.left").lineLimit(1)
                    }
                    .buttonStyle(PressStyle(compact: true)).help("Choose another artist")
                    Link("Open artist in Spotify", destination: artist.url)
                        .font(.callout).lineLimit(1)
                } else if albums.shelf == .newReleases {
                    if let note = albums.genreSearch?.interpretation {
                        Text(note).font(.callout.weight(.medium)).lineLimit(1).foregroundStyle(Ink.quiet)
                    } else if !albums.text.cleanedName.isEmpty, !albums.loading {
                        Button("Use as genre") {
                            let genre = albums.text.replacingOccurrences(of: "\"", with: "").cleanedName
                            albums.showNewReleases(matching: "genre:\"\(genre)\"", in: browser)
                        }.buttonStyle(.link)
                    }
                }
                if albums.artist == nil && (width > 550 || albums.genreSearch == nil) {
                    Text(description).font(.callout).foregroundStyle(Ink.quiet).lineLimit(2)
                }
                Spacer(minLength: 0)
                if let results = albums.genreSearch {
                    searchProgress(results)
                } else if !albums.previous.isEmpty || albums.next != nil {
                    Button("Previous Page", systemImage: "chevron.left") { albums.turnPage(forward: false, in: browser) }
                        .disabled(albums.previous.isEmpty).labelStyle(.iconOnly)
                    Text("Page \(albums.previous.count + 1)").font(.callout).monospacedDigit().fixedSize()
                    Button("Next Page", systemImage: "chevron.right") { albums.turnPage(forward: true, in: browser) }
                        .disabled(albums.next == nil).labelStyle(.iconOnly)
                }
                if !albums.choosingArtist || !albums.text.isEmpty {
                    Button("Reload", systemImage: "arrow.clockwise") { albums.reload(in: browser) }
                        .labelStyle(.iconOnly).disabled(albums.loading)
                }
            }.buttonStyle(PressStyle(compact: true))
            if width <= 405 { SpotifyCredit(destination: albums.artist?.url) }
        }
    }

    @ViewBuilder private var artistList: some View {
        let suggestions = (model.player.state.track ?? model.single?.info)?.credits.compactMap { SpotifyArtist($0) } ?? []
        let initial = albums.text.cleanedName.isEmpty
        let people = initial ? suggestions : albums.artists
        if people.isEmpty {
            ContentUnavailableView(
                initial ? "Search for an artist" : "No artists found", systemImage: "person.2",
                description: Text(
                    initial ? "You can also choose Appears On beside an artist in Listen." : "Try a different spelling."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if initial { Text("From this track").font(.headline) }
                    ForEach(people) { person in
                        HStack(spacing: 12) {
                            Button {
                                albums.show(.appearsOn, artist: person, in: browser)
                            } label: {
                                HStack(spacing: 12) {
                                    if person.artwork != nil {
                                        Sleeve(browser: browser, playlistArt: person.artwork, size: 46)
                                    } else {
                                        Image(systemName: "person.fill").frame(width: 46, height: 46).foregroundStyle(
                                            Ink.quiet)
                                    }
                                    Text(person.name).font(.headline).lineLimit(1)
                                    Image(systemName: "chevron.right").font(.caption)
                                    Spacer()
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Link("Open in Spotify", destination: person.url).font(.callout)
                        }
                        Divider()
                    }
                }.padding(.bottom, 18)
            }
        }
    }

    private func gallery(width: CGFloat) -> some View {
        let gap: CGFloat = 18
        let columns = max(2, Int((width + gap) / 174))
        let size = max(80, floor((width - CGFloat(columns - 1) * gap) / CGFloat(columns)))
        return ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(size), spacing: gap, alignment: .topLeading), count: columns),
                alignment: .leading, spacing: 22
            ) {
                ForEach(albums.releases) { release in
                    AlbumTile(model: model, album: release, size: size)
                }
            }
            .scrollTargetLayout().padding(8)
        }
        .padding(.horizontal, -8)
        .scrollPosition(id: $scrollID, anchor: .top)
    }
}

private struct AlbumTile: View {
    let model: Workspace
    let album: SpotifyAlbum
    let size: CGFloat
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var albums: AlbumBrowser { model.spotify.albums }
    private var selected: Bool { album.id == albums.selected?.id }
    private var artist: String { album.artists.map(\.name).joined(separator: ", ") }
    private var match: TrackInfo? { albums.genreSearch?.highlight(for: album) }
    private var active: Bool {
        if let match { return match.id == model.player.state.track?.id }
        return selected && albums.tracks.first?.id == model.player.state.track?.id && model.player.state.track != nil
    }
    private var action: String {
        if active && model.player.state.isPlaying { return "Pause" }
        if let match { return "Play \(match.title)" }
        return albums.artist.map { "Play first track featuring \($0.name)" } ?? "Play first track"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                albums.select(album, action: .coverClick, model: model)
            } label: {
                Sleeve(browser: model.spotify, playlistArt: album.artwork, size: size)
                    .shadow(color: Ink.shadow.opacity(hover ? 0.85 : 0.42), radius: hover ? 8 : 4, y: 3)
                    .background {
                        if hover || selected {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Ink.action.opacity(selected ? 1 : 0.6), lineWidth: 2).padding(-4)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { hover = $0 }
            .help(
                "\(action) · \(album.name)"
                    + (model.spotify.hasPlayback ? "\n⌥-click to start at 2:00 on longer tracks" : "")
            )
            .accessibilityLabel("\(action) from \(album.name)")
            .padding(.bottom, 4)
            Button {
                albums.select(album, action: .browse, model: model)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        if selected && albums.loadingTracks {
                            ProgressView().controlSize(.mini)
                        } else if active || hover {
                            Image(systemName: active && model.player.state.isPlaying ? "waveform" : "play.fill")
                                .font(.caption).foregroundStyle(Ink.action)
                        }
                        Text(album.name).font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(selected ? Ink.action : Ink.type).lineLimit(1)
                    }
                    Text(artist.isEmpty ? match?.artist ?? "" : artist).font(.callout).foregroundStyle(Ink.quiet).lineLimit(
                        1)
                }.frame(width: size, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Browse tracks on \(album.name)\n\(artist)")
                .accessibilityLabel("Browse tracks on \(album.name) by \(artist)")
            HStack(spacing: 5) {
                Text(
                    [album.releaseDate, album.totalTracks.map { $0 == 1 ? "1 track" : "\($0) tracks" }]
                        .compactMap { $0 }.joined(separator: " · ")
                )
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.86)
                Spacer(minLength: 0)
                Link(destination: album.url) { Image(systemName: "arrow.up.right") }
                    .help("Open album in Spotify").accessibilityLabel("Open \(album.name) in Spotify")
            }.font(.caption).foregroundStyle(Ink.quiet)
        }
        .frame(width: size, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hover)
        .contextMenu {
            Button(action, systemImage: "play.fill") { albums.select(album, action: .play, model: model) }
            Button("View Tracks", systemImage: "music.note.list") { albums.select(album, action: .browse, model: model) }
            ArtistAppearances(model: model, credits: album.artists)
            Link("Open in Spotify", destination: album.url)
        }
    }
}

private struct AlbumDetail: View {
    let model: Workspace
    let album: SpotifyAlbum
    let width: CGFloat
    private var albums: AlbumBrowser { model.spotify.albums }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(albums.shelf.rawValue, systemImage: "chevron.left", action: albums.closeTracks)
                    .buttonStyle(PressStyle(compact: true)).help("Back to albums")
                Spacer()
                SpotifyCredit(destination: album.url)
            }.padding(.vertical, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header.padding(.vertical, 12)
                    if let message = albums.trackIssue {
                        Label(message, systemImage: "exclamationmark.circle").foregroundStyle(Ink.quiet)
                    }
                    ForEach(albums.tracks) { track in
                        AlbumTrackRow(model: model, song: model.song(for: track), track: track, width: width)
                        Divider()
                    }
                    if albums.loadingTracks {
                        ProgressView("Finding tracks…").frame(maxWidth: .infinity).padding()
                    } else if albums.nextTrack != nil {
                        Button(
                            albums.trackIssue != nil ? "Retry" : albums.tracks.isEmpty ? "Load Tracks" : "Load More Tracks"
                        ) {
                            albums.loadTracks(model)
                        }
                        .buttonStyle(PressStyle(compact: true))
                    } else if albums.tracks.isEmpty {
                        ContentUnavailableView {
                            Label("No playable tracks", systemImage: "music.note")
                        } description: {
                            Text(
                                albums.artist.map { "Spotify returned no playable tracks crediting \($0.name)." }
                                    ?? "Try a different release or open this album in Spotify.")
                        } actions: {
                            Button("Back to Albums", action: albums.closeTracks)
                            Link("Open in Spotify", destination: album.url)
                        }
                    }
                }
                .padding(.bottom, 20)
            }
        }
    }

    private var header: some View {
        let size = min(174, max(92, width * 0.23))
        let match = albums.genreSearch?.highlight(for: album)
        let playable = match ?? albums.tracks.first
        return HStack(spacing: 24) {
            Button {
                if let playable { model.playOrPause(playable.id, info: playable) }
            } label: {
                Sleeve(browser: model.spotify, playlistArt: album.artwork, size: size)
                    .shadow(color: Ink.shadow, radius: 9, y: 6)
            }
            .buttonStyle(.plain).disabled(playable == nil)
            .accessibilityLabel("Play or pause \(playable?.title ?? album.name)")
            .help("Play or pause \(playable?.title ?? album.name)")
            VStack(alignment: .leading, spacing: 7) {
                Text(album.name).font(.system(size: min(34, max(21, width * 0.045)), weight: .bold))
                    .lineLimit(2).minimumScaleFactor(0.8).help(album.name)
                Text(album.artists.map(\.name).joined(separator: ", ")).font(.headline).lineLimit(2)
                if let match {
                    Label(match.title, systemImage: "music.note").foregroundStyle(Ink.action)
                        .font(.callout.weight(.medium)).lineLimit(1).help("The cover plays \(match.title)")
                } else if let artist = albums.artist {
                    Label("Tracks featuring \(artist.name)", systemImage: "person.2").foregroundStyle(Ink.action)
                        .font(.callout.weight(.medium))
                } else if let date = album.releaseDate {
                    Text(date).font(.callout).monospacedDigit().foregroundStyle(Ink.quiet)
                }
                HStack {
                    if !albums.tracks.isEmpty {
                        if albums.tracks.count > 1 && model.player.adapter.capabilities.selectionLimit > 1 {
                            Button(albums.nextTrack == nil ? "Play All" : "Play Loaded", systemImage: "play.fill") {
                                model.player.playAll(albums.tracks.map(model.song), startingAt: nil)
                            }.buttonStyle(PressStyle(prominent: true)).disabled(model.player.busy)
                        } else if let track = playable {
                            Button("Play", systemImage: "play.fill") { model.play(track.id) }
                                .buttonStyle(PressStyle(prominent: true))
                        }
                    }
                    ArtistAppearances(model: model, credits: album.artists, compact: width < 540)
                }.padding(.top, 4)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AlbumTrackRow: View {
    let model: Workspace
    let song: Song
    let track: TrackInfo
    let width: CGFloat
    @State private var hover = false
    private var playing: Bool { model.player.state.track?.id == track.id && model.player.state.isPlaying }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                model.playOrPause(track.id, info: track)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 18)
                        .foregroundStyle(hover || playing ? Ink.action : Ink.quiet)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.body.weight(.semibold))
                            .foregroundStyle(playing || hover ? Ink.action : Ink.type)
                        Text(track.artist).font(.callout).foregroundStyle(Ink.quiet)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                    Text(track.durationText ?? "").monospacedDigit().font(.callout).foregroundStyle(Ink.quiet)
                }.frame(minHeight: 36).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("\(playing ? "Pause" : "Play") \(track.title)")
                .help("\(track.title)\n\(track.artist)").onHover { hover = $0 }
            if width >= 600, model.canSkipIntro(track) {
                Button("2:00", systemImage: "forward.end.fill") {
                    model.play(track.id, positionMS: TrackStart.skipIntroMS)
                }.buttonStyle(PressStyle(compact: true)).help("Play at 2:00")
            }
            if width >= 410 {
                ReactionButtons(model: model, entry: song.entry, compact: true)
            }
            Menu {
                if width < 410 {
                    ForEach(Reaction.allCases, id: \.self) { reaction in
                        Button(reaction.verb, systemImage: reaction.icon) { model.react(reaction, to: song.entry) }
                            .disabled(!model.canKeep(song.entry))
                    }
                    Divider()
                }
                TrackOptions(model: model, song: song)
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Track actions")
        }.contextMenu { TrackOptions(model: model, song: song) }
    }
}
