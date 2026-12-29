import Domain
import SwiftUI

struct RuleEditor: View {
    let library: Library
    let draft: SmartPlaylist
    let isNew: Bool
    let now: Date
    let onSave: (SmartPlaylist, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var naming: Bool
    @State private var name: String
    @State private var originalName: String?
    @State private var root: RuleNode
    @State private var includeSnoozed: Bool
    @State private var pinned: Bool
    @State private var sort: [Domain.SortKey]
    @State private var limit: String

    init(
        library: Library, draft: SmartPlaylist, isNew: Bool, now: Date,
        onSave: @escaping (SmartPlaylist, Bool) -> Void
    ) {
        self.library = library
        self.draft = draft
        self.isNew = isNew
        self.now = now
        self.onSave = onSave
        _name = State(initialValue: draft.name)
        _root = State(initialValue: RuleNode.root(draft.rule))
        _includeSnoozed = State(initialValue: draft.includeSnoozed)
        _pinned = State(initialValue: library.pins.contains(.playlist(draft.id)))
        _sort = State(initialValue: draft.sort)
        _limit = State(initialValue: draft.limit.map(String.init) ?? "")
    }

    private var edited: SmartPlaylist {
        SmartPlaylist(
            id: draft.id, name: name, rule: root.rule, includeSnoozed: includeSnoozed,
            sort: sort, limit: limit.isEmpty ? nil : Int(limit) ?? 0
        )
    }

    private var taken: Bool {
        library.playlists.contains {
            ($0.id != draft.id || originalName != nil) && $0.name.nameKey == name.nameKey
        }
    }

    private func save() {
        // The default keyboard action can outlive a render of the conditions.
        var result = edited
        guard !result.name.isEmpty, !taken, validationIssue(result) == nil else { return }
        if originalName != nil { result.id = UUID() }
        onSave(result, pinned)
        dismiss()
    }

    var body: some View {
        let playlist = edited
        let issue = validationIssue(playlist)

        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "music.note.list").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(originalName != nil ? "Save a Copy" : isNew ? "New Smart Playlist" : "Edit Smart Playlist")
                        .font(.headline)
                    TextField("Playlist name", text: $name)
                        .focused($naming)
                        .accessibilityLabel("Playlist name")
                }
                Toggle("Pin to sidebar", isOn: $pinned)
            }
            .padding()
            Divider()
            GeometryReader { area in
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            RuleRow(node: root, parent: nil, library: library, presets: presets)
                            Divider()
                            sortOptions
                            HStack {
                                Text("Limit")
                                TextField("All", text: $limit)
                                    .frame(width: 80)
                                    .accessibilityLabel("Maximum tracks, leave blank for all")
                                Text("tracks").foregroundStyle(.secondary)
                                Spacer()
                                Toggle(
                                    "Include snoozed",
                                    isOn: Binding(
                                        get: { playlist.includeSnoozed },
                                        set: { includeSnoozed = $0 }
                                    )
                                )
                                .disabled(playlist.rule.usesActiveSnooze)
                            }
                            if playlist.rule.usesActiveSnooze {
                                Label(
                                    "Snoozed tracks are included because a condition checks for an active snooze.",
                                    systemImage: "moon.zzz"
                                )
                                .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .padding()
                    }
                    .frame(minWidth: 430, idealWidth: 530)
                    Divider()
                    RulePreview(library: library, playlist: playlist, now: now, issue: issue)
                        .frame(width: min(360, max(235, area.size.width * 0.35)))
                        .background(.background)
                }
            }
            Divider()
            HStack(spacing: 10) {
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle").font(.callout)
                } else if taken {
                    Label("Choose a different playlist name.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
                Spacer()
                if let previous = originalName {
                    Button("Back") {
                        name = previous
                        originalName = nil
                    }
                } else if !isNew {
                    Button("Save As…") {
                        originalName = name
                        name = name.cleanedName + " copy"
                        naming = true
                    }
                    .disabled(issue != nil)
                }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(originalName == nil ? "Save" : "Save Copy", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(playlist.name.isEmpty || taken || issue != nil)
            }
            .padding()
        }
        .frame(minWidth: 680, idealWidth: 835, maxWidth: 1120, minHeight: 460, idealHeight: 560, maxHeight: 900)
        .onAppear { naming = true }
    }

    private func validationIssue(_ playlist: SmartPlaylist) -> String? {
        guard draft.version == SmartPlaylist.currentVersion else {
            return "Open this playlist in a compatible version of Cadence."
        }
        do {
            try playlist.rule.validate(tags: library.tags)
            if let limit = playlist.limit, limit <= 0 { return "Enter a positive number of tracks." }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var sortOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(sort.indices), id: \.self) { index in
                HStack {
                    Picker(index == 0 ? "Sort by" : "Then by", selection: $sort[index].field) {
                        Text("Added to Cadence").tag(Domain.SortKey.Field.addedAt)
                        Text("Label").tag(Domain.SortKey.Field.label)
                    }
                    .onChange(of: sort[index].field) { old, new in
                        if sort.count == 2, sort[1 - index].field == new {
                            sort[1 - index].field = old
                        }
                    }
                    Picker("Direction", selection: $sort[index].direction) {
                        Text(sort[index].field == .addedAt ? "Newest first" : "Z to A").tag(Domain.SortKey.Direction.desc)
                        Text(sort[index].field == .addedAt ? "Oldest first" : "A to Z").tag(Domain.SortKey.Direction.asc)
                    }
                    .labelsHidden()
                    if index == 1 {
                        Button("Remove second sort", systemImage: "minus.circle") { sort.removeLast() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Remove second sort")
                    } else if sort.count == 1 {
                        Button("Add second sort", systemImage: "plus.circle") {
                            sort.append(
                                sort[0].field == .addedAt
                                    ? .init(field: .label, direction: .asc)
                                    : .init(field: .addedAt, direction: .desc))
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("Add second sort")
                    }
                }
            }
        }
    }

    private var presets: some View {
        Menu("Presets") {
            Button("All Tracks") { apply(.allTracks, name: "All Tracks") }
            Button("Added in the last 14 days and untagged") {
                apply(.all([.within(14), .untagged]), name: "New and untagged")
            }
            if let focus = uniqueTag("Focus"), let instrumental = uniqueTag("Instrumental"),
                let intense = uniqueTag("Intense")
            {
                Button("Deep work") {
                    apply(.all([.tagsAll([focus, instrumental]), .tagsNone([intense])]), name: "Deep work")
                }
            }
            if let running = uniqueTag("Running"), let cycling = uniqueTag("Cycling"),
                let calm = uniqueTag("Calm")
            {
                Button("Running or Cycling, excluding Calm") {
                    apply(.all([.tagsAny([running, cycling]), .tagsNone([calm])]), name: "Running or Cycling")
                }
            }
        }
        .fixedSize()
    }

    private func uniqueTag(_ name: String) -> UUID? {
        let matches = library.tags.filter { $0.name.nameKey == name.nameKey }
        return matches.count == 1 ? matches.first?.id : nil
    }

    private func apply(_ rule: Rule, name suggestedName: String) {
        root = RuleNode.root(rule)
        if name.cleanedName.isEmpty { name = suggestedName }
    }
}

