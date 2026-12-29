import Domain
import Spotify
import SwiftUI

extension Reaction {
    var icon: String {
        switch self {
        case .love: "heart"
        case .later: "bookmark"
        case .pass: "hand.thumbsdown"
        }
    }

    var verb: String {
        switch self {
        case .love: "Love"
        case .later: "Later"
        case .pass: "Pass"
        }
    }

    var collection: String {
        switch self {
        case .love: "Loved"
        case .later: "Listen Later"
        case .pass: "Passed"
        }
    }

    var hint: String {
        switch self {
        case .love: "Save this track and ask for more like it in Picks (L)"
        case .later: "Set aside for another listen (B)"
        case .pass: "Hide this recording and lower similar versions in Picks (X)"
        }
    }
}

enum ListeningFilter: String, CaseIterable {
    case explore = "Explore"
    case picks = "Picks"
    case undecided = "Undecided"
    case all = "All"

    func includes(_ song: Song) -> Bool {
        switch self {
        case .all: true
        case .explore: !song.snoozed && song.entry.reaction != .pass
        case .picks, .undecided: !song.snoozed && song.entry.reaction == nil
        }
    }
}

enum Exploration: Hashable {
    case artist(String, excluding: TrackID)
    case versions(String, excluding: TrackID)
    case queue

    var name: String {
        switch self {
        case .artist(let artist, _): "More by \(artist)"
        case .versions(let title, _): "Matches for “\(title)”"
        case .queue: "Spotify queue"
        }
    }

    static func versions(of track: TrackInfo) -> Self {
        // Search for the base title so a mix suffix doesn't rule out the original.
        let title = track.title.components(separatedBy: " - ").first?.cleanedName ?? ""
        return .versions(title.isEmpty ? track.title : title, excluding: track.id)
    }

    func fetch(_ client: SpotifyClient) async throws -> [TrackInfo] {
        let items: [TrackInfo]
        var seen: Set<TrackID> = []
        switch self {
        case .queue:
            items = try await client.queue()
        case .artist(let artist, let id):
            seen.insert(id)
            let query = Self.query("artist", artist)
            let cached = try await client.localTracks(query, excluding: seen)
            items = cached.isEmpty ? try await client.search(query).items : cached
        case .versions(let title, let id):
            seen.insert(id)
            let query = Self.query("track", title)
            let cached = try await client.localTracks(query, excluding: seen)
            items = cached.isEmpty ? try await client.search(query).items : cached
        }
        return items.filter { seen.insert($0.id).inserted }
    }

    private static func query(_ field: String, _ text: String) -> String {
        let value = text.replacingOccurrences(of: "\"", with: "").cleanedName
        return "\(field):\"\(value.prefix(240))\""
    }
}

extension Workspace {
    func song(for track: TrackInfo) -> Song {
        let entry = entry(for: track) ?? Entry(trackID: track.id, provenance: .provider)
        return Song(
            entry: entry, info: track, tags: library.tags.filter { entry.tagIDs.contains($0.id) },
            snoozed: entry.isSnoozed(at: now), plays: library.playCounts?[track.id], dateAdded: nil)
    }

    func canKeep(_ entry: Entry) -> Bool {
        editable && (entry.provenance != .provider || spotify.connected)
    }

