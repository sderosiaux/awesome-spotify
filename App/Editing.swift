import Domain
import SwiftUI

struct LibrarySheet: View {
    let sheet: Sheet
    let model: Workspace

    var body: some View {
        switch sheet {
        case .sound: SoundSetup(model: model, inSettings: false).frame(width: 560, height: 465)
        case .paste(let text):
            ImportSheet(initial: text, model: model)
        case .output(let track): OutputPicker(model: model, pending: track)
        case .startAt(let track): StartTimeEditor(model: model, track: track)
        case .playCounts(let track): PlayCountSheet(model: model, track: track)
        case .tags(let entries):
            TagPicker(model: model, entries: entries)
        case .snooze(let ids):
            SnoozePicker(model: model, ids: ids)
        case .restore(let data, let library): RestorePreview(model: model, data: data, candidate: library)
        case .manageTags, .editTag:
            let original = model.library
            TagManager(library: original, initialTagID: editedTag) { updated in
                model.edit { library in
                    guard library == original else {
                        throw LibraryError("The library changed. Reopen Manage Tags and try again.")
                    }
                    library = updated
                }
            }
        case .rule(let playlist, let new):
            RuleEditor(library: model.library, draft: playlist, isNew: new, now: model.now, onSave: model.save)
        }
    }
    private var editedTag: UUID? {
        if case .editTag(let id) = sheet { return id }
        return nil
    }
}

private struct ImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool
    @State private var text: String
    @State private var preview = ImportPreview("", existing: [])
    @State private var ready = false
    let model: Workspace

    init(initial: String, model: Workspace) {
        _text = State(initialValue: initial)
        self.model = model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Import Tracks", systemImage: "square.and.arrow.down").font(.title2.weight(.semibold))
            Text(
                "Paste one Spotify track link or URI per line. Add a space and a personal label after each link if you like."
            )
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("Spotify track links and optional labels")
                .focused($typing).frame(height: 130)
                .border(.separator)
            HStack(spacing: 20) {
                Label("\(preview.accepted.count) new", systemImage: "checkmark.circle")
                Label("\(preview.duplicateCount) duplicate", systemImage: "square.on.square")
                Label("\(preview.invalidCount) invalid", systemImage: "exclamationmark.triangle")
            }
            .monospacedDigit()
            .foregroundStyle(.secondary)
            if !preview.accepted.isEmpty {
                List(preview.accepted) { entry in
                    HStack {
                        Text(entry.label.isEmpty ? entry.linkTitle : entry.label).lineLimit(1)
                        Spacer()
                        Text(entry.trackID.rawValue).font(.system(.caption, design: .monospaced)).foregroundStyle(
                            .secondary)
                    }
                }
                .frame(height: 110)
            }
            Divider()
            HStack {
                Button("Paste") {
                    if let copied = NSPasteboard.general.string(forType: .string) { text = copied }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import \(preview.accepted.count)") {
                    model.importTracks(preview.accepted)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(!ready || preview.accepted.isEmpty)
            }
        }
        .padding(22).frame(width: 560)
        .onAppear { typing = true }
        .onChange(of: text) { ready = false }
        .task(id: text) {
            let entries = model.library.entries
            let input = text
            let imported = await Task.detached { ImportPreview(input, existing: entries) }.value
            guard !Task.isCancelled else { return }
            preview = imported
            ready = true
        }
    }
}

struct TagPicker: View {
    let model: Workspace
    let entries: [Entry]
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var groupID: UUID?
    @State private var changes: [UUID: Bool] = [:]
    @State private var cursor = 0
    @FocusState private var typing: Bool

    private var matches: [Tag] {
        let key = query.nameKey
        return model.library.tags.filter { key.isEmpty || $0.name.nameKey.contains(key) }
            .sorted { a, b in
                func score(_ tag: Tag) -> Int {
                    if tag.name.nameKey == key { return 0 }
                    return tag.name.nameKey.hasPrefix(key) ? 1 : 2
                }
                let x = score(a)
                let y = score(b)
                return x == y ? a.name.localizedStandardCompare(b.name) == .orderedAscending : x < y
            }
    }

    private var canCreate: Bool {
        !query.cleanedName.isEmpty && !matches.contains { $0.groupID == groupID && $0.name.nameKey == query.nameKey }
    }

