import Domain
import Spotify
import SwiftUI

struct TrackTable: View {
    @Bindable var model: Workspace
    let width: CGFloat
    @SceneStorage("track-columns") private var columns = TableColumnCustomization<Song>()
    @FocusState private var active: Bool
    @State private var removal: Set<UUID> = []

    private var responsiveColumns: Binding<TableColumnCustomization<Song>> {
        let available = width - (model.source == .snoozed && width >= 550 ? 140 : 0)
        var hidden: [String] = [
            ("artist", 500.0), ("duration", 385.0), ("plays", 580.0), ("album", 705.0),
            ("year", 788.0), ("added", 890.0), ("number", 560.0),
        ]
        .compactMap { id, minimum in available < minimum ? id : nil }
        if width < 550 { hidden.append("snooze") }
        if model.source == .search { hidden.append("added") }
        if !model.sound.popularityReady || available < (model.source == .search ? 875 : 995) {
            hidden.append("popularity")
        }
        if model.demo { hidden.append(contentsOf: ["plays", "year", "album", "number", "popularity"]) }
        if model.demo, width >= 640 { hidden.removeAll { $0 == "added" } }
        return Binding {
            var value = columns
            for key in hidden { value[visibility: key] = .hidden }
            return value
        } set: { value in
            var preferred = value
            for key in hidden { preferred[visibility: key] = columns[visibility: key] }
            columns = preferred
        }
    }

