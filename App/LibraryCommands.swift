import Domain
import Spotify
import Storage
import SwiftUI
import UniformTypeIdentifiers

struct LibraryCommands: Commands {
    let model: Workspace
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandMenu("Library") {
            Button("Search or Ask Cadence…") {
                openWindow(id: "library")
                model.focusCommands += 1
            }.keyboardShortcut("k").disabled(model.sheet != nil)
            Button("Back in Exploration") { model.travel(forward: false) }
                .keyboardShortcut("[").disabled(!model.canTravel || model.trail.previous.isEmpty || model.sheet != nil)
            Button("Forward in Exploration") { model.travel(forward: true) }
                .keyboardShortcut("]").disabled(!model.canTravel || model.trail.next.isEmpty || model.sheet != nil)
            Button("Mini-Player") { openWindow(id: "mini") }.keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Show Listening View") {
                model.stage = .library
                model.tableMode = false
                model.focusTable += 1
            }.keyboardShortcut("1").disabled(model.sheet != nil)
            Button("Show Table") {
                model.stage = .library
                model.tableMode = true
                model.focusTable += 1
            }.keyboardShortcut("2").disabled(model.sheet != nil)
            Button("Now Playing") { model.showPlayback() }
                .keyboardShortcut("3").disabled(model.sheet != nil)
            Button("Cadence Picks") { model.stage = .picks }
                .keyboardShortcut("4").disabled(!model.offersPicks || model.sheet != nil)
            Button("Discover Albums") { model.showAlbums() }
                .keyboardShortcut("5").disabled(!model.spotify.connected || model.sheet != nil)
            Button("Explore This Moment") { model.showMoments() }
                .keyboardShortcut("6").disabled(!model.spotify.connected || model.sheet != nil)
            Button("Love This Moment") { model.lovePlayingMoment() }
                .keyboardShortcut("6", modifiers: [.command, .option])
                .disabled(!model.spotify.connected || model.player.state.progressMS == nil || model.moments.saving || model.sheet != nil)
            Divider()
            Button("Undo Library Edit", action: model.undo).disabled(!model.snapshot.canUndo || model.sheet != nil)
            Button("Redo Library Edit", action: model.redo).disabled(!model.snapshot.canRedo || model.sheet != nil)
            Divider()
            if model.snapshot.readOnlyReason == nil {
                Button("Import Play Counts…") { model.sheet = .playCounts(nil) }
                    .disabled(model.demo || !model.editable || model.sheet != nil)
                Button("Back Up Library…") { model.export() }
                    .disabled(!model.editable || model.sheet != nil)
                Button("Restore Library…") { model.restorePreview() }
                    .disabled(!model.editable || model.sheet != nil)
            } else {
                Button("Export Database Copy…") { model.export() }
            }
        }
    }
}

extension Workspace {
    func export() {
        guard let store else { return }
        let raw = snapshot.readOnlyReason != nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = raw ? "Cadence Recovery.sqlite" : demo ? "Cadence Demo.json" : "Cadence Library.json"
        panel.message =
            raw
            ? "Choose a new file name for a complete database copy."
                : "Includes personal links and edits. Spotify-sourced entries, moments, sound profiles, artwork and credentials are excluded."
        panel.allowedContentTypes = raw ? [.database] : [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                if raw {
                    try await store.exportDatabase(to: url)
                } else {
                    let data = try await store.backup()
                    try await Task.detached { try data.write(to: url, options: .atomic) }.value
                }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func restorePreview() {
        guard let store else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let data = try await Task.detached { try Data(contentsOf: url) }.value
                let candidate = try await store.preview(data)
                guard self.store === store else { return }
                sheet = .restore(data, candidate)
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

struct RestorePreview: View {
    let model: Workspace
    let data: Data
    let candidate: Library
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Restore Library", systemImage: "arrow.counterclockwise.circle").font(.title2.bold())
            Text(
                "This backup will replace the current library, including any tracks added from Spotify. You can undo the restore."
            )
            .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .trailing, horizontalSpacing: 26, verticalSpacing: 7) {
                GridRow {
                    Text("Contents").gridColumnAlignment(.leading)
                    Text("Current")
                    Text("Backup")
                }.font(.headline)
                GridRow {
                    Text("Tracks")
                    Text("\(model.library.entries.count)")
                    Text("\(candidate.entries.count)")
                }
                GridRow {
                    Text("Tags")
                    Text("\(model.library.tags.count)")
                    Text("\(candidate.tags.count)")
                }
                GridRow {
                    Text("Groups")
                    Text("\(model.library.groups.count)")
                    Text("\(candidate.groups.count)")
                }
                GridRow {
                    Text("Smart playlists")
                    Text("\(model.library.playlists.count)")
                    Text("\(candidate.playlists.count)")
                }
                GridRow {
                    Text("Pins")
                    Text("\(model.library.pins.count)")
                    Text("\(candidate.pins.count)")
                }
                GridRow {
                    Text("Personal play counts")
                    Text("\(model.library.playCounts?.values.count ?? 0)")
                    Text("\(candidate.playCounts?.values.count ?? 0)")
                }
                GridRow {
                    Text("Active snoozes")
                    Text("\(model.library.results(for: .snoozed, at: model.now).count)")
                    Text("\(candidate.results(for: .snoozed, at: model.now).count)")
                }
            }.monospacedDigit()
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Replace Library", role: .destructive) {
                    model.perform { try await $0.restore(data) }
                    dismiss()
                }
            }
        }.padding(22).frame(width: 420)
    }
}