    var body: some View {
        let tags = matches
        VStack(alignment: .leading, spacing: 14) {
            Label(entries.count == 1 ? "Tag Track" : "Tag \(entries.count) Tracks", systemImage: "tag")
                .font(.title2.weight(.semibold))
            if entries.contains(where: { $0.provenance == .provider }) {
                Text("Tagging adds these links to All Tracks in Cadence. Your Spotify library stays unchanged.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Find or create a tag", text: $query)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($typing)
                .onSubmit { submit(matches) }
                .onChange(of: query) { cursor = 0 }
                .onKeyPress(.downArrow) {
                    cursor = min(cursor + 1, max(0, tags.count - 1))
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    cursor = max(cursor - 1, 0)
                    return .handled
                }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(tags.enumerated()), id: \.element.id) { index, tag in
                            let count = entries.lazy.filter { $0.tagIDs.contains(tag.id) }.count
                            let on = changes[tag.id] ?? (count == entries.count)
                            let mixed = changes[tag.id] == nil && count > 0 && count < entries.count
                            Button {
                                changes[tag.id] = !on
                                cursor = index
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: mixed ? "minus.square.fill" : on ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(on || mixed ? Color.accentColor : .secondary)
                                    Text(tag.name)
                                    Spacer()
                                    Text(model.library.groups.first { $0.id == tag.groupID }?.name ?? "Ungrouped")
                                        .foregroundStyle(.secondary).font(.callout)
                                }
                                .padding(8).contentShape(Rectangle())
                                .background(
                                    index == cursor ? Color.accentColor.opacity(0.10) : .clear, in: .rect(cornerRadius: 6))
                            }
                            .buttonStyle(.plain).id(index)
                            .accessibilityValue(mixed ? "Mixed" : on ? "Checked" : "Unchecked")
                        }
                        if tags.isEmpty {
                            Text(query.cleanedName.isEmpty ? "Type a name to create your first tag." : "No matching tags")
                                .foregroundStyle(.secondary).padding(.top, 26)
                        }
                    }
                }
                .frame(height: tags.isEmpty ? 74 : 208)
                .onChange(of: cursor) { reader.scrollTo(cursor) }
            }
            if !query.cleanedName.isEmpty {
                HStack {
                    Button("Create “\(query.cleanedName)”") { create() }.lineLimit(1).disabled(!canCreate)
                    Spacer()
                    Picker("in", selection: $groupID) {
                        Text("Ungrouped").tag(nil as UUID?)
                        ForEach(model.library.groups) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .fixedSize()
                }
            }
            Divider()
            HStack {
                Text(changes.isEmpty ? "↑ ↓ Choose   ↵ Apply" : "\(changes.count) changed")
                    .foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(tags.isEmpty && canCreate ? "Create and Tag" : "Apply") { submit(matches) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(tags.isEmpty && !canCreate && changes.isEmpty)
            }
        }
        .padding(20).frame(width: 414)
        .onAppear { typing = true }
    }

    private func submit(_ tags: [Tag]) {
        if !changes.isEmpty {
            apply()
        } else if tags.indices.contains(cursor) {
            changes[tags[cursor].id] = true
            apply()
        } else if canCreate {
            create()
        }
    }

    private func create() {
        guard canCreate else { return }
        apply(new: Tag(name: query, groupID: groupID))
    }

    private func apply(new: Tag? = nil) {
        let adding = model.library.tags.filter { changes[$0.id] == true } + [new].compactMap { $0 }
        let removing = Set(changes.compactMap { $0.value ? nil : $0.key })
        model.changeTags(entries, adding: adding, removing: removing)
        dismiss()
    }
}

private struct SnoozePicker: View {
    let model: Workspace
    let ids: Set<UUID>
    @Environment(\.dismiss) private var dismiss
    @State private var custom = Date().addingTimeInterval(86_400)
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Snooze \(ids.count) \(ids.count == 1 ? "Track" : "Tracks")", systemImage: "moon.zzz")
                .font(.title2.weight(.semibold))
            Text("Hide from smart playlists and tags. Playback continues, and you can still find the tracks in All Tracks.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                ForEach([1, 7, 30], id: \.self) { days in
                    Button(days == 1 ? "Hide for 1 day" : "Hide for \(days) days") {
                        commit(Date().addingTimeInterval(Double(days * 86_400)))
                    }
                    .keyboardShortcut(KeyEquivalent(days == 1 ? "1" : days == 7 ? "7" : "3"), modifiers: .command)
                }
            }
            HStack {
                DatePicker("Until", selection: $custom, in: Date()...)
                Spacer()
                Button("Set Date") { commit(custom) }.disabled(custom <= Date())
            }
            Divider()
            HStack {
                if model.library.entries.contains(where: { ids.contains($0.id) && $0.isSnoozed(at: model.now) }) {
                    Button("End Snooze") { commit(nil) }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 440)
    }
    private func commit(_ date: Date?) {
        model.snooze(ids, until: date)
        dismiss()
    }
}
