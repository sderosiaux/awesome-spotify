import Domain
import SwiftUI

extension Library {
    func tagOption(_ tag: Tag) -> String {
        guard let id = tag.groupID, let group = groups.first(where: { $0.id == id }) else { return tag.name }
        return "\(group.name) › \(tag.name)"
    }
}

private enum TagSubject: Hashable {
    case tag(Tag?)
    case group(TagGroup?)

    var name: String {
        switch self {
        case .tag(let tag): tag?.name ?? ""
        case .group(let group): group?.name ?? ""
        }
    }
}

struct TagManager: View {
    let library: Library
    let onSave: (Library) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: TagSubject?

    init(library: Library, initialTagID: UUID? = nil, onSave: @escaping (Library) -> Void) {
        self.library = library
        self.onSave = onSave
        let initial = library.tags.first { $0.id == initialTagID } ?? library.tags.first
        _selection = State(initialValue: .tag(initial))
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                TextField("Find a tag or group", text: $query)
                List(selection: $selection) {
                    Section("Tags") {
                        ForEach(library.tags.sorted { $0.name.nameKey < $1.name.nameKey }) { tag in
                            let title = library.tagOption(tag)
                            if query.isEmpty || title.localizedCaseInsensitiveContains(query) {
                                Label(title, systemImage: "tag").tag(TagSubject.tag(tag)).help(title)
                            }
                        }
                    }
                    Section("Groups") {
                        ForEach(library.groups.sorted { $0.name.nameKey < $1.name.nameKey }) { group in
                            if query.isEmpty || group.name.localizedCaseInsensitiveContains(query) {
                                Label(group.name, systemImage: "folder").tag(TagSubject.group(group))
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                HStack {
                    Button("New tag", systemImage: "plus") { selection = .tag(nil) }
                        .accessibilityLabel("New tag")
                    Button("New group", systemImage: "folder.badge.plus") { selection = .group(nil) }
                        .accessibilityLabel("New group")
                    Spacer()
                }
                .buttonStyle(.borderless)
            }
            .padding()
            .frame(width: 225)
            Divider()
            if let selection {
                EditTag(subject: selection, library: library, onSave: onSave)
                    .id(selection)
            } else {
                VStack {
                    ContentUnavailableView(
                        "Choose a Tag or Group", systemImage: "tag",
                        description: Text("Select one to edit it or use + to create a tag."))
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).padding()
                }
            }
        }
        .frame(minWidth: 590, idealWidth: 645, maxWidth: 860, minHeight: 360, idealHeight: 425, maxHeight: 760)
    }
}

private struct EditTag: View {
    let subject: TagSubject
    let library: Library
    let onSave: (Library) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var naming: Bool
    @State private var name: String
    @State private var groupID: UUID?
    @State private var merging = false
    @State private var target: UUID?
    @State private var confirmingDelete = false
    @State private var errorText: String?

    init(subject: TagSubject, library: Library, onSave: @escaping (Library) -> Void) {
        self.subject = subject
        self.library = library
        self.onSave = onSave
        _name = State(initialValue: subject.name)
        if case .tag(let tag) = subject { _groupID = State(initialValue: tag?.groupID) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch subject {
                    case .tag(let tag):
                        tagControls(tag)
                    case .group(let group):
                        groupControls(group)
                    }
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle")
                    } else if duplicate {
                        Label("That name is already in use here.", systemImage: "exclamationmark.triangle")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(merging ? "Merge Tags" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(merging ? target == nil : name.cleanedName.isEmpty || duplicate || !changed)
            }
            .padding()
        }
        .onAppear { naming = subject.name.isEmpty }
        .alert("Delete “\(subject.name)”?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Tracks stay in Cadence. You can undo this change.")
        }
    }