struct CommandField: View {
    let model: Workspace
    @Environment(\.openWindow) private var openWindow
    @State private var draft: String?
    @State private var commands = false
    @State private var blending = false
    @State private var filtering = false
    @State private var prediction: CadenceCommand?
    @State private var lookup: Task<Void, Never>?
    @State private var submitWhenReady = false
    @State private var review: CommandChoice?
    @State private var index = 0
    @State private var compact = false
    @FocusState private var focused: Bool

    private var browser: SpotifyBrowser { model.spotify }
    private var albums: AlbumBrowser { browser.albums }
    private var tracks: Bool { model.stage == .library && model.source == .search }
    private var browsing: Bool { model.stage == .albums && !albums.showingTracks && albums.artist == nil }
    private var global: Bool { commands || (!tracks && !browsing) }
    private var localFilter: Bool {
        !commands && model.stage == .library && !tracks && (filtering || !model.filter.isEmpty)
    }
    private var savedQuery: String {
        localFilter ? model.filter : tracks ? browser.search.text : browsing ? albums.text : ""
    }
    private var query: String { draft ?? savedQuery }

    private var prompt: String {
        if blending { return "What style should we mix in?" }
        if localFilter { return "Filter these tracks" }
        if !global && browsing {
            if albums.choosingArtist { return "Find an artist" }
            if albums.shelf == .hiddenGems { return "Album, artist or keyword" }
            return "New releases by genre, mood or artist"
        }
        if !browser.connected { return "Find a track or ask Cadence" }
        if model.exploring {
            return "Change the sound or jump somewhere new"
        }
        return "Search by song, artist or feeling"
    }

    private var method: SearchIntelligence? {
        if let prediction, prediction.action != .name && prediction.action != .style { return prediction.method }
        if !global && !query.isEmpty {
            return tracks ? browser.search.intelligence : albums.intelligence
        }
        return prediction?.method ?? .current
    }

    private var suggestions: [CommandChoice] {
        guard focused && !localFilter else { return [] }
        if let prediction, let proposal = model.proposal(for: prediction) { return [proposal] }
        guard global, draft != nil || commands else { return [] }
        if blending || lookup != nil { return [] }
        var options = matches(for: query)
        let term = prediction?.term.cleanedName ?? ""
        if browser.connected, !query.cleanedName.isEmpty, prediction?.action != .unsupported {
            let text = term.isEmpty ? query.cleanedName : term
            let choice = CommandChoice(title: "Search Spotify for “\(text)”", symbol: "magnifyingglass", detail: "Tracks") {
                model.searchSpotify(text)
            }
            if options.isEmpty || (prediction?.action == .style && options.first?.title.nameKey != text.nameKey) {
                options.insert(choice, at: 0)
            } else {
                options.append(choice)
            }
        }
        return options
    }

