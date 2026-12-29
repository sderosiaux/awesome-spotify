import Domain
import Spotify
import SwiftUI

struct ListeningView: View {
    @Bindable var model: Workspace
    @State private var filter: ListeningFilter = .explore
    @State private var previousFilter: ListeningFilter = .explore
    @State private var branch: Exploration?
    @State private var seed: TrackInfo?
    @State private var lastIndex = 0
    @State private var readAt: Date?
    @State private var results: [TrackInfo] = []
    @State private var preview: TrackID?
    @State private var fetching = false
    @State private var problem: String?
    @State private var attempt = 0
    @State private var picksRequest = 0
    @State private var pickFocus: TrackID?
    @State private var leading: TrackID?
    @FocusState private var focused: Bool

    private var player: Player { model.player }
    private var picks: PickSession { model.spotify.picks }
    private var exploring: Bool { model.exploring && branch == nil }
    private var home: Bool { model.exploreHome && branch == nil }
    private var catalog: Bool { model.stage == .picks && branch == nil }
    private var picking: Bool { catalog || (showFilter && filter == .picks) }
    private var showFilter: Bool {
        if branch != nil { return true }
        if home { return false }
        if model.stage != .library || model.source == .snoozed { return false }
        if case .reaction = model.source { return false }
        return true
    }

    private var original: Song? {
        if model.following { return player.state.track.map(model.song) }
        return model.single ?? model.songs.first
    }

    private func adjusted(_ songs: [Song], mix: DiscoveryBatch?, focus: TrackID?) -> [Song] {
        if model.popularityOrder != .relevance {
            let order = model.popularityOrder
            return songs.sorted { TrackPopularity.precedes($0.popularity, $1.popularity, order: order) }
        }
        guard let mix else { return songs }
        let votes = Dictionary(uniqueKeysWithValues: songs.compactMap { song in
            song.entry.reaction.map { (song.entry.trackID, $0) }
        })
        guard !votes.isEmpty else { return songs }
        let order = mix.order(votes: votes, keeping: focus)
        let positions = Dictionary(uniqueKeysWithValues: zip(order, order.indices))
        return songs.sorted { positions[$0.entry.trackID, default: .max] < positions[$1.entry.trackID, default: .max] }
    }

    private var page: (songs: [Song], reasons: [TrackID: String]) {
        if model.following && branch == nil { return ([], [:]) }
        if home {
            let rows = adjusted(model.trail.home.map(model.song), mix: nil, focus: preview)
            return (rows.filter(ListeningFilter.explore.includes), [:])
        }
        if exploring {
            let page = model.trail.current
            let rows = adjusted(page.tracks.map(model.song), mix: page.discovery, focus: preview ?? page.focus)
            return (rows.filter(ListeningFilter.explore.includes), page.reasons)
        }
        let candidates: [Song]
        if catalog {
            candidates =
                model.demo
                ? model.library.entries.compactMap { model.info(for: $0.trackID) }.map(model.song)
                : picks.batch.map(model.song)
        } else {
            candidates = branch == nil ? model.songs : results.map(model.song)
        }
        if picking {
            let rules = model.pickRules
            let rows = Dictionary(uniqueKeysWithValues: candidates.map { ($0.entry.trackID, $0) })
            let matches = rules.rank(candidates.compactMap(\.info))
            var reasons: [TrackID: String] = [:]
            for match in matches { reasons[match.track.id] = match.reason }
            let unknown = candidates.filter { $0.info == nil && ListeningFilter.picks.includes($0) }
            return (matches.compactMap { rows[$0.track.id] } + unknown, reasons)
        }
        if branch == nil, model.source == .search, let mix = model.spotify.searchResults?.discovery {
            let rows = adjusted(candidates, mix: mix, focus: model.single?.entry.trackID)
            return (filter == .all ? rows : rows.filter(filter.includes), mix.reasons)
        }
        return (showFilter && filter != .all ? candidates.filter(filter.includes) : candidates, [:])
    }