    @ViewBuilder private func tagControls(_ tag: Tag?) -> some View {
        Label(tag.map(library.tagOption) ?? "New Tag", systemImage: "tag")
            .font(.title3.bold())
        if tag != nil, library.tags.count > 1 {
            Picker("Action", selection: $merging) {
                Text("Edit").tag(false)
                Text("Merge").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
        }

        if merging, let tag {
            Picker("Replace with", selection: $target) {
                Text("Choose a tag").tag(nil as UUID?)
                ForEach(library.tags.filter { $0.id != tag.id }.sorted { $0.name.nameKey < $1.name.nameKey }) { other in
                    Text(library.tagOption(other)).tag(Optional(other.id))
                }
            }
            let count = library.entries.count { $0.tagIDs.contains(tag.id) }
            let uses = library.references(to: tag.id).count
            let tracks = count == 1 ? "1 track" : "\(count) tracks"
            let rules = uses == 1 ? "1 smart playlist" : "\(uses) smart playlists"
            Text("Merging replaces “\(tag.name)” on \(tracks) and in \(rules). Duplicate assignments count once.")
                .foregroundStyle(.secondary)
            if let target {
                let warnings = library.mergeWarnings(tag.id, into: target)
                ForEach(warnings.indices, id: \.self) { index in
                    Label(warnings[index], systemImage: "exclamationmark.triangle")
                }
            }
        } else {
            TextField("Tag name", text: $name).focused($naming)
            Picker("Group", selection: $groupID) {
                Text("No group").tag(nil as UUID?)
                ForEach(library.groups) { group in Text(group.name).tag(Optional(group.id)) }
            }
            if let tag {
                let uses = library.references(to: tag.id)
                if !uses.isEmpty {
                    let titles = uses.map(\.name).joined(separator: ", ")
                    Text("To delete this tag, merge it with another or edit these smart playlists first.")
                        .foregroundStyle(.secondary)
                    Text(titles)
                }
                Button("Delete Tag…", role: .destructive) { confirmingDelete = true }
                    .disabled(!uses.isEmpty)
            }
        }
    }

    @ViewBuilder private func groupControls(_ group: TagGroup?) -> some View {
        Label(group?.name ?? "New Group", systemImage: "folder").font(.title3.bold())
        TextField("Group name", text: $name).focused($naming)
        if let group {
            let members = library.tags.filter { $0.groupID == group.id }
            if !members.isEmpty {
                Text("Move these tags to another group or choose No group before deleting.")
                    .foregroundStyle(.secondary)
                Text(members.map(\.name).joined(separator: ", "))
            }
            Button("Delete Group…", role: .destructive) { confirmingDelete = true }
                .disabled(!members.isEmpty)
        } else {
            Text("Groups organize the tag list. A track can have several tags from one group.")
                .foregroundStyle(.secondary)
        }
    }

    private var changed: Bool {
        if case .tag(let tag) = subject, groupID != tag?.groupID { return true }
        return name.cleanedName != subject.name
    }

    private var duplicate: Bool {
        guard !merging else { return false }
        switch subject {
        case .tag(let tag):
            return library.tags.contains {
                $0.id != tag?.id && $0.groupID == groupID && $0.name.nameKey == name.nameKey
            }
        case .group(let group):
            return library.groups.contains { $0.id != group?.id && $0.name.nameKey == name.nameKey }
        }
    }

    private func save() {
        var edited = library
        switch subject {
        case .tag(let tag):
            if merging {
                guard let tag, let target else { return }
                do { try edited.merge(tag.id, into: target) } catch {
                    errorText = error.localizedDescription
                    return
                }
            } else if let index = edited.tags.firstIndex(where: { $0.id == tag?.id }) {
                edited.tags[index].name = name.cleanedName
                edited.tags[index].groupID = groupID
            } else {
                edited.tags.append(Tag(name: name, groupID: groupID))
            }
        case .group(let group):
            if let index = edited.groups.firstIndex(where: { $0.id == group?.id }) {
                edited.groups[index].name = name.cleanedName
            } else {
                edited.groups.append(TagGroup(name: name))
            }
        }
        onSave(edited)
        dismiss()
    }

    private func remove() {
        var edited = library
        switch subject {
        case .group(let group):
            edited.groups.removeAll { $0.id == group?.id }
        case .tag(let tag):
            guard let tag else { return }
            do { try edited.removeTag(tag.id) } catch {
                errorText = error.localizedDescription
                return
            }
        }
        onSave(edited)
        dismiss()
    }
}
