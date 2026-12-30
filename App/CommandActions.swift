import Domain
import Spotify
import SwiftUI

/// The model proposes an intent. Resolve it against the visible selection here, on the main actor.
@MainActor
struct CommandChoice {
    let title: String
    let symbol: String
    var detail: String = ""
    var confirmation: String?
    let action: (@MainActor () -> Void)?
}

extension Workspace {
    var commandEntries: [Entry] {
        if stage == .library && tableMode && !exploreHome { return selected }
        if stage == .albums { return [] }
        guard let visible = focusedEntry else {
            if following, let track = player.state.track { return entry(for: track).map { [$0] } ?? [] }
            if exploring {
                let page = trail.current
                let track = page.tracks.first { $0.id == page.focus } ?? page.tracks.first
                return track.flatMap { entry(for: $0) }.map { [$0] } ?? []
            }
            return stage == .library ? selected : []
        }
        return [library.entries.first { $0.trackID == visible.trackID } ?? visible]
    }

    func proposal(for command: CadenceCommand) -> CommandChoice? {
        let term = command.term
        let targets = commandEntries
        let track = targets.count == 1 ? targets.first : nil
        let info = track.flatMap { self.info(for: $0.trackID) }
        let name = track.map { $0.label.isEmpty ? (info?.title ?? $0.linkTitle) : $0.label } ?? "\(targets.count) tracks"
        var tags = library.tags.filter { $0.name.nameKey == term.nameKey || library.tagOption($0).nameKey == term.nameKey }
        if tags.isEmpty && command.action == .createPlaylist && command.days > 0 {
            let phrase = " \(term.nameKey) "
            tags = library.tags.filter { phrase.contains(" \($0.name.nameKey) ") }
        }
        func go(_ source: Source) -> CommandChoice? {
            guard locations.contains(source) else { return nil }
            return CommandChoice(title: title(source), symbol: source.symbol, detail: "Open") { [self] in
                navigate(to: source)
            }
        }
        func unavailable(_ reason: String) -> CommandChoice {
            CommandChoice(title: reason, symbol: "info.circle", action: nil)
        }
        switch command.action {
        case .style, .name, .unsupported: return nil
        case .popular, .obscure:
            let order: PopularityOrder = command.action == .popular ? .popular : .rare
            guard sound.popularityReady else {
                return CommandChoice(title: "Set up popularity sorting", symbol: "waveform", detail: "Embeat") { [self] in
                    sheet = .sound
                }
            }
            if !term.isEmpty {
                guard spotify.connected else { return unavailable("Connect Spotify to search") }
                return CommandChoice(title: "\(order.title) · \(term)", symbol: "arrow.up.arrow.down") { [self] in
                    var query = TrackSearch(text: term)
                    query.preferredOrder = order
                    searchSpotify(query)
                }
            }
            let hasTracks = exploring ? !trail.current.tracks.isEmpty : exploreHome ? !trail.home.isEmpty : !songs.isEmpty
            guard exploring || stage == .library, hasTracks else {
                return unavailable("Add a style to search, or open a list of tracks first")
            }
            return CommandChoice(title: order.title, symbol: "arrow.up.arrow.down", detail: "Sort these tracks") { [self] in
                orderByPopularity(order)
            }
        case .closer, .away, .blend, .twist:
            guard spotify.connected else { return unavailable("Connect Spotify to explore") }
            let turn: MusicTurn
            let title: String
            switch command.action {
            case .closer:
                turn = .closer
                title = "More like \(name)"
            case .away:
                turn = .away
                title = "Less like \(name)"
            case .blend:
                turn = .blend(term)
                title = "Blend · \(term)"
            default:
                turn = .twist(term)
                title = "Explore · \(term)"
            }
            if (turn == .closer || turn == .away) && info == nil { return unavailable("Choose a track first") }
            return CommandChoice(title: title, symbol: "arrow.triangle.branch", detail: "Explore") { [self] in
                steer(turn, from: info)
            }
        case .jump:
            guard spotify.connected, !term.isEmpty else { return unavailable("Enter a track or style after goto") }
            return CommandChoice(title: "Jump to \(term)", symbol: "arrow.up.right") { [self] in searchSpotify(term) }
        case .back, .forward:
            let forward = command.action == .forward
            guard canTravel, !(forward ? trail.next : trail.previous).isEmpty else {
                return unavailable("No more steps in this direction")
            }
            return CommandChoice(title: forward ? "Forward" : "Back", symbol: forward ? "arrow.right" : "arrow.left") {
                [self] in
                travel(forward: forward)
            }
        case .newReleases:
            guard spotify.connected else { return unavailable("Connect Spotify to find new releases") }
            return CommandChoice(title: term.isEmpty ? "New Releases" : "New releases · \(term)", symbol: "opticaldisc") {
                [self] in
                showAlbums()
                spotify.albums.showNewReleases(matching: term, in: spotify)
            }
        case .picks:
            guard offersPicks else { return unavailable("Connect Spotify to explore picks") }
            return CommandChoice(title: "Cadence Picks", symbol: "sparkles") { [self] in stage = .picks }
        case .nowPlaying: return CommandChoice(title: "Now Playing", symbol: "waveform", action: showPlayback)
        case .allTracks: return go(.all)
        case .favorites: return go(.reaction(.love))
        case .later: return go(.reaction(.later))
        case .passed: return go(.reaction(.pass))
        case .untagged: return go(.untagged)
        case .snoozed: return go(.snoozed)
        case .savedTracks: return go(.saved) ?? unavailable("Connect Spotify with Saved Tracks enabled")
        case .playlists: return go(.playlists) ?? unavailable("Connect Spotify with Playlists enabled")
        case .mostPlayed:
            return CommandChoice(title: "All tracks by My Plays", symbol: "chart.bar.fill") { [self] in
                navigate(to: .all)
                sort = [ColumnSort(field: .plays, order: .reverse)]
                tableMode = true
            }
        case .openTag:
            guard tags.count == 1, let tag = tags.first else { return unavailable("Enter a unique tag name") }
            return go(.tag(tag.id))
        case .openPlaylist:
            guard let list = library.playlists.first(where: { $0.name.nameKey == term.nameKey }) else {
                return unavailable("Enter the name of a smart playlist")
            }
            return go(.playlist(list.id))
        case .createPlaylist:
            guard editable else { return unavailable("This library is read-only") }
            var rules: [Rule] = []
            var summary: [String] = []
            if !term.isEmpty {
                guard tags.count == 1, let tag = tags.first else { return unavailable("Use one existing tag name") }
                rules.append(.tagsAll([tag.id]))
                summary.append(library.tagOption(tag))
            }
            if command.days > 0 {
                rules.append(.within(command.days))
                summary.append("Last \(command.days) days")
            }
            if rules.isEmpty {
                return CommandChoice(title: "New Smart Playlist", symbol: "wand.and.stars", action: newPlaylist)
            }
            let draft = SmartPlaylist(name: summary.joined(separator: " · "), rule: .all(rules))
            return CommandChoice(title: draft.name, symbol: "wand.and.stars", detail: "Review playlist") { [self] in
                sheet = .rule(draft, new: true)
            }
        case .moreByArtist, .versions:
            guard spotify.connected, let info else { return unavailable("Choose a Spotify track first") }
            var request = TrackSearch()
            let title: String
            if command.action == .moreByArtist {
                let artist = info.primaryArtist ?? info.artist
                guard !artist.cleanedName.isEmpty else { return unavailable("This track has no artist") }
                request.filters.artist = artist
                title = "More by \(artist)"
            } else {
                guard case .versions(let base, _) = Exploration.versions(of: info) else { return nil }
                request.filters.title = base
                title = "Versions of \(base)"
            }
            return CommandChoice(title: title, symbol: "square.stack") { [self] in searchSpotify(request) }
        case .tag:
            guard !targets.isEmpty, targets.allSatisfy(canKeep) else { return unavailable("Choose tracks to tag first") }
            if term.isEmpty || tags.count > 1 {
                return CommandChoice(title: "Tag \(name)…", symbol: "tag") { [self] in sheet = .tags(targets) }
            }
            let tag = tags.first ?? Tag(name: term)
            let title = "Tag \(name) with “\(library.tagOption(tag))”"
            return CommandChoice(
                title: title, symbol: "tag", detail: "Review",
                confirmation: tags.isEmpty
                    ? "Create this tag and add it to your Cadence library?" : "Apply this tag in Cadence?"
            ) { [self] in
                changeTags(targets, adding: [tag], removing: [])
            }
        case .snooze:
            let ids = Set(targets.map(\.id))
            guard editable, !ids.isEmpty, ids.isSubset(of: Set(library.entries.map(\.id))) else {
                return unavailable("Select tracks in your library to snooze")
            }
            guard command.days > 0, let until = Calendar.current.date(byAdding: .day, value: command.days, to: Date())
            else {
                return CommandChoice(title: "Snooze \(name)…", symbol: "moon.zzz") { [self] in sheet = .snooze(ids) }
            }
            return CommandChoice(
                title: "Snooze \(name) for \(command.days) days", symbol: "moon.zzz", detail: "Review",
                confirmation: "Hide these tracks until \(until.formatted(date: .abbreviated, time: .shortened))?"
            ) { [self] in
                snooze(ids, until: until)
            }
        case .love, .pass, .saveForLater:
            guard let track, canKeep(track) else { return unavailable("Choose one track first") }
            let reaction: Reaction = command.action == .love ? .love : command.action == .pass ? .pass : .later
            guard track.reaction != reaction else { return unavailable("Already in \(reaction.collection)") }
            return CommandChoice(
                title: "Move \(name) to \(reaction.collection)", symbol: reaction.icon, detail: "Review",
                confirmation: "Change this track’s rating in Cadence?"
            ) { [self] in
                guard library.entries.first(where: { $0.trackID == track.trackID })?.reaction != reaction else { return }
                react(reaction, to: track)
            }
        case .queue:
            guard let track, player.adapter.capabilities.canQueue else {
                return unavailable("Choose a track and a Spotify output")
            }
            return CommandChoice(
                title: "Add \(name) to the queue", symbol: "text.append", detail: "Review",
                confirmation: "Add this track to the Spotify queue on \(player.output)?"
            ) { [self] in player.enqueue(track.trackID) }
        case .pause, .resume, .previous, .next:
            guard player.state.track != nil, !player.busy else { return unavailable("Start playback on a device first") }
            switch command.action {
            case .next: return CommandChoice(title: "Next track", symbol: "forward.fill", action: player.next)
            case .previous: return CommandChoice(title: "Previous track", symbol: "backward.fill", action: player.previous)
            default:
                let pause = command.action == .pause
                guard player.state.isPlaying == pause else {
                    return unavailable(pause ? "Already paused" : "Already playing")
                }
                return CommandChoice(title: pause ? "Pause" : "Resume", symbol: pause ? "pause.fill" : "play.fill") {
                    [self] in
                    if player.state.isPlaying == pause { player.toggle() }
                }
            }
        }
    }
}