    private func selected(in songs: [Song]) -> Song? {
        if home { return songs.first { $0.entry.trackID == preview } ?? songs.first }
        if exploring {
            return songs.first { $0.entry.trackID == (preview ?? model.trail.current.focus) } ?? songs.first
        }
        if catalog && !hasLove { return nil }
        if picking {
            return songs.first { $0.entry.trackID == pickFocus } ?? songs.first
        }
        if branch != nil {
            if let preview {
                if let match = songs.first(where: { $0.entry.trackID == preview }) { return match }
                if !songs.isEmpty { return songs[min(lastIndex, songs.count - 1)] }
            }
            if branch == .queue, let current = player.state.track { return model.song(for: current) }
            return seed.map(model.song) ?? original
        }
        if model.following { return original }
        guard !songs.isEmpty else { return nil }
        return songs.first { model.selection.contains($0.id) } ?? songs[min(lastIndex, songs.count - 1)]
    }

    var body: some View {
        let (songs, reasons) = page
        let current = selected(in: songs)
        GeometryReader { geometry in
            let width = geometry.size.width
            let inset = min(52, max(18, width * 0.043))
            let side = min(310, max(180, min(width * 0.295, geometry.size.height * 0.43)))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let current, let track = current.info, model.musicMap, branch == nil {
                        MusicMap(
                            model: model, song: current, track: track, reason: reasons[track.id],
                            size: geometry.size, inset: inset, play: { play(current) },
                            explore: { explore($0) },
                            playFromHere: songs.count > 1 && player.adapter.capabilities.selectionLimit > 1
                                ? { player.playAll(songs, startingAt: current.id) } : nil)
                            .id(track.id)
                    } else if let current, !catalog || hasLove {
                        hero(
                            current, songs: songs, reason: reasons[current.entry.trackID], width: width - 2 * inset,
                            side: side
                        )
                        .padding(.top, min(48, max(18, geometry.size.height * 0.061)))
                        .padding(.bottom, min(54, max(20, geometry.size.height * 0.065)))
                        .padding(.horizontal, inset)
                        .background {
                            ListeningBackdrop().padding(.bottom, -20)
                        }
                    }
                    if home, songs.isEmpty {
                        if model.trail.ready {
                            ContentUnavailableView {
                                Label("Pick a new starting point", systemImage: "opticaldisc")
                            } description: {
                                Text(model.trail.homeIssue ?? "Search for a song or choose another track from your library.")
                            } actions: {
                                Button("Search") { model.focusSearch += 1 }
                                Button("Reload") { Task { await model.trail.prepareHome(in: model, reload: true) } }
                            }.frame(minHeight: geometry.size.height)
                        } else {
                            MapLoading(width: width, height: geometry.size.height)
                        }
                    } else if exploring && songs.isEmpty {
                        if model.trail.loading {
                            ProgressView("Finding a new direction…").frame(maxWidth: .infinity, minHeight: 200)
                        } else {
                            ContentUnavailableView {
                                Label("Try another direction", systemImage: "arrow.triangle.branch")
                            } description: {
                                Text(
                                    model.trail.current.issue
                                        ?? "No new tracks matched. Go back or describe a different sound.")
                            } actions: {
                                if !model.trail.previous.isEmpty {
                                    Button("Go Back") { model.travel(forward: false) }
                                }
                                Button("New Search") { model.focusCommands += 1 }
                            }
                        }
                    } else if catalog && !hasLove {
                        PickPrompt(model: model)
                    } else if home || exploring || catalog || branch != nil || (!model.following && !model.songs.isEmpty) {
                        if home, let issue = model.trail.homeIssue {
                            Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(Ink.quiet)
                                .padding(.horizontal, inset).padding(.bottom, 12)
                        }
                        if !(home || exploring) || songs.count > 1 || model.trail.loading || model.trail.current.issue != nil {
                            shelf(songs, current: current, width: width, inset: inset)
                                .padding(.top, current == nil ? 25 : 0)
                        }
                    } else if !model.following, model.source == .all, model.filter.isEmpty,
                        !model.demo, model.library.entries.isEmpty
                    {
                        ListeningStart(model: model)
                    } else if !model.following {
                        EmptyTracks(model: model).frame(minHeight: max(300, geometry.size.height - 10))
                    } else {
                        liveActions(current: current, inset: inset)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
            }
            .background(Ink.paper)
            .foregroundStyle(Ink.type)
        }
        .focusable().focusEffectDisabled().focused($focused)
        .task(id: home) { if home { await model.trail.prepareHome(in: model) } }
        .onKeyPress(phases: .down) { key in
            guard focused, model.sheet == nil, key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty
            else { return .ignored }
            if key.key == .escape, branch != nil {
                explore(nil)
                return .handled
            }
            if key.key == .space {
                if model.needsOutput {
                    model.sheet = .output(nil)
                } else if player.state.track == nil, let current {
                    model.play(current.entry.trackID)
                } else {
                    player.toggle()
                }
                return .handled
            }
            if key.key == .rightArrow || key.key == .leftArrow, !songs.isEmpty, !model.following || branch != nil {
                let index = songs.firstIndex { $0.entry.trackID == current?.entry.trackID } ?? -1
                let target = min(songs.count - 1, max(0, index + (key.key == .rightArrow ? 1 : -1)))
                choose(songs[target])
                return .handled
            }
            guard let current else { return .ignored }
            if key.key == .return {
                play(current)
                return .handled
            }
            guard model.canKeep(current.entry) else { return .ignored }
            switch key.characters.lowercased() {
            case "l": model.react(.love, to: current.entry)
            case "b": model.react(.later, to: current.entry)
            case "x": model.react(.pass, to: current.entry)
            case "t": model.sheet = .tags([current.entry])
            case "s" where model.library.entries.contains(where: { $0.id == current.id }):
                model.sheet = .snooze([current.id])
            default: return .ignored
            }
            return .handled
        }
        .onChange(of: model.focusTable, initial: true) { old, new in
            if old != new || model.source != .search || model.stage != .library || home { focused = true }
        }
        .onChange(of: current?.entry.trackID, initial: true) {
            model.focusedEntry = current?.entry
            guard let current else {
                lastIndex = 0
                return
            }
            if let index = songs.firstIndex(where: { $0.entry.trackID == current.entry.trackID }) { lastIndex = index }
            guard !picking, !exploring, !home else { return }
            if branch == nil, !model.following, model.selection != [current.id] {
                model.selection = [current.id]
            } else if branch != nil, preview != nil {
                preview = current.entry.trackID
            }
        }
        .onDisappear { if model.focusedEntry?.trackID == current?.entry.trackID { model.focusedEntry = nil } }
        .onChange(of: player.state.track?.id) {
            if branch == .queue { preview = nil }
        }
        .onChange(of: ObjectIdentifier(player)) { if branch == .queue { explore(nil) } }
        .onChange(of: model.focusPlayback) { if model.following { explore(nil) } }
        .onChange(of: filter) { pickFocus = nil }
        .task(id: PickLoad(enabled: picking && (!catalog || hasLove), catalog: catalog, request: picksRequest)) {
            if picking && (!catalog || hasLove) {
                await picks.load(model, catalog: catalog, more: picksRequest > 0)
            }
        }
        .task(id: attempt) {
            guard let branch else { return }
            let browser = model.spotify
            do {
                let tracks = try await branch.fetch(browser.client)
                try Task.checkCancellation()
                guard browser === model.spotify && browser.connected else { return }
                browser.cache(tracks)
                results = tracks
                readAt = Date()
                model.refresh()
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
            }
            fetching = false
        }
    }