    private func matches(for query: String) -> [CommandChoice] {
        let key = query.nameKey
        var options: [CommandChoice] = []
        if model.offersPicks {
            options.append(CommandChoice(title: "Cadence Picks", symbol: "sparkles", detail: "⌘4") { model.stage = .picks })
        }
        if model.spotify.connected {
            options.append(
                CommandChoice(title: "Discover Albums", symbol: "rectangle.stack.fill", detail: "⌘5") { model.showAlbums() }
            )
        }
        options.append(CommandChoice(title: "Now Playing", symbol: "waveform", detail: "⌘3", action: model.showPlayback))
        for source in model.locations {
            var text = model.title(source)
            let category: String
            switch source {
            case .tag(let id):
                if let tag = model.library.tags.first(where: { $0.id == id }) { text = model.library.tagOption(tag) }
                category = "Tag"
            case .playlist: category = "Smart Playlist"
            default: category = "Go to"
            }
            options.append(
                CommandChoice(title: text, symbol: source.symbol, detail: category) { model.navigate(to: source) })
        }
        if model.editable {
            if !model.demo {
                options.append(
                    CommandChoice(title: "Import Tracks", symbol: "square.and.arrow.down", detail: "⌘I") {
                        model.sheet = .paste("")
                    })
            }
            options.append(
                CommandChoice(title: "New Smart Playlist", symbol: "plus", detail: "⇧⌘N", action: model.newPlaylist))
            options.append(CommandChoice(title: "Manage Tags", symbol: "tag", detail: "Edit") { model.sheet = .manageTags })
            if !model.selection.isEmpty {
                options.append(
                    CommandChoice(title: "Tag Selection", symbol: "tag", detail: "T") {
                        model.sheet = .tags(model.selected)
                    })
                if model.canSnooze {
                    options.append(
                        CommandChoice(title: "Snooze Selection", symbol: "moon.zzz", detail: "S") {
                            model.sheet = .snooze(model.selection)
                        })
                }
                options.append(
                    CommandChoice(title: "Play Track", symbol: "play.fill", detail: "↵") {
                        if let entry = model.selected.first { model.play(entry.trackID) }
                    })
            }
        }
        options.append(CommandChoice(title: "Mini-Player", symbol: "macwindow", detail: "⇧⌘M") { openWindow(id: "mini") })
        if !key.isEmpty {
            options = options.filter { $0.title.nameKey.contains(key) }
            for entry in model.library.entries {
                let label = entry.label.isEmpty ? entry.linkTitle : entry.label
                guard
                    label.localizedCaseInsensitiveContains(key)
                        || entry.trackID.rawValue.localizedCaseInsensitiveContains(key)
                else { continue }
                options.append(
                    CommandChoice(title: label, symbol: "music.note", detail: entry.linkTitle) {
                        model.navigate(to: .all)
                        model.selection = [entry.id]
                    })
                if options.count > 100 { break }
            }
            options.sort { $0.title.nameKey.hasPrefix(key) && !$1.title.nameKey.hasPrefix(key) }
        }
        return options
    }