// A row keeps its identity through edits and moves. Empty operands stay in the draft
// so incomplete text cannot silently reuse a previous, valid duration.
@MainActor @Observable
private final class RuleNode: Identifiable {
    enum Kind: String, CaseIterable {
        case all = "Match all"
        case any = "Match any"
        case allTracks = "All Tracks"
        case tagsAll = "Tags have all"
        case tagsAny = "Tags have any"
        case tagsNone = "Tags have none"
        case untagged = "Is untagged"
        case contains = "Label contains"
        case startsWith = "Label starts with"
        case labelEmpty = "Label is empty"
        case within = "Added within past"
        case older = "Added more than"
        case active = "Snooze is active"
        case inactive = "Snooze is inactive"

        var isGroup: Bool { self == .all || self == .any }
    }

    let id = UUID()
    var kind: Kind
    var negated = false
    var children = [RuleNode]()
    var tags = Set<UUID>()
    var label = ""
    var days = ""

    static func root(_ rule: Rule) -> RuleNode {
        let node = RuleNode(rule)
        return node.kind.isGroup ? node : RuleNode(.all([rule]))
    }

    private init(kind: Kind) {
        self.kind = kind
    }

    convenience init(_ rule: Rule) {
        switch rule {
        case .all(let rows):
            self.init(kind: .all)
            children = rows.map(RuleNode.init)
        case .any(let rows):
            self.init(kind: .any)
            children = rows.map(RuleNode.init)
        case .not(let child):
            self.init(child)
            negated.toggle()
        case .allTracks: self.init(kind: .allTracks)
        case .tagsAll(let ids):
            self.init(kind: .tagsAll)
            tags = ids
        case .tagsAny(let ids):
            self.init(kind: .tagsAny)
            tags = ids
        case .tagsNone(let ids):
            self.init(kind: .tagsNone)
            tags = ids
        case .untagged: self.init(kind: .untagged)
        case .contains(let text):
            self.init(kind: .contains)
            label = text
        case .startsWith(let text):
            self.init(kind: .startsWith)
            label = text
        case .labelEmpty: self.init(kind: .labelEmpty)
        case .within(let count):
            self.init(kind: .within)
            days = String(count)
        case .older(let count):
            self.init(kind: .older)
            days = String(count)
        case .snoozed(let active): self.init(kind: active ? .active : .inactive)
        }
    }