    private func choose(_ song: Song) {
        focused = true
        if picking {
            pickFocus = song.entry.trackID
        } else if branch != nil || exploring || home {
            preview = song.entry.trackID
        } else {
            model.selection = [song.id]
        }
    }

    private func explore(_ next: Exploration?) {
        if branch == nil { previousFilter = filter }
        if next != branch { seed = next == nil ? nil : selected(in: page.songs)?.info }
        picksRequest = 0
        preview = nil
        lastIndex = 0
        readAt = nil
        branch = next
        problem = nil
        results = []
        filter = next == nil ? previousFilter : next == .queue ? .all : .explore
        fetching = next != nil
        attempt += 1
        focused = true
    }

    private func play(_ song: Song) {
        focused = true
        model.playOrPause(song.entry.trackID, info: song.info)
    }

    @ViewBuilder
    private func hero(_ song: Song, songs: [Song], reason: String?, width: CGFloat, side: CGFloat) -> some View {
        let vertical = width < 401
        let diameter = vertical ? min(185, width * 0.6) : min(side, width * 0.335)
        let offset = diameter * (width < 650 ? 0.19 : 0.27)
        let album = ZStack(alignment: .leading) {
            Vinyl().frame(width: diameter * 0.97, height: diameter * 0.97)
                .offset(x: offset + diameter * 0.03).shadow(color: Ink.shadow, radius: 10, y: 8)
            Sleeve(browser: model.spotify, track: song.info, size: diameter)
                .shadow(color: Ink.shadow, radius: 16, y: 10)
                .shadow(color: Ink.shadow, radius: 2, x: 2, y: 1)
        }.frame(width: diameter + offset, alignment: .leading)
        let gap = max(18, min(width * 0.054, 64))
        let layout =
            vertical
            ? AnyLayout(VStackLayout(alignment: .center, spacing: 22))
            : AnyLayout(HStackLayout(alignment: .center, spacing: gap))
        layout {
            Button {
                play(song)
            } label: {
                album.contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("\(playAction(for: song)) \(song.title)")
            .help(
                "\(playAction(for: song)) \(song.title)"
                    + (model.canSkipIntro(song.info) ? "\n⌥-click to start at 2:00" : ""))
            Spotlight(
                model: model, song: song, reason: reason,
                width: vertical ? width : width - diameter - offset - gap,
                play: { play(song) }, explore: { explore($0) },
                playFromHere: !model.following && branch == nil && songs.count > 1
                    && player.adapter.capabilities.selectionLimit > 1
                    ? { player.playAll(songs, startingAt: song.id) } : nil)
        }.frame(maxWidth: .infinity, alignment: .center)
    }

    private var hasLove: Bool { model.library.entries.contains { $0.reaction == .love } }

    private func playAction(for song: Song) -> String {
        player.state.track?.id == song.entry.trackID && player.state.isPlaying ? "Pause" : "Play"
    }

    @ViewBuilder
    private func shelf(_ songs: [Song], current: Song?, width: CGFloat, inset: CGFloat) -> some View {
        let title =
            home ? "Your starting points"
            : exploring ? model.trail.current.title
            : model.source == .search && branch == nil && !catalog ? "Search results"
            : catalog ? "Cadence Picks" : branch?.name ?? (model.spotify.playlist?.name ?? model.title(model.source))
        let space = width - inset * 2
        let count = max(2, Int((space + 18) / 151))
        let size = min(168, max(76, floor((space - CGFloat(count - 1) * 18) / CGFloat(count))))
        ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    if branch != nil {
                        Button("Back", systemImage: "chevron.left", action: { explore(nil) })
                            .buttonStyle(PressStyle(compact: true)).labelStyle(.iconOnly)
                            .help("Back to \(model.stageTitle)")
                    }
                    Text(title).font(.system(size: width > 580 ? 20 : 16, weight: .bold)).lineLimit(1).help(title)
                    if !fetching, problem == nil {
                        Text("\(songs.count)").font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.quiet)
                    }
                    if exploring && model.trail.loading { ProgressView().controlSize(.small) }
                    if picking {
                        PickExplanation()
                        if picks.loading && !songs.isEmpty {
                            ProgressView().controlSize(.small).accessibilityLabel("Updating picks")
                        }
                    }
                    Spacer(minLength: 0)
                    if exploring || home { PopularityPicker(model: model) }
                    if showFilter {
                        filterPicker.pickerStyle(.menu).frame(width: 108)
                    }
                    if songs.count > count, width > 530 {
                        let index = songs.firstIndex { $0.entry.trackID == leading } ?? 0
                        HStack(spacing: 7) {
                            Button("Previous covers", systemImage: "chevron.left") {
                                withAnimation { leading = songs[max(0, index - count)].entry.trackID }
                            }.disabled(index == 0)
                            Button("Next covers", systemImage: "chevron.right") {
                                withAnimation { leading = songs[min(songs.count - count, index + count)].entry.trackID }
                            }.disabled(index >= songs.count - count)
                        }.buttonStyle(PressStyle(compact: true)).labelStyle(.iconOnly)
                    }
                    if catalog {
                        if !model.demo && !picks.loading
                            && (picks.issue != nil || picks.canContinue(model.pickRules.queries))
                        {
                            Button(picks.issue != nil ? "Try Again" : "More Picks", systemImage: "arrow.right.circle") {
                                pickFocus = nil
                                picksRequest += 1
                            }.buttonStyle(PressStyle(compact: true))
                        }
                    } else if branch != nil {
                        Button("Refresh", systemImage: "arrow.clockwise") { explore(branch) }
                            .disabled(fetching).buttonStyle(.plain).labelStyle(.iconOnly)
                    }
                }.padding(.horizontal, inset)
                if exploring, let issue = model.trail.current.issue {
                    Text(issue).foregroundStyle(Ink.quiet).padding(.horizontal, inset)
                } else if picking, let error = picks.issue {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(Ink.quiet).padding(.horizontal, inset)
                } else if catalog, picks.noNewMatches {
                    Text("No new matches in this batch. Your previous picks are still here.")
                        .font(.callout).foregroundStyle(Ink.quiet).padding(.horizontal, inset)
                } else if picking, picks.missing > 0 {
                    Text("Spotify couldn’t find \(picks.missing) of your rated tracks.")
                        .font(.callout).foregroundStyle(Ink.quiet).padding(.horizontal, inset)
                }
                if branch == .queue, let readAt {
                    Text(
                        "Active device at \(readAt.formatted(date: .omitted, time: .shortened)) · Repeated tracks shown once"
                    )
                    .font(.callout).foregroundStyle(Ink.quiet).padding(.horizontal, inset)
                }
                if fetching || (picking && picks.loading && songs.isEmpty) {
                    ProgressView("Loading from Spotify…").controlSize(.small).frame(maxWidth: .infinity, minHeight: 120)
                } else if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink.quiet).padding(.horizontal, inset).padding(.vertical, 20)
                } else if songs.isEmpty {
                    HStack {
                        if catalog {
                            Text(
                                picks.canContinue(model.pickRules.queries) && !model.demo
                                    ? "No undecided tracks in this batch. Try More Picks."
                                    : "No fresh picks here. Love another track to open up a new search.")
                            Button("Browse") { model.stage = .library }
                        } else {
                            Text(filter == .all ? "No more tracks here." : "No tracks left in this filter.")
                            if filter != .all { Button("Show All") { filter = .all } }
                        }
                        if branch != nil { Button("Go Back") { explore(nil) } }
                    }.padding(.horizontal, inset).padding(.vertical, 20)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(songs, id: \.entry.trackID) { song in
                                RecordTile(
                                    model: model, song: song, size: size,
                                    selected: song.entry.trackID == current?.entry.trackID,
                                    choose: { choose(song) },
                                    play: {
                                        choose(song)
                                        play(song)
                                    },
                                    explore: { explore($0) })
                            }
                        }.scrollTargetLayout().padding(.vertical, 7)
                    }
                    .contentMargins(.horizontal, inset, for: .scrollContent)
                    .scrollPosition(id: $leading, anchor: .leading)
                    .scrollIndicators(.hidden)
                    .onChange(of: current?.entry.trackID, initial: true) {
                        if let id = current?.entry.trackID { reader.scrollTo(id) }
                    }
                }
            }
        }
        .padding(.bottom, 22)
    }

    private var filterPicker: some View {
        Picker("Show tracks", selection: $filter) {
            ForEach(ListeningFilter.allCases, id: \.self) { Text($0.rawValue) }
        }.labelsHidden()
            .help("Picks orders undecided tracks using your Loves and Passes. All keeps the source order.")
    }

    @ViewBuilder
    private func liveActions(current: Song?, inset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 23) {
            if current == nil {
                Label("Now Playing", systemImage: "waveform").font(.largeTitle.bold())
                Text(
                    model.demo
                        ? "Pick a demo track to try the player."
                        : "Start a mix in Spotify and follow along here. Your reactions stay in Cadence."
                )
                .foregroundStyle(Ink.quiet).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if player.adapter.capabilities.liveQueue {
                    Button("Show Spotify Queue", systemImage: "list.bullet") { explore(.queue) }
                        .buttonStyle(PressStyle(prominent: true))
                }
                if current == nil, !model.demo {
                    if model.spotify.hasPlayback {
                        Button("Choose Output", systemImage: "hifispeaker") { model.sheet = .output(nil) }
                            .buttonStyle(PressStyle(prominent: !player.adapter.capabilities.liveQueue))
                    }
                    if !model.needsOutput && !player.closed {
                        Button("Check Playback", systemImage: "arrow.clockwise", action: player.observe)
                            .buttonStyle(PressStyle())
                    }
                }
                Button("Back to \(model.title(model.source))", systemImage: "arrow.turn.up.left") {
                    model.stage = .library
                }.buttonStyle(PressStyle()).lineLimit(1)
            }
            if model.spotify.connected { DiscoveryLinks(model: model) }
        }.padding(.horizontal, inset).padding(.vertical, 32)
            .background { if current == nil { ListeningBackdrop() } }
    }
}