    var body: some View {
        let options = suggestions
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if lookup != nil {
                    ProgressView().controlSize(.small).frame(width: 16).accessibilityLabel("Reading your request")
                } else {
                    Image(systemName: blending ? "arrow.triangle.merge" : "magnifyingglass").foregroundStyle(
                        blending ? Ink.action : Ink.quiet
                    ).frame(width: 16)
                }
                TextField(
                    prompt,
                    text: Binding(
                        get: { query },
                        set: { [displayed = query] value in
                            // AppKit can echo the previous editor value as a view resigns focus during navigation.
                            guard focused, value != displayed, displayed == query else { return }
                            edit(value)
                        })
                )
                .textFieldStyle(.plain).font(.system(size: 15)).focused($focused)
                .accessibilityLabel(localFilter ? "Filter tracks" : "Search or ask Cadence")
                .onSubmit { submit() }
                .onExitCommand {
                    if localFilter { model.filter = "" }
                    finish()
                }
                .onKeyPress(.downArrow) {
                    guard !options.isEmpty else { return .ignored }
                    index = min(index + 1, options.count - 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard !options.isEmpty else { return .ignored }
                    index = max(0, index - 1)
                    return .handled
                }
                if !query.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") {
                        edit("")
                        focused = true
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.quiet).labelStyle(.iconOnly)
                }
                if localFilter {
                    Label("This view", systemImage: "line.3.horizontal.decrease").font(.caption).foregroundStyle(Ink.quiet)
                } else if focused, !query.isEmpty, let method, method != .direct {
                    SearchMethodBadge(method: method, compact: compact)
                }
                if !focused && !compact {
                    Text("⌘K").font(.caption.weight(.medium)).foregroundStyle(Ink.quiet)
                        .help("Search and commands")
                }
            }
            .padding(.horizontal, 12).frame(minWidth: 110, maxWidth: .infinity, minHeight: 39)
            .background(Ink.glaze, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(
                    focused ? Ink.action : Ink.type.opacity(0.14), lineWidth: focused ? 1.5 : 1
                )
                .allowsHitTesting(false)
            }
            .onGeometryChange(for: Bool.self, of: { $0.size.width < 440 }, action: { compact = $0 })
            if !options.isEmpty {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(options.enumerated()), id: \.offset) { position, option in
                                Button {
                                    choose(option)
                                } label: {
                                    HStack(spacing: 9) {
                                        Image(systemName: option.symbol).foregroundStyle(Ink.action).frame(width: 20)
                                        Text(option.title).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        if !compact { Text(option.detail).font(.callout).foregroundStyle(Ink.quiet) }
                                        if position == index && option.action != nil {
                                            Image(systemName: "return").foregroundStyle(Ink.quiet)
                                        }
                                    }
                                    .padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
                                    .background(
                                        position == index ? Ink.action.opacity(0.09) : .clear, in: .rect(cornerRadius: 8))
                                }.buttonStyle(.plain).disabled(option.action == nil).id(position).help(option.title)
                                    .accessibilityIdentifier("command-suggestion-\(position)")
                            }
                        }
                    }
                    .frame(height: CGFloat(min(4, options.count)) * 34)
                    .onChange(of: index) { reader.scrollTo(index) }
                }
            } else if focused, draft != nil, lookup == nil, !query.isEmpty, global || prediction?.action == .unsupported {
                Text(
                    query == "+ "
                        ? "Type a style to blend with this track, then press Return."
                        : "Try a track, tag or command such as “Show my favorites”."
                )
                .font(.callout).foregroundStyle(Ink.quiet).padding(.horizontal, 8)
            }
        }
        .foregroundStyle(Ink.type)
        .onChange(of: model.focusCommands) {
            reset()
            commands = true
            draft = ""
            blending = model.blendNextRequest
            model.blendNextRequest = false
            focused = true
        }
        .onChange(of: model.focusSearch, initial: true) {
            if model.focusSearch > 0 {
                reset()
                filtering = !tracks && !browsing
                focused = true
                model.focusSearch = 0
            }
        }
        .onChange(of: model.source) {
            reset()
            focused = tracks && !model.exploreHome
        }
        .onChange(of: model.stage) {
            reset()
            focused = false
        }
        .onChange(of: model.focusTable) { focused = false }
        .onChange(of: albums.shelf) { reset() }
        .onChange(of: savedQuery) { if lookup == nil && !commands { draft = nil } }
        .onChange(of: focused) { if !focused && !submitWhenReady { reset() } }
        .onAppear { if tracks && !model.exploreHome { focused = true } }
        .onDisappear { reset() }
        .confirmationDialog(
            review?.title ?? "Review action",
            isPresented: Binding(
                get: { review != nil }, set: { if !$0 { review = nil } }), titleVisibility: .visible, presenting: review
        ) { action in
            Button("Confirm") { action.action?() }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.confirmation ?? "")
        }
    }

    private func reset() {
        lookup?.cancel()
        lookup = nil
        submitWhenReady = false
        index = 0
        prediction = nil
        draft = nil
        commands = false
        blending = false
        filtering = false
    }

    private func finish() {
        reset()
        focused = false
        model.focusTable += 1
    }

    private func choose(_ option: CommandChoice) {
        guard let action = option.action else { return }
        finish()
        if option.confirmation != nil { review = option } else { action() }
    }

    private func submit() {
        if localFilter {
            finish()
            return
        }
        if lookup != nil && index == 0 {
            submitWhenReady = true
            return
        }
        let options = suggestions
        if options.indices.contains(index) {
            choose(options[index])
        } else if !global, prediction?.action != .unsupported {
            finish()
        }
    }

    private func edit(_ text: String) {
        if localFilter {
            model.filter = text
            return
        }
        lookup?.cancel()
        lookup = nil
        submitWhenReady = false
        draft = text
        prediction = nil
        index = 0
        if !global {
            if tracks { browser.pauseSearch() } else { albums.cancel() }
        }
        if text.cleanedName.isEmpty {
            if !global { search("") }
            return
        }
        lookup = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(85))
                if tracks, !global, !text.nameKey.hasPrefix("goto "), !text.contains("+") {
                    var input = browser.search
                    input.text = text
                    input.asKeywords = false
                    if (try? await model.searchOnMac(input)) == true {
                        lookup = nil
                        if submitWhenReady { finish() }
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(265))
                let request = try await CadenceCommand.interpret(blending ? "+ " + text : text)
                try Task.checkCancellation()
                guard draft == text else { return }
                prediction = request
                lookup = nil
                if !global && (request.action == .style || request.action == .name) {
                    search(request.term)
                }
                if submitWhenReady {
                    submitWhenReady = false
                    submit()
                }
            } catch { return }
        }
    }

    private func search(_ text: String) {
        if tracks {
            var input = browser.search
            input.text = text
            input.asKeywords = false
            model.searchSpotify(input)
        } else if browsing {
            albums.search(text, in: browser)
        }
    }
}

