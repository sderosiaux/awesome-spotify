import Domain
import SwiftUI

extension Source {
    var symbol: String {
        switch self {
        case .all: "music.note.list"
        case .untagged: "tag.slash"
        case .snoozed: "moon.zzz"
        case .tag: "tag"
        case .playlist: "wand.and.stars"
        case .search: "safari.fill"
        case .saved: "square.and.arrow.down"
        case .playlists: "music.note.square.stack"
        case .reaction(let reaction): reaction.icon + ".fill"
        }
    }
}

struct Sidebar: View {
    struct Location: Hashable {
        var source: Source
        var pinned = false
        var stage: ListeningStage = .library
    }

    let model: Workspace
    @Environment(\.openSettings) private var openSettings
    @State private var pinnedSelection: Source?
    @State private var removing: SmartPlaylist?
    @AppStorage("sidebarOrganize") private var organize = false
    var body: some View {
        VStack(spacing: 0) {
            List(
                selection: Binding<Location?>(
                    get: {
                        if model.exploring && model.spotify.connected { return Location(source: .search) }
                        if model.stage != .library { return Location(source: .all, stage: model.stage) }
                        return Location(
                            source: model.source,
                            pinned: pinnedSelection == model.source && model.library.pins.contains(model.source))
                    },
                    set: { location in
                        guard let location else { return }
                        if location.stage == .moments {
                            model.showMoments()
                            return
                        }
                        if location.stage == .albums {
                            model.showAlbums()
                            return
                        }
                        if location.stage == .picks {
                            model.stage = .picks
                            return
                        }
                        if location.stage == .nowPlaying {
                            model.showPlayback()
                            return
                        }
                        pinnedSelection = location.pinned ? location.source : nil
                        if location.source != model.source {
                            model.navigate(to: location.source)
                        } else {
                            model.stage = .library
                        }
                    })
            ) {
                Section {
                    if model.spotify.connected { item(.search) }
                    Label("Now Playing", systemImage: "waveform")
                        .tag(Location(source: .all, stage: .nowPlaying))
                    if model.spotify.connected {
                        Label("Moments", systemImage: "waveform.badge.magnifyingglass")
                            .tag(Location(source: .all, stage: .moments))
                            .help("Explore from a point in a track or replay a saved moment (⌘6)")
                    }
                    if model.offersPicks {
                        Label("Cadence Picks", systemImage: "sparkles")
                            .tag(Location(source: .all, stage: .picks))
                            .help("Find new tracks using your Loves and Passes (⌘4)")
                    }
                    if model.spotify.connected {
                        Label("Discover Albums", systemImage: "rectangle.stack.fill")
                            .tag(Location(source: .all, stage: .albums))
                            .help("New releases, hidden gems and artist appearances (⌘5)")
                    }
                    ForEach([Reaction.love, .later], id: \.self) { reaction in
                        item(.reaction(reaction), count: model.library.entries.count { $0.reaction == reaction })
                    }
                }
                if !model.library.pins.isEmpty {
                    Section("Pinned") {
                        ForEach(model.library.pins, id: \.self) { location in
                            if model.locations.contains(location) { item(location, pinned: true) }
                        }.onMove(perform: model.movePins)
                    }
                }
                Section("Library") {
                    item(.all, count: model.library.entries.count)
                    ForEach(model.spotify.sources.filter { $0 != .search }, id: \.self) { item($0) }
                    DisclosureGroup(isExpanded: $organize) {
                        ForEach([Source.untagged, .snoozed, .reaction(.pass)], id: \.self) { source in
                            item(source, count: model.library.results(for: source, at: model.now).count)
                        }
                    } label: {
                        Label("Organize", systemImage: "tray.full")
                    }
                }
                if !model.library.playlists.isEmpty {
                    Section {
                        ForEach(model.library.playlists) { item(.playlist($0.id)) }
                    } header: {
                        header("Smart Playlists", action: "New Smart Playlist", symbol: "plus", perform: model.newPlaylist)
                    }
                }
                if !model.library.tags.isEmpty {
                    Section {
                        ForEach(model.library.tags.filter { $0.groupID == nil }) { item(.tag($0.id)) }
                        ForEach(model.library.groups) { group in
                            let tags = model.library.tags.filter { $0.groupID == group.id }
                            if !tags.isEmpty {
                                DisclosureGroup {
                                    ForEach(tags) { item(.tag($0.id)) }
                                } label: {
                                    Label(group.name, systemImage: "folder")
                                }
                            }
                        }
                    } header: {
                        header("Tags", action: "Manage Tags", symbol: "ellipsis.circle") { model.sheet = .manageTags }
                    }
                }
            }
            .listStyle(.sidebar)
            .onChange(of: model.source, initial: true) {
                if [Source.untagged, .snoozed, .reaction(.pass)].contains(model.source) { organize = true }
            }
            Divider()
            Menu {
                Button(model.demo ? "Open Personal Library" : "Explore Demo Library") {
                    Task { await model.open(demo: !model.demo) }
                }
                Button("New Smart Playlist…", action: model.newPlaylist).disabled(!model.editable)
                Button("Manage Tags…") { model.sheet = .manageTags }.disabled(!model.editable)
                Button("Settings…") { openSettings() }
            } label: {
                Label(
                    model.demo ? "Demo Library" : "Personal Library",
                    systemImage: model.demo ? "testtube.2" : "internaldrive"
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .menuStyle(.borderlessButton).padding(14)
        }
        .confirmationDialog(
            "Delete smart playlist?",
            isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), presenting: removing
        ) { list in
            Button("Delete “\(list.name)”", role: .destructive) { model.edit { $0.removePlaylist(list.id) } }
        } message: { _ in
            Text("The tracks and tags stay in your library.")
        }
    }

    private func header(_ title: String, action: String, symbol: String, perform: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(action, systemImage: symbol, action: perform)
                .buttonStyle(.borderless).labelStyle(.iconOnly).help(action).disabled(!model.editable)
        }
    }

    private func item(_ source: Source, pinned: Bool = false, count: Int = 0) -> some View {
        Label(model.title(source), systemImage: source.symbol)
            .lineLimit(1)
            .badge(count)
            .contextMenu {
                Button(model.library.pins.contains(source) ? "Unpin" : "Pin") { model.togglePin(source) }
                    .disabled(!model.editable)
                if case .playlist(let id) = source, let list = model.library.playlists.first(where: { $0.id == id }) {
                    Button("Edit Rules…") { model.sheet = .rule(list, new: false) }.disabled(!model.editable)
                    Button("Delete…", role: .destructive) { removing = list }.disabled(!model.editable)
                }
                if case .tag(let id) = source {
                    Button("Manage Tags…") { model.sheet = .editTag(id) }.disabled(!model.editable)
                }
            }
            .tag(Location(source: source, pinned: pinned))
    }
}