private struct PickLoad: Hashable {
    let enabled: Bool
    let catalog: Bool
    let request: Int
}

private struct Spotlight: View {
    let model: Workspace
    let song: Song
    let reason: String?
    let width: CGFloat
    let play: () -> Void
    let explore: (Exploration) -> Void
    let playFromHere: (() -> Void)?

    private var id: TrackID { song.entry.trackID }
    private var player: Player { model.player }
    private var current: Bool { player.state.track?.id == id }
    private var playing: Bool { current && player.state.isPlaying }
    private var artist: String { song.info?.primaryArtist ?? song.artist }
    private var details: String {
        var parts = [String]()
        if let album = song.info?.album, album != song.title { parts.append(album) }
        if let year = song.info?.releaseYear { parts.append(String(year)) }
        if let length = song.info?.durationText { parts.append(length) }
        if let plays = song.plays { parts.append("\(plays.formatted()) \(plays == 1 ? "play" : "plays")") }
        return parts.joined(separator: "   ·   ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: current ? "waveform" : "opticaldisc")
                Text(current ? playing ? "NOW PLAYING" : "PAUSED" : "IN FOCUS")
                    .tracking(1.55)
                if song.info?.explicit == true {
                    Image(systemName: "e.square.fill").accessibilityLabel("Explicit")
                }
                if song.snoozed { Image(systemName: "moon.zzz.fill").accessibilityLabel("Snoozed") }
                Spacer(minLength: 0)
                if model.spotify.connected {
                    SpotifyCredit(track: id)
                }
            }
            .font(.system(size: 11, weight: .bold)).foregroundStyle(Ink.action)
            .padding(.bottom, 9)
            Text(song.title)
                .font(.system(size: min(44, max(25, width * 0.092)), weight: .bold))
                .tracking(-1.1).lineLimit(2).minimumScaleFactor(0.76)
                .fixedSize(horizontal: false, vertical: true).help(song.title)
            if !song.artist.isEmpty {
                if model.spotify.connected {
                    HStack(spacing: 9) {
                        Button {
                            explore(.artist(artist, excluding: id))
                        } label: {
                            HStack(spacing: 5) {
                                Text(song.artist).lineLimit(1)
                                Image(systemName: "chevron.right").font(.caption.bold())
                            }
                        }.buttonStyle(.plain).help("\(song.artist)\nMore by \(artist)")
                            .font(.system(size: 19, weight: .medium))
                    }.padding(.top, 4)
                } else {
                    Text(song.artist).font(.system(size: 19, weight: .medium)).lineLimit(1)
                        .help(song.artist).padding(.top, 4)
                }
            }
            if !details.isEmpty {
                Text(details).font(.system(size: 13, weight: .medium)).monospacedDigit()
                    .truncationMode(.middle)
                    .foregroundStyle(Ink.quiet).lineLimit(1).help(details).padding(.top, 7)
            } else if song.info == nil && model.spotify.connected {
                Button("Load Spotify Details") { model.loadDetails(for: [song.id]) }
                    .disabled(model.spotify.loading).buttonStyle(.link).padding(.top, 6)
            }
            if let reason {
                Label(reason, systemImage: "sparkles").font(.callout.weight(.medium))
                    .foregroundStyle(Ink.action).lineLimit(1).help(reason).padding(.top, 9)
            }
            let actions =
                width < 290
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 9)) : AnyLayout(HStackLayout(spacing: 10))
            actions {
                Button(
                    playing ? "Pause" : current ? "Resume" : "Play",
                    systemImage: playing ? "pause.fill" : "play.fill", action: play
                )
                .buttonStyle(PressStyle(prominent: true)).disabled(player.busy)
                .help("Play or pause this version (Return)")
                HStack(spacing: 8) {
                    ReactionButtons(model: model, entry: song.entry, compact: width < 490)
                    Menu {
                        if let playFromHere {
                            Button("Play from Here", systemImage: "play.square.stack", action: playFromHere)
                                .disabled(player.busy)
                        }
                        TrackOptions(model: model, song: song, explore: explore)
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title2)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Track actions").help("Queue, start time, versions, tags and more")
                }
            }.padding(.top, 16)
            if let info = song.info, model.spotify.connected || model.demo {
                Button("Explore from here", systemImage: "arrow.triangle.branch") { model.explore(from: info) }
                    .buttonStyle(.plain).foregroundStyle(Ink.action).font(.callout.weight(.semibold))
                    .padding(.top, 14)
            }
        }.frame(width: max(1, width), alignment: .leading)
    }
}