struct PlayCountSheet: View {
    let model: Workspace
    let track: TrackID?
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var preview: PlayCounts?
    @State private var issue: String?
    @State private var reading = false
    @State private var confirmingRemoval = false
    @FocusState private var editing: Bool

    private var valid: Bool {
        if track != nil {
            return input.isEmpty || (input.utf8.allSatisfy { (48...57).contains($0) } && Int(input) != nil)
        }
        return preview != nil && !reading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(track == nil ? "Import Play Counts" : "My Plays", systemImage: "number").font(.title2.bold())
            if let track {
                Text(model.songs.first { $0.entry.trackID == track }?.title ?? track.uri).lineLimit(2)
                TextField("Unknown", text: $input).textFieldStyle(.roundedBorder).focused($editing)
                    .accessibilityLabel("Personal play count")
                    .onAppear {
                        input = model.library.playCounts?[track].map(String.init) ?? ""
                        editing = true
                    }
                Text("Enter your own total or leave it blank for unknown. Cadence doesn’t count playback automatically.")
                    .foregroundStyle(.secondary)
            } else {
                Text(
                    "Choose a CSV or TSV with two columns, a Spotify track URI, link or ID and your personal total. Use one row per track."
                )
                Text("spotify_uri,plays").monospaced().textSelection(.enabled)
                HStack {
                    Button("Choose File…", action: chooseFile).disabled(reading)
                    if reading { ProgressView().controlSize(.small) }
                    if let preview { Text("\(preview.values.count) totals ready").monospacedDigit() }
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                Text(
                    "Matching totals will be replaced. Other totals stay unchanged. Importing counts doesn’t add tracks to your library."
                )
                .foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                if track == nil, model.library.playCounts != nil {
                    Button("Clear All Counts…", role: .destructive) { confirmingRemoval = true }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(track == nil ? "Import" : "Save") {
                    let value = Int(input)
                    model.edit { [track, preview] library in
                        var counts = library.playCounts ?? PlayCounts()
                        if let track { counts[track] = value } else if let preview { counts.merge(preview) }
                        library.playCounts = counts.values.isEmpty ? nil : counts
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(22).frame(width: 470)
        .confirmationDialog("Clear all personal play counts?", isPresented: $confirmingRemoval) {
            Button("Clear Counts", role: .destructive) {
                model.edit { $0.playCounts = nil }
                dismiss()
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        reading = true
        preview = nil
        issue = nil
        Task {
            defer { reading = false }
            do {
                preview = try await Task.detached {
                    try PlayCounts(text: String(contentsOf: url, encoding: .utf8))
                }.value
            } catch { issue = error.localizedDescription }
        }
    }
}