    var rule: Rule {
        let value: Rule =
            switch kind {
            case .all: .all(children.map(\.rule))
            case .any: .any(children.map(\.rule))
            case .allTracks: .allTracks
            case .tagsAll: .tagsAll(tags)
            case .tagsAny: .tagsAny(tags)
            case .tagsNone: .tagsNone(tags)
            case .untagged: .untagged
            case .contains: .contains(label)
            case .startsWith: .startsWith(label)
            case .labelEmpty: .labelEmpty
            case .within: .within(Int(days) ?? 0)
            case .older: .older(Int(days) ?? 0)
            case .active: .snoozed(true)
            case .inactive: .snoozed(false)
            }
        return negated ? .not(value) : value
    }
}

private struct RuleRow<Presets: View>: View {
    @Bindable var node: RuleNode
    let parent: RuleNode?
    let library: Library
    let presets: Presets

    private var newCondition: Rule {
        library.tags.isEmpty ? .contains("") : .tagsAll([])
    }

    var body: some View {
        if node.kind.isGroup {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Picker("Group logic", selection: $node.kind) {
                        Text("Match all").tag(RuleNode.Kind.all)
                        Text("Match any").tag(RuleNode.Kind.any)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    Toggle("Negate", isOn: $node.negated)
                        .help("Reverse the outcome of this entire group")
                    Spacer()
                    if parent == nil { presets } else { rowOptions }
                }
                HStack(spacing: 12) {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(node.children) { child in
                            RuleRow(node: child, parent: node, library: library, presets: presets)
                        }
                        HStack(spacing: 16) {
                            Button("Condition", systemImage: "plus") {
                                node.children.append(RuleNode(newCondition))
                            }
                            .accessibilityLabel("Add condition")
                            Button("Group", systemImage: "plus.rectangle.on.folder") {
                                node.children.append(RuleNode(.any([newCondition])))
                            }
                            .accessibilityLabel("Add group")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        } else {
            HStack {
                if node.negated { Text("Not").bold() }
                Picker("Condition", selection: $node.kind) {
                    ForEach(RuleNode.Kind.allCases.filter { !$0.isGroup }, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .labelsHidden().frame(width: 168)
                operand
                Spacer(minLength: 0)
                rowOptions
            }
        }
    }

    @ViewBuilder private var operand: some View {
        switch node.kind {
        case .tagsAll, .tagsAny, .tagsNone:
            TagOperand(library: library, selected: $node.tags)
        case .contains, .startsWith:
            TextField("Text", text: $node.label).accessibilityLabel("Label text")
        case .within, .older:
            TextField("N", text: $node.days)
                .frame(width: 64).accessibilityLabel("Number of days")
            Text(node.kind == .within ? "days" : "days ago").foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var rowOptions: some View {
        if let parent, let index = parent.children.firstIndex(where: { $0.id == node.id }) {
            Menu("Row options", systemImage: "ellipsis.circle") {
                Button("Move Up", systemImage: "arrow.up") {
                    parent.children.swapAt(index, index - 1)
                }.disabled(index == 0)
                Button("Move Down", systemImage: "arrow.down") {
                    parent.children.swapAt(index, index + 1)
                }.disabled(index == parent.children.count - 1)
                Button("Duplicate", systemImage: "plus.square.on.square") {
                    parent.children.insert(RuleNode(node.rule), at: index + 1)
                }
                Divider()
                Button("Remove", systemImage: "minus.circle", role: .destructive) {
                    parent.children.remove(at: index)
                }
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Move, duplicate or remove")
        }
    }
}

private struct TagOperand: View {
    let library: Library
    @Binding var selected: Set<UUID>
    @State private var showing = false
    @State private var query = ""

    private var tags: [Tag] {
        library.tags.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var filtered: [Tag] {
        tags.filter { query.isEmpty || library.tagOption($0).localizedCaseInsensitiveContains(query) }
    }

    private func toggleFirst() {
        guard !query.isEmpty, let tag = filtered.first else { return }
        if !selected.insert(tag.id).inserted { selected.remove(tag.id) }
        query = ""
    }

    var body: some View {
        let label = tags.filter { selected.contains($0.id) }.map(library.tagOption).joined(separator: ", ")
        Button {
            query = ""
            showing = true
        } label: {
            HStack {
                Text(label.isEmpty ? "Choose tags…" : label).lineLimit(2)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
            }
        }
        .help(label.isEmpty ? "Choose tags" : label)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                let options = filtered
                TextField("Find a tag", text: $query).onSubmit(toggleFirst)
                if options.isEmpty {
                    Text(tags.isEmpty ? "Create a tag in Manage Tags first." : "Try a different name.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(options) { tag in
                                Toggle(
                                    library.tagOption(tag),
                                    isOn: Binding(
                                        get: { selected.contains(tag.id) },
                                        set: { enabled in
                                            if enabled { selected.insert(tag.id) } else { selected.remove(tag.id) }
                                        }
                                    ))
                            }
                        }
                    }
                    .frame(height: min(208, CGFloat(options.count) * 26))
                }
                HStack {
                    Text("\(selected.count) selected").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if query.isEmpty {
                        Button("Done") { showing = false }.keyboardShortcut(.defaultAction)
                    } else {
                        Button("Done") { showing = false }
                        Button("Toggle first", action: toggleFirst)
                            .keyboardShortcut(.defaultAction)
                            .disabled(options.isEmpty)
                    }
                }
                .controlSize(.small)
            }
            .padding().frame(width: 265)
            .onExitCommand { showing = false }
        }
    }
}

private struct RulePreview: View {
    let library: Library
    let playlist: SmartPlaylist
    let now: Date
    let issue: String?

    private struct Query: Equatable, Sendable {
        let playlist: SmartPlaylist
        let entries: [Entry]
        let now: Date
        let search: String
    }

    private struct Snapshot: Sendable {
        let playlist: SmartPlaylist
        let rows: [Entry]
        let matches: Set<UUID>
        let instant: Date
        let nextBoundary: Date?

        init(_ query: Query, at instant: Date) {
            self.instant = instant
            self.playlist = query.playlist
            let results = query.playlist.results(in: query.entries, at: instant)
            matches = Set(results.map(\.id))
            if query.search.isEmpty {
                rows = results
            } else {
                rows = query.entries.filter {
                    $0.label.localizedCaseInsensitiveContains(query.search)
                        || $0.trackID.uri.localizedCaseInsensitiveContains(query.search)
                        || $0.trackID.url.absoluteString.localizedCaseInsensitiveContains(query.search)
                }
            }
            nextBoundary = Library(entries: query.entries, playlists: [query.playlist]).nextBoundary(after: instant)
        }
    }

    @State private var search = ""
    @State private var selected: UUID?
    @State private var snapshot: Snapshot?
    @State private var anchor = Date.now

    var body: some View {
        let query = Query(playlist: playlist, entries: library.entries, now: now, search: search.cleanedName)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(query.search.isEmpty ? "Preview" : "All Tracks").font(.headline)
                    Spacer()
                    if let snapshot, issue == nil {
                        let count = snapshot.matches.count
                        let matches = count == 1 ? "1 match" : "\(count) matches"
                        Text(query.search.isEmpty ? matches : "\(count) in playlist")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                TextField("Search all personal tracks", text: $search)
                    .accessibilityLabel("Search all personal tracks, including exclusions")
            }
            .padding()
            Divider()
            if issue != nil {
                hint("Complete the conditions to see matching tracks.")
            } else if let snapshot {
                if snapshot.rows.isEmpty {
                    if library.entries.isEmpty {
                        hint("Add tracks to your library to preview this playlist.")
                    } else if query.search.isEmpty {
                        hint("No matches. Search for a track to see why it’s excluded.")
                    } else {
                        hint("No tracks found. Try another label or a link.")
                    }
                } else {
                    results(snapshot)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: now) { anchor = .now }
        .task(id: query) {
            guard issue == nil else {
                snapshot = nil
                return
            }
            if !query.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            }
            while !Task.isCancelled {
                let instant = now.addingTimeInterval(Date.now.timeIntervalSince(anchor))
                let updated = await Task.detached(priority: .userInitiated) {
                    Snapshot(query, at: instant)
                }.value
                guard !Task.isCancelled else { return }
                if !updated.rows.contains(where: { $0.id == selected }) {
                    selected = updated.rows.first?.id
                }
                snapshot = updated
                guard let next = updated.nextBoundary else { return }
                do {
                    let remaining = next.timeIntervalSince(now) - Date.now.timeIntervalSince(anchor)
                    if remaining > 0 { try await Task.sleep(for: .seconds(min(remaining, 31_536_000))) }
                } catch { return }
            }
        }
    }

    private func hint(_ message: String) -> some View {
        Text(message)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func results(_ snapshot: Snapshot) -> some View {
        List(snapshot.rows, selection: $selected) { entry in
            let included = snapshot.matches.contains(entry.id)
            HStack(spacing: 8) {
                Image(systemName: included ? "checkmark.circle" : "minus.circle")
                    .foregroundStyle(included ? Color.accentColor : Color.secondary)
                    .accessibilityLabel(included ? "Included" : "Excluded")
                Text(entry.label.isEmpty ? entry.linkTitle : entry.label)
                    .lineLimit(1)
            }
            .tag(entry.id)
        }
        .listStyle(.plain)
        Divider()
        if let pick = snapshot.rows.first(where: { $0.id == selected }) {
            let playlist = snapshot.playlist
            let included = snapshot.matches.contains(pick.id)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(included ? "Why this matches" : "Why this is excluded").font(.headline)
                    if !playlist.includeSnoozed, pick.isSnoozed(at: snapshot.instant) {
                        Label("Hidden by snooze", systemImage: "moon.zzz")
                    } else if !included && playlist.rule.matches(pick, at: snapshot.instant) {
                        Label("Outside the track limit", systemImage: "number")
                    }
                    let lines = playlist.rule.explain(
                        pick, tags: library.tags, groups: library.groups, at: snapshot.instant)
                    ForEach(lines.indices, id: \.self) { index in
                        let line = lines[index]
                        Label(line.text, systemImage: line.passed ? "checkmark.circle" : "xmark.circle")
                            .accessibilityLabel("\(line.passed ? "Passed" : "Failed") \(line.text)")
                            .padding(.leading, CGFloat(line.depth) * 10)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .frame(maxHeight: 165)
        }
    }
}
