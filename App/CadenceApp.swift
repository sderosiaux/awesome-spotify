import Domain
import Spotify
import SwiftUI

@main
struct CadenceApp: App {
    @State private var model = Workspace()
    @NSApplicationDelegateAdaptor private var delegate: ApplicationDelegate

    var body: some Scene {
        Window("Cadence", id: "library") {
            MainWindow(model: model)
                .preferredColorScheme(.light)
                .frame(minWidth: 660, minHeight: 460)
                .task {
                    delegate.model = model
                    await model.start()
                }
        }
        .defaultSize(width: 1120, height: 720)
        .commands {
            LibraryCommands(model: model)
            CommandGroup(after: .newItem) {
                Button("Import Tracks…") { model.sheet = .paste("") }
                    .keyboardShortcut("i").disabled(!model.editable || model.sheet != nil)
                Button("New Smart Playlist…") { model.newPlaylist() }
                    .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!model.editable || model.sheet != nil)
                Button("Manage Tags…") { model.sheet = .manageTags }.disabled(!model.editable || model.sheet != nil)
            }
            CommandGroup(after: .textEditing) {
                Button("Filter Tracks") {
                    if model.stage == .albums {
                        model.spotify.albums.closeTracks()
                        if model.spotify.albums.artist != nil {
                            model.spotify.albums.show(.appearsOn, in: model.spotify)
                        }
                    } else {
                        model.stage = .library
                        if model.source != .search { model.tableMode = true }
                    }
                    model.focusSearch += 1
                }.keyboardShortcut("f").disabled(model.sheet != nil)
            }
            SidebarCommands()
        }
        Window("Mini-Player", id: "mini") {
            MiniPlayer(model: model)
        }
        .defaultSize(width: 430, height: 104)
        .windowResizability(.contentMinSize)
        Settings { CadenceSettings(model: model) }
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: Workspace?
    private var monitor: Any?

    func applicationWillTerminate(_ notification: Notification) { model?.sound.pause() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
            if ProcessInfo.processInfo.environment["CADENCE_TEST_ROOT"] != nil {
                NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("--dark") ? .darkAqua : .aqua)
            }
        #endif
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let model, model.sheet == nil, let window = event.window, window.isMainWindow,
            window.attachedSheet == nil, let responder = window.firstResponder, !(responder is NSText),
            let key = event.charactersIgnoringModifiers?.lowercased()
        else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if key == "z", model.editable {
            if flags == .command {
                model.undo()
                return true
            }
            if flags == [.command, .shift] {
                model.redo()
                return true
            }
        }
        guard responder is NSTableView, model.tableFocused else { return false }
        if key == "v", flags == .command, model.editable {
            model.sheet = .paste(NSPasteboard.general.string(forType: .string) ?? "")
            return true
        }
        guard flags.isEmpty, !event.isARepeat else { return false }
        if key == " " {
            if model.needsOutput { model.sheet = .output(nil) } else { model.player.toggle() }
            return true
        }
        guard !model.selection.isEmpty else { return false }
        switch key {
        case "t" where model.editable: model.sheet = .tags(model.selected)
        case "s" where model.canSnooze: model.sheet = .snooze(model.selection)
        case "\r", "\u{3}":
            if let entry = model.selected.first { model.play(entry.trackID) }
        default: return false
        }
        return true
    }
}

struct MainWindow: View {
    @Bindable var model: Workspace
    @State private var split: NavigationSplitViewVisibility = .all
    @AppStorage("sidebarWidth") private var sidebarWidth: Double = 208
    @AppStorage("inspectorWidth") private var inspectorWidth: Double = 254
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    private var pagingInToolbar: Bool {
        model.stage == .library && !model.tableMode && model.source == .saved && !model.spotify.results.isEmpty
    }