    func openMix(_ name: String) {
        let workspace = NSWorkspace.shared
        guard let browser = workspace.urlForApplication(toOpen: URL(string: "https:")!) else {
            errorMessage = "Open the Spotify web player and search for \(name)."
            return
        }
        let url = URL(string: "https://open.spotify.com/search/")!.appending(path: name)
        Task {
            do {
                _ = try await workspace.open([url], withApplicationAt: browser, configuration: .init())
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

struct ReactionButtons: View {
    let model: Workspace
    let entry: Entry
    let compact: Bool

    var body: some View {
        HStack(spacing: 7) {
            ForEach(Reaction.allCases, id: \.self) { reaction in
                let selected = reaction == entry.reaction
                Button {
                    model.react(reaction, to: entry)
                } label: {
                    Label(
                        selected && reaction != .later ? reaction.collection : reaction.verb,
                        systemImage: reaction.icon + (selected ? ".fill" : "")
                    )
                    .labelStyle(AdaptiveLabelStyle(compact: compact))
                }
                .buttonStyle(PressStyle(selected: selected, compact: compact))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(selected ? "Remove from \(reaction.collection)" : reaction.hint)
            }
        }.disabled(!model.canKeep(entry))
    }
}

struct TrackOptions: View {
    let model: Workspace
    let song: Song
    var explore: ((Exploration) -> Void)?

    var body: some View {
        if let info = song.info, model.spotify.connected {
            Button("More like this", systemImage: "plus.magnifyingglass") { model.steer(.closer, from: info) }
            Button("Less like this", systemImage: "minus.magnifyingglass") { model.steer(.away, from: info) }
            Button("Blend…", systemImage: "arrow.triangle.merge") {
                if model.focusedEntry?.trackID != info.id { model.explore(from: info) }
                model.startBlend()
            }
            Divider()
            StartTimeActions(model: model, track: info)
            ArtistAppearances(model: model, credits: info.credits)
            if let explore {
                if let artist = info.primaryArtist ?? (!info.artist.isEmpty ? info.artist : nil) {
                    Button("More by \(artist)", systemImage: "person.wave.2") {
                        explore(.artist(artist, excluding: info.id))
                    }
                }
                Button("Find Other Versions", systemImage: "square.stack") { explore(.versions(of: info)) }
            }
            Divider()
        }
        if model.player.adapter.capabilities.canQueue {
            Button("Add to Spotify Queue", systemImage: "text.append") { model.player.enqueue(song.entry.trackID) }
                .disabled(model.player.busy)
        }
        Group {
            if model.library.entries.contains(where: { $0.trackID == song.entry.trackID }) {
                if song.snoozed {
                    Button("End Snooze", systemImage: "sun.max") { model.snooze([song.id], until: nil) }
                } else {
                    Button("Snooze…", systemImage: "moon.zzz") { model.sheet = .snooze([song.id]) }
                }
            } else if model.spotify.connected {
                Button("Add to Cadence", systemImage: "plus.circle") { model.addToLibrary([song.entry]) }
            }
            Button("Tag…", systemImage: "tag") { model.sheet = .tags([song.entry]) }
            if !model.demo {
                Button("Edit My Plays…", systemImage: "number") { model.sheet = .playCounts(song.entry.trackID) }
            }
        }.disabled(!model.canKeep(song.entry))
        if !model.demo {
            Divider()
            Link("Open in Spotify ↗", destination: song.entry.trackID.url)
        }
    }
}

struct DiscoveryLinks: View {
    let model: Workspace
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Made for you on Spotify").font(.title2.bold())
            Text("Find a mix in the web player, start it there, then come back to pick your favorites.")
                .foregroundStyle(Ink.quiet).fixedSize(horizontal: false, vertical: true)
            HStack {
                ForEach(["Discover Weekly", "Release Radar"], id: \.self) { name in
                    Button(name, systemImage: "arrow.up.right") { model.openMix(name) }
                        .help("Find \(name) in the Spotify web player")
                        .buttonStyle(PressStyle())
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ListeningStart: View {
    let model: Workspace
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Vinyl().frame(width: 112, height: 112)
                .overlay {
                    Circle().fill(Ink.action).frame(width: 42)
                    Circle().fill(Ink.paper).frame(width: 7)
                }.shadow(color: Ink.shadow, radius: 8, y: 5).accessibilityHidden(true)
            Text("What are you listening to?").font(.system(size: 34, weight: .bold)).tracking(-0.8)
            if model.spotify.connected {
                Text("Love a track or save it for later and it’ll appear here.").foregroundStyle(Ink.quiet)
                HStack {
                    Button("Now Playing", systemImage: "waveform", action: model.showPlayback)
                        .buttonStyle(PressStyle(prominent: true))
                    if model.spotify.sources.contains(.saved) {
                        Button("Saved Tracks") { model.navigate(to: .saved) }.buttonStyle(PressStyle())
                    }
                    Button("Search Spotify") { model.navigate(to: .search) }.buttonStyle(PressStyle())
                }
                DiscoveryLinks(model: model).padding(.top, 18)
            } else {
                Text(
                    "Connect Spotify to browse your music and follow what’s playing in the web player. You can also start with a track link."
                )
                .font(.title3).foregroundStyle(Ink.quiet).frame(maxWidth: 470, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Connect Spotify…") { openSettings() }.buttonStyle(PressStyle(prominent: true))
                    Button("Import Tracks…") { model.sheet = .paste("") }
                        .buttonStyle(PressStyle()).disabled(!model.editable)
                }
                Button("Explore Demo Library") { Task { await model.open(demo: true) } }.buttonStyle(.link)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(40).background(ListeningBackdrop())
    }
}