    @TableColumnBuilder<Song, ColumnSort>
    private var contentColumns: some TableColumnContent<Song, ColumnSort> {
        TableColumn("Track", sortUsing: ColumnSort(field: .title)) { (song: Song) in
            TrackTitle(song: song, current: model.player.state.track?.id == song.entry.trackID)
        }
        .width(min: 128, ideal: model.demo ? 225 : 148)
        .customizationID("track")
        .disabledCustomizationBehavior(.visibility)
        TableColumn("Artist", sortUsing: ColumnSort(field: .artist)) { (song: Song) in
            Text(song.artist).foregroundStyle(.secondary).lineLimit(1).help(song.artist)
        }
        .width(min: 86, ideal: model.demo ? 150 : 99)
        .customizationID("artist")
        TableColumn("Album", sortUsing: ColumnSort(field: .album)) { (song: Song) in
            Text(song.info?.album ?? "—").foregroundStyle(.secondary).lineLimit(1).help(
                song.info?.album ?? "Album unavailable")
        }
        .width(min: 82, ideal: 102)
        .customizationID("album")
        TableColumn("Year", sortUsing: ColumnSort(field: .year)) { (song: Song) in
            Text(song.info?.releaseYear.map(String.init) ?? "—").monospacedDigit().foregroundStyle(.secondary)
        }
        .width(min: 43, ideal: 47, max: 62)
        .customizationID("year")
        TableColumn("Track #", sortUsing: ColumnSort(field: .number)) { (song: Song) in
            Text(song.info?.trackNumber.map(String.init) ?? "—").monospacedDigit().foregroundStyle(.secondary)
        }
        .width(min: 54, ideal: 67, max: 86)
        .defaultVisibility(.hidden)
        .customizationID("number")
        TableColumn("Duration", sortUsing: ColumnSort(field: .duration)) { (song: Song) in
            Text(song.info?.durationText ?? "—").monospacedDigit().lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .width(min: 68, ideal: 69, max: 90)
        .customizationID("duration")
        TableColumn("My Plays", sortUsing: ColumnSort(field: .plays, order: .reverse)) { (song: Song) in
            Text(song.plays?.formatted() ?? "—").monospacedDigit().lineLimit(1)
                .foregroundStyle(song.plays == nil ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help("Personal total. Right-click to edit or use Library → Import Play Counts. A dash means unknown.")
        }
        .width(min: 68, ideal: 69, max: 100)
        .customizationID("plays")
        TableColumn("Popularity", sortUsing: ColumnSort(field: .popularity, order: .reverse)) { (song: Song) in
            Text(song.popularity?.label ?? "—")
                .monospacedDigit().lineLimit(1)
                .foregroundStyle(song.popularity == nil ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(song.popularity?.explanation ?? "No verified historical Spotify score in Embeat.")
        }
        .width(min: 85, ideal: 98, max: 130)
        .customizationID("popularity")
    }

    @TableColumnBuilder<Song, ColumnSort>
    private var libraryColumns: some TableColumnContent<Song, ColumnSort> {
        TableColumn("Tags") { (song: Song) in
            Chips(tags: song.tags, limit: width >= 560 ? 2 : 1)
        }
        .width(min: 72, ideal: model.demo ? 152 : 86)
        .customizationID("tags")
        TableColumn(model.source == .saved ? "Saved" : "Added", sortUsing: ColumnSort(field: .added, order: .reverse)) {
            (song: Song) in
            if let date = song.dateAdded {
                Text(date, format: .dateTime.month(.abbreviated).day().year(.twoDigits))
                    .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    .help(date.formatted())
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
        .width(min: 82, ideal: 87)
        .customizationID("added")
        TableColumn("Snoozed until", sortUsing: ColumnSort(field: .expires)) { (song: Song) in
            if song.snoozed, let date = song.entry.snoozedUntil {
                Text(date, format: .dateTime.month(.abbreviated).day().hour().minute()).lineLimit(1)
            }
        }
        .width(min: 115, ideal: 126)
        .defaultVisibility(model.source == .snoozed ? .visible : .hidden)
        .customizationID("snooze")
    }

    var body: some View {
        Table(model.songs, selection: $model.selection, sortOrder: $model.sort, columnCustomization: responsiveColumns) {
            contentColumns
            libraryColumns
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.defaultMinListRowHeight, 33)
        .focused($active)
        .onChange(of: active) { model.tableFocused = active }
        .accessibilityLabel("Tracks")
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let entry = model.entries(for: ids).first {
                Button("Play", systemImage: "play.fill") { model.play(entry.trackID) }
                if model.player.adapter.capabilities.selectionLimit > 1 {
                    Button("Play from Here") { model.player.playAll(model.songs, startingAt: entry.id) }
                    if ids.count > 1 {
                        Button("Play Selection") {
                            model.player.playAll(model.songs.filter { ids.contains($0.id) }, startingAt: nil)
                        }
                    }
                }
                if !model.demo {
                    Link("Open in Spotify", destination: entry.trackID.url)
                }
                if ids.count == 1 {
                    if let track = model.info(for: entry.trackID), model.spotify.connected {
                        StartTimeActions(model: model, track: track)
                        ArtistAppearances(model: model, credits: track.credits)
                    }
                    if model.player.adapter.capabilities.canQueue {
                        Button("Add to Spotify Queue", systemImage: "text.append") { model.player.enqueue(entry.trackID) }
                            .disabled(model.player.busy)
                    }
                    ForEach(Reaction.allCases, id: \.self) { reaction in
                        Button(
                            entry.reaction == reaction ? "Remove from \(reaction.collection)" : reaction.verb,
                            systemImage: reaction.icon
                        ) { model.react(reaction, to: entry) }
                        .disabled(!model.canKeep(entry))
                    }
                }
                Divider()
                Group {
                    Button("Tag…", systemImage: "tag") { model.sheet = .tags(model.entries(for: ids)) }
                    if ids.count == 1, !model.demo {
                        Button("Edit My Plays…", systemImage: "number") { model.sheet = .playCounts(entry.trackID) }
                    }
                    if model.spotify.connected, !model.source.isProviderSource {
                        Button("Load Spotify Details", systemImage: "arrow.down.circle") {
                            model.loadDetails(for: ids)
                        }.disabled(ids.count > 100 || model.spotify.loading)
                    }
                    if model.entries(for: ids).allSatisfy(model.isPersonal) {
                        Button("Snooze…", systemImage: "moon.zzz") { model.sheet = .snooze(ids) }
                        if entry.isSnoozed(at: model.now) {
                            Button("End Snooze") { model.snooze(ids, until: nil) }
                        }
                        Divider()
                        Button("Remove from Cadence…", systemImage: "trash", role: .destructive) { removal = ids }
                    } else {
                        Button("Add to Cadence") { model.addToLibrary(model.entries(for: ids)) }
                    }
                }.disabled(!model.editable)
            }
        } primaryAction: { ids in
            if let entry = model.entries(for: ids).first { model.play(entry.trackID) }
        }
        .confirmationDialog(
            "Remove \(removal.count) from Cadence?",
            isPresented: Binding(get: { !removal.isEmpty }, set: { if !$0 { removal = [] } })
        ) {
            Button("Remove from Cadence", role: .destructive) { model.remove(removal) }
        } message: {
            Text("This removes their personal labels and tag assignments. Your Spotify library stays unchanged.")
        }
        .onChange(of: model.focusTable, initial: true) { old, new in
            guard old != new || model.source != .search else { return }
            // The previous library can still own the first responder while SwiftUI replaces its table.
            Task { @MainActor in
                await Task.yield()
                guard model.sheet == nil, model.focusTable == new else { return }
                active = true
            }
        }
        .overlay { if model.songs.isEmpty { EmptyTracks(model: model) } }
    }
}

private struct TrackTitle: View {
    let song: Song
    let current: Bool
    var body: some View {
        HStack(spacing: 8) {
            if current {
                Image(systemName: "waveform").accessibilityLabel("Current track")
            }
            if let reaction = song.entry.reaction {
                Image(systemName: reaction.icon + ".fill").foregroundStyle(Ink.action)
                    .accessibilityLabel(reaction.collection)
            }
            Text(song.title).fontWeight(current ? .semibold : .regular).lineLimit(1)
                .help(song.title)
            if song.info?.explicit == true {
                Image(systemName: "e.square.fill").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("Explicit").help("Explicit")
            }
            if song.snoozed, let expiry = song.entry.snoozedUntil {
                Image(systemName: "moon.zzz.fill").foregroundStyle(.secondary)
                    .help("Snoozed until \(expiry.formatted())")
                    .accessibilityLabel("Snoozed until \(expiry.formatted())")
            }
        }.frame(minHeight: 31)
    }
}

struct EmptyTracks: View {
    let model: Workspace
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        if !model.filter.isEmpty {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } description: {
                Text("Try a shorter title or clear the filter.")
            } actions: {
                Button("Clear Filter") { model.filter = "" }
            }
        } else if case .reaction(let reaction) = model.source {
            ContentUnavailableView {
                Label(reaction.collection, systemImage: reaction.icon)
            } description: {
                Text("Choose \(reaction.verb) on a track to keep it here. This only affects Cadence.")
            } actions: {
                if model.player.state.track != nil { Button("Now Playing") { model.showPlayback() } }
                if model.spotify.sources.contains(.saved) {
                    Button("Saved Tracks") { model.navigate(to: .saved) }
                } else {
                    Button("All Tracks") { model.navigate(to: .all) }
                }
            }
        } else if model.library.entries.isEmpty && !model.demo {
            ContentUnavailableView {
                Label("No tracks yet", systemImage: "music.note.list").foregroundStyle(.primary)
            } description: {
                Text(
                    model.spotify.connected
                        ? "Add or tag a Spotify track to see it in All Tracks."
                        : "Paste Spotify links or connect to browse your music.")
            } actions: {
                if model.spotify.connected {
                    if model.spotify.sources.contains(.saved) {
                        Button("Saved Tracks") { model.navigate(to: .saved) }
                            .buttonStyle(.borderedProminent)
                    }
                    if model.spotify.sources.contains(.playlists) {
                        Button("Playlists") { model.navigate(to: .playlists) }
                    }
                    Button("Search Spotify") { model.navigate(to: .search) }
                } else {
                    Button("Import Tracks…") { model.sheet = .paste("") }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.editable)
                    Button("Connect Spotify…") { openSettings() }
                    Button("Explore Demo Library") { Task { await model.open(demo: true) } }
                        .buttonStyle(.link)
                }
            }
        } else if model.source == .snoozed {
            ContentUnavailableView {
                Label("Nothing snoozed", systemImage: "moon.zzz")
            } description: {
                Text("Select tracks in All Tracks and press S to hide them temporarily.")
            } actions: {
                Button("All Tracks") { model.navigate(to: .all) }
            }
        } else {
            ContentUnavailableView {
                Label("No matches", systemImage: "music.note.list")
            } description: {
                Text(
                    model.playlist != nil
                        ? "Inspect excluded tracks in the rule editor." : "Change tags in All Tracks to update this view.")
            } actions: {
                if let playlist = model.playlist {
                    Button("Edit Rules…") { model.sheet = .rule(playlist, new: false) }
                }
                Button("All Tracks") { model.navigate(to: .all) }
            }
        }
    }
}

struct TrackInspector: View {
    let model: Workspace
    @State private var label = ""
    @FocusState private var editing: Bool
    var body: some View {
        if let song = model.single, !model.isPersonal(song.entry) {
            ContentUnavailableView {
                Text(song.title)
            } description: {
                Text("Add to Cadence to set a label or snooze. Tagging will also add this track.")
            } actions: {
                Button("Add to Cadence") { model.addToLibrary([song.entry]) }
                Button("Tag…") { model.sheet = .tags([song.entry]) }
                SpotifyCredit(track: song.entry.trackID)
            }
        } else if let song = model.single {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(song.title).font(.title3.bold()).textSelection(.enabled)
                        if !song.artist.isEmpty { Text(song.artist).foregroundStyle(.secondary) }
                        if !model.demo { Link("Open in Spotify ↗", destination: song.entry.trackID.url).font(.callout) }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Personal label").font(.headline)
                        TextField("Add a label", text: $label).accessibilityLabel("Personal label").focused($editing)
                            .onSubmit { save(song) }
                            .onExitCommand {
                                label = song.entry.label
                                editing = false
                            }
                        if label != song.entry.label {
                            HStack {
                                Button("Cancel") { label = song.entry.label }
                                Button("Save") { save(song) }.buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Tags").font(.headline)
                            Spacer()
                            Button("Edit…") { model.sheet = .tags([song.entry]) }
                        }
                        if song.tags.isEmpty { Text("Press T to tag this track.").foregroundStyle(.secondary) }
                        ForEach(model.library.groups.map { Optional($0.id) } + [nil], id: \.self) { group in
                            let tags = song.tags.filter { $0.groupID == group }
                            if !tags.isEmpty {
                                Text(model.library.groups.first { $0.id == group }?.name ?? "Ungrouped")
                                    .font(.caption).foregroundStyle(.secondary)
                                ForEach(tags) { tag in
                                    HStack {
                                        Button(tag.name) { model.navigate(to: .tag(tag.id)) }.buttonStyle(.link)
                                        Spacer()
                                        Button("Remove \(tag.name)", systemImage: "xmark") {
                                            model.changeTags([song.entry], adding: [], removing: [tag.id])
                                        }.buttonStyle(.borderless).labelStyle(.iconOnly)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    if song.snoozed, let expiry = song.entry.snoozedUntil {
                        Label("Until \(expiry.formatted())", systemImage: "moon.zzz")
                        Button("End Snooze") { model.snooze([song.id], until: nil) }
                    } else {
                        Button("Snooze…", systemImage: "moon.zzz") { model.sheet = .snooze([song.id]) }
                    }
                    Text("Added \(song.entry.addedAt.formatted())").font(.callout).foregroundStyle(.secondary)
                    if let playlist = model.playlist {
                        Divider()
                        Text("Why this matches").font(.headline)
                        let lines = playlist.rule.explain(
                            song.entry, tags: model.library.tags, groups: model.library.groups, at: model.now)
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Label(line.text, systemImage: line.passed ? "checkmark.circle" : "xmark.circle")
                                .font(.callout).padding(.leading, CGFloat(line.depth * 8))
                                .accessibilityLabel((line.passed ? "Pass. " : "Fail. ") + line.text)
                        }
                    }
                }
                .padding(18)
            }
            .disabled(!model.editable)
            .onChange(of: song.entry, initial: true) { label = song.entry.label }
        } else if model.selection.count > 1 {
            ContentUnavailableView {
                Label("\(model.selection.count) selected", systemImage: "checklist")
            } actions: {
                Button("Edit Tags…") { model.sheet = .tags(model.selected) }
                Button("Snooze…") { model.sheet = .snooze(model.selection) }.disabled(!model.canSnooze)
            }.disabled(!model.editable)
        } else {
            ContentUnavailableView(
                "Select a track", systemImage: "sidebar.right", description: Text("Edit its label and tags here."))
        }
    }

    private func save(_ song: Song) {
        if label != song.entry.label { model.rename(song.id, to: label) }
        editing = false
    }
}

private struct Chips: View {
    let tags: [Tag]
    let limit: Int

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tags.prefix(limit)) { tag in
                Text(tag.name)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.16), in: .rect(cornerRadius: 5))
            }
            if tags.count > limit {
                Text("+\(tags.count - limit)").foregroundStyle(.secondary).font(.caption)
            }
        }
        .lineLimit(1)
        .help(tags.map(\.name).joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tags.map(\.name).joined(separator: ", "))
    }
}