private struct RecordTile: View {
    let model: Workspace
    let song: Song
    let size: CGFloat
    let selected: Bool
    let choose: () -> Void
    let play: () -> Void
    let explore: (Exploration) -> Void
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var current: Bool { model.player.state.track?.id == song.entry.trackID }
    private var playing: Bool { current && model.player.state.isPlaying }
    private var pending: Bool { model.player.chosenTrack == song.entry.trackID }
    private var action: String { playing ? "Pause" : "Play" }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(action: play) {
                Sleeve(browser: model.spotify, track: song.info, size: size)
                    .shadow(color: Ink.shadow.opacity(hover ? 0.8 : 0.43), radius: hover ? 7 : 4, y: 3)
                    .background {
                        if selected || hover {
                            RoundedRectangle(cornerRadius: 10).strokeBorder(
                                Ink.action.opacity(selected ? 1 : 0.5), lineWidth: selected ? 2 : 1.5
                            ).padding(-4)
                        }
                    }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .accessibilityLabel("\(action) \(song.title) by \(song.artist)")
            .help(
                "\(action) \(song.title)\n\(song.artist)"
                    + (model.canSkipIntro(song.info) ? "\n⌥-click to start at 2:00" : ""))
            Button(action: choose) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        if pending {
                            ProgressView().controlSize(.mini)
                        } else if current || hover {
                            Image(systemName: playing ? (hover ? "pause.fill" : "waveform") : "play.fill")
                                .foregroundStyle(Ink.action).font(.caption).accessibilityHidden(true)
                        }
                        if let reaction = song.entry.reaction {
                            Image(systemName: reaction.icon + ".fill").foregroundStyle(Ink.action)
                                .font(.caption).accessibilityLabel(reaction.collection)
                        }
                        Text(song.title).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selected ? Ink.action : Ink.type).lineLimit(1)
                    }.frame(height: 17)
                    HStack(spacing: 4) {
                        Text(song.artist).lineLimit(1)
                        Spacer(minLength: 0)
                        if let length = song.info?.durationText {
                            Text(length).font(.caption).monospacedDigit()
                        }
                    }.font(.system(size: 12)).foregroundStyle(Ink.quiet)
                }.frame(width: size, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help("View \(song.title) without changing playback\n\(song.artist)")
                .accessibilityLabel("View \(song.title) without changing playback")
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .frame(width: size, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hover)
        .contextMenu {
            if model.player.state.track?.id == song.entry.trackID && model.player.state.isPlaying {
                Button("Pause", systemImage: "pause.fill", action: play)
            } else {
                Button("Play", systemImage: "play.fill", action: play)
            }
            ForEach(Reaction.allCases, id: \.self) { reaction in
                Button(
                    song.entry.reaction == reaction ? "Remove from \(reaction.collection)" : reaction.verb,
                    systemImage: reaction.icon
                ) { model.react(reaction, to: song.entry) }
                .disabled(!model.canKeep(song.entry))
            }
            Divider()
            TrackOptions(model: model, song: song, explore: explore)
        }
    }
}