    var body: some View {
        GeometryReader { geometry in
            let wide =
                model.stage == .library && !model.exploreHome
                && geometry.size.width >= inspectorWidth + (split == .detailOnly ? 0 : sidebarWidth) + 640
            NavigationSplitView(columnVisibility: $split) {
                Sidebar(model: model)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                        if (166...330).contains(width) { sidebarWidth = width }
                    }
                    .navigationSplitViewColumnWidth(min: 166, ideal: sidebarWidth, max: 330)
            } detail: {
                VStack(spacing: 0) {
                    if let reason = model.snapshot.readOnlyReason {
                        HStack {
                            Label(reason, systemImage: "lock.fill")
                            Button("Reveal Database") { NSWorkspace.shared.open(model.directory) }
                        }
                        .padding()
                    }
                    if model.loading {
                        ProgressView("Opening Library…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if model.store == nil {
                        ContentUnavailableView {
                            Label("Library unavailable", systemImage: "externaldrive.badge.exclamationmark")
                        } actions: {
                            Button("Retry") { Task { await model.start() } }
                        }
                    } else {
                        GeometryReader { available in
                            VStack(spacing: 0) {
                                if model.stage != .moments { CommandBar(model: model) }
                                if model.source.isProviderSource && model.source != .search && model.stage == .library
                                    && !pagingInToolbar
                                {
                                    BrowseBar(model: model)
                                }
                                VStack(spacing: 0) {
                                    if model.stage == .moments {
                                        MomentView(model: model)
                                    } else if model.stage == .albums {
                                        AlbumDiscoveryView(model: model)
                                    } else if model.stage == .library && model.source.isProviderSource
                                        && model.spotify.results.isEmpty && !model.exploreHome
                                    {
                                        ProviderContent(model: model)
                                    } else if model.tableMode && model.stage == .library && !model.exploreHome {
                                        actions(width: available.size.width)
                                        Divider()
                                        TrackTable(model: model, width: available.size.width)
                                    } else {
                                        ListeningView(model: model)
                                            .id(
                                                ListeningLocation(
                                                    source: model.source, stage: model.stage,
                                                    page: model.exploring ? model.trail.current.id
                                                    : model.source == .search ? model.spotify.searchID : nil))
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .overlay(alignment: .bottom) {
                                    if let point = model.moments.captured {
                                        Button("Loved at \(point.clock) · Explore", systemImage: "heart.fill") {
                                            if let track = model.info(for: point.track) {
                                                model.showMoments(track, position: point.milliseconds)
                                            }
                                            model.moments.captured = nil
                                        }
                                        .buttonStyle(PressStyle(selected: true))
                                        .background(Ink.paper, in: Capsule())
                                        .shadow(color: Ink.shadow, radius: 7, y: 3)
                                        .padding(.bottom, 10)
                                        .task(id: point) {
                                            do { try await Task.sleep(for: .seconds(3)) } catch { return }
                                            if model.moments.captured == point { model.moments.captured = nil }
                                        }
                                    } else if let notice = model.reactionNotice {
                                        HStack {
                                            Label(notice.message, systemImage: "checkmark.circle.fill")
                                            Button("Undo", action: model.undo).disabled(!model.snapshot.canUndo)
                                        }
                                        .font(.callout).buttonStyle(.borderless)
                                        .padding(.horizontal, 18).padding(.vertical, 6)
                                        .background(.regularMaterial, in: Capsule())
                                        .shadow(color: Ink.shadow, radius: 7, y: 3)
                                        .padding(.bottom, 10)
                                        .task(id: notice.id) {
                                            do { try await Task.sleep(for: .seconds(3)) } catch { return }
                                            if model.reactionNotice?.id == notice.id { model.reactionNotice = nil }
                                        }
                                    }
                                }
                                Divider()
                                SoundBanner(model: model)
                                Transport(model: model)
                            }
                        }
                    }
                }
                .navigationTitle(model.stageTitle)
                .navigationSubtitle(subtitle)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        if model.stage == .moments, !model.moments.history.isEmpty {
                            Button("Previous moment", systemImage: "chevron.left") { model.moments.back() }
                                .labelStyle(.titleAndIcon)
                        } else if model.exploring {
                            Button("Start over", systemImage: "arrow.counterclockwise") {
                                model.navigate(to: .search)
                            }.help("Start from your music again")
                        } else if model.stage != .library {
                            Button("Back to \(model.title(for: model.returnStage))", systemImage: "chevron.left") {
                                model.stage = model.returnStage
                            }.labelStyle(.titleAndIcon)
                        } else if !model.exploreHome && (model.source != .playlists || model.spotify.playlist != nil) {
                            Picker("View", selection: $model.tableMode) {
                                Label("Listen", systemImage: "waveform").tag(false)
                                Label("Table", systemImage: "tablecells").tag(true)
                            }
                            .pickerStyle(.segmented).labelsHidden().help("Switch between listening and the full table")
                        }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if model.stage == .library {
                            if pagingInToolbar { SpotifyPageButtons(model: model) }
                            if wide {
                                Button("Toggle Inspector", systemImage: "sidebar.right") { model.toggleInspector() }
                            }
                        }
                    }
                }
                .inspector(
                    isPresented: Binding(
                        get: { wide && model.inspector },
                        set: { value in
                            if wide && model.inspector != value { model.toggleInspector() }
                        })
                ) {
                    TrackInspector(model: model)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                            if (220...360).contains(width) { inspectorWidth = width }
                        }
                        .inspectorColumnWidth(min: 220, ideal: inspectorWidth, max: 360)
                }
            }
            .navigationSplitViewStyle(.balanced)
            .transaction { if reduceMotion { $0.animation = nil } }
        }
        .sheet(item: $model.sheet, onDismiss: { model.focusTable += 1 }) { sheet in
            LibrarySheet(sheet: sheet, model: model)
        }
        .alert(
            "Cadence",
            isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            model.tick()
            model.sound.driveMounted()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willUnmountNotification)) { event in
            if let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                model.sound.driveWillUnmount(volume)
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            model.sound.driveMounted()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in model.tick() }
        .task(id: model.player.observing) { await model.player.pollDesktop() }
        .task(id: model.player.observedAt) { await model.player.checkTransition() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.player.adapter.capabilities.liveQueue, Date().timeIntervalSince(model.player.observedAt) > 6 {
                model.player.observe()
            }
        }
        .onChange(of: model.editable, initial: true) {
            guard model.editable, model.connectOnLaunch else { return }
            guard !model.spotify.connected else {
                model.connectOnLaunch = false
                return
            }
            openSettings()
        }
        .onChange(of: model.spotify.results) { model.refresh() }
        .task(id: model.ratingRequest) { await model.loadRatings(model.ratingRequest) }
    }

    private var subtitle: String {
        if model.stage == .moments { return "Saved on this Mac" }
        if model.exploreHome { return "" }
        if model.stage == .albums { return model.spotify.albums.shelf.rawValue }
        if model.stage == .picks { return "From your Loves and Passes" }
        if model.exploring { return model.trail.current.title }
        if model.following { return model.needsOutput ? "Spotify Connect" : model.player.output }
        if model.source == .playlists && model.spotify.playlist == nil { return "Spotify" }
        return model.songs.count == 1 ? "1 track" : "\(model.songs.count) tracks"
    }

    private func actions(width: CGFloat) -> some View {
        HStack(spacing: 14) {
            if let playlist = model.playlist {
                Button("Edit Rules", systemImage: "slider.horizontal.3") {
                    model.sheet = .rule(playlist, new: false)
                }.disabled(!model.editable).accessibilityLabel("Edit Rules")
                Divider().frame(height: 15)
            }
            if model.source.isProviderSource && !model.selection.isEmpty {
                Button("Add to Cadence", systemImage: "plus.circle") { model.addToLibrary(model.selected) }
                    .accessibilityLabel("Add to Cadence")
                    .disabled(!model.editable || !model.selected.contains { !model.isPersonal($0) })
            }
            if model.player.adapter.capabilities.selectionLimit > 1 {
                Button(model.single == nil ? "Play All" : "Play from Here", systemImage: "play.fill") {
                    model.player.playAll(model.songs, startingAt: model.single?.id)
                }
                .disabled(model.songs.isEmpty || model.player.busy)
                .help("Play the visible tracks in order, starting from the selected row")
            } else if !model.songs.isEmpty {
                Button("Play", systemImage: "play.fill") {
                    if let song = model.selected.first { model.play(song.trackID) }
                }
                .disabled(model.selection.isEmpty || model.player.busy)
                .help("Play the selected track (Return)")
            }
            if !model.selection.isEmpty {
                Button("Tag", systemImage: "tag") { model.sheet = .tags(model.selected) }
                    .accessibilityLabel("Tag")
                    .disabled(model.selection.isEmpty || !model.editable).help("Tag selected tracks (T)")
                Button("Snooze", systemImage: "moon.zzz") { model.sheet = .snooze(model.selection) }
                    .accessibilityLabel("Snooze")
                    .disabled(!model.canSnooze).help("Snooze selected tracks (S)")
            }
            if width > 675, model.selection.count > 1 {
                Text("\(model.selection.count) selected").foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 0)
            if model.spotify.connected, !model.source.isProviderSource, !model.selection.isEmpty {
                Button("Load Spotify Details", systemImage: "arrow.down.circle") {
                    model.loadDetails(for: model.selection)
                }
                .disabled(model.spotify.loading)
                .labelStyle(.iconOnly).help("Load Spotify details for up to 100 selected tracks")
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(AdaptiveLabelStyle(compact: width < 630))
        .padding(.horizontal, 16).padding(.vertical, 9)
    }
}

private struct ListeningLocation: Hashable {
    let source: Source
    let stage: ListeningStage
    let page: UUID?
}

struct AdaptiveLabelStyle: LabelStyle {
    var compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        if compact { Label(configuration).labelStyle(.iconOnly) } else { Label(configuration).labelStyle(.titleAndIcon) }
    }
}
