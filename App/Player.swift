import Domain
import Fixtures
import Observation
import Spotify
import SwiftUI

struct TrackStart: Equatable, Sendable {
    static let skipIntroMS = 120_000
    let id: TrackID
    let positionMS: Int

    var time: String {
        String(format: "%d:%02d", positionMS / 60_000, positionMS / 1_000 % 60)
    }
}

@MainActor @Observable
final class Player {
    let adapter: any PlaybackController
    let demo: Bool
    let output: String
    let onDesktop: Bool
    private(set) var state = PlaybackState()
    private(set) var observedAt = Date.distantPast
    private(set) var queued: TrackID?
    private var queuedIndicator: Task<Void, Never>?
    private(set) var selection: [TrackID] = []
    private(set) var busy = false
    private(set) var observing = false
    private(set) var denied = false
    private(set) var closed = false
    private(set) var requested: TrackID?
    private var starting: TrackStart?
    private var nextChoice: TrackStart?
    var failure: String?
    var proposed: [TrackID]?

    init(demo: Bool = false) {
        self.demo = demo
        onDesktop = !demo
        output = demo ? "Demo player" : "Spotify Desktop"
        if demo {
            adapter = FakePlayer()
        } else {
            adapter = DesktopPlayback()
            closed = !DesktopPlayback.isRunning
        }
    }

    init(client: SpotifyClient, device: SpotifyDevice) {
        demo = false
        onDesktop = false
        output = device.name
        adapter = WebPlayback(client: client, device: device)
    }

    func play(_ start: TrackStart) {
        guard demo == start.id.isDemo else { return }
        if busy {
            // Keep only the last explicit click while Connect acknowledges the previous one.
            nextChoice = starting == start ? nil : start
            return
        }
        run(snapshot: [start.id], positionMS: start.positionMS) {
            try await $0.playTrack(start.id, positionMS: start.positionMS)
        }
    }

    var chosenTrack: TrackID? { (nextChoice ?? starting)?.id }

    func discardPendingSelection() { nextChoice = nil }

    private func finishCommand() {
        busy = false
        starting = nil
        if let start = nextChoice {
            nextChoice = nil
            play(start)
        }
    }

    func playAll(_ entries: [Song], startingAt id: UUID?) {
        let start = entries.firstIndex { $0.id == id } ?? 0
        let ids = entries.dropFirst(start).map(\.entry.trackID)
        guard !ids.isEmpty, ids.allSatisfy({ demo == $0.isDemo }) else { return }
        if ids.count > adapter.capabilities.selectionLimit {
            proposed = ids
            return
        }
        playList(ids)
    }

    func playList(_ ids: [TrackID]) {
        guard !ids.isEmpty, ids.allSatisfy({ demo == $0.isDemo }) else { return }
        run(snapshot: ids) { try await $0.playSelection(ids, startAt: 0) }
    }

    func toggle() { run { try await $0.toggle() } }
    func next() { run { try await $0.next() } }
    func previous() { run { try await $0.previous() } }
    func observe() { run(readOnly: true) { _ in } }

    func seek(toMS position: Int, in id: TrackID) {
        guard adapter.capabilities.canSeek, let track = state.track, track.id == id, let duration = track.durationMS else {
            return
        }
        run { try await $0.seek(toMS: min(max(position, 0), duration - 1)) }
    }

    func enqueue(_ id: TrackID) {
        guard !busy, !id.isDemo, adapter.capabilities.canQueue else { return }
        busy = true
        failure = nil
        requested = id
        queuedIndicator?.cancel()
        queued = nil
        Task { [self] in
            do {
                try await adapter.enqueue(id)
                queued = id
                queuedIndicator = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    self?.queued = nil
                }
            } catch { failure = error.localizedDescription }
            finishCommand()
        }
    }

    // Refresh at a predicted transition, never poll the Web API for progress.
    func checkTransition() async {
        guard !onDesktop, state.isPlaying, let duration = state.track?.durationMS,
            let elapsed = state.progressMS, duration > elapsed
        else { return }
        let remaining = Double(duration - elapsed) / 1_000 - Date().timeIntervalSince(observedAt)
        do { try await Task.sleep(for: .seconds(max(1, remaining + 0.8))) } catch { return }
        if !busy && !Task.isCancelled { observe() }
    }

    func checkDesktop() {
        guard onDesktop else { return }
        closed = !DesktopPlayback.isRunning
        if closed {
            state = PlaybackState()
            observing = false
        }
    }

    func pollDesktop() async {
        guard onDesktop, observing else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard observing else { return }
            if !busy { observe() }
        }
    }

    private func run(
        snapshot: [TrackID]? = nil,
        positionMS: Int = 0,
        readOnly: Bool = false,
        _ command: @escaping @Sendable (any PlaybackController) async throws -> Void
    ) {
        guard !busy else { return }
        busy = true
        failure = nil
        requested = snapshot?.first
        starting = snapshot?.first.map { TrackStart(id: $0, positionMS: positionMS) }
        Task {
            defer { finishCommand() }
            do {
                try await command(adapter)
                if let snapshot { selection = snapshot }
                guard nextChoice == nil else { return }
                if !readOnly, !demo, !onDesktop {
                    try await Task.sleep(for: .milliseconds(320))
                }
                guard nextChoice == nil else { return }
                let observed = try await adapter.observedState()
                if observed != state || !readOnly { observedAt = Date() }
                state = observed
                closed = false
                denied = false
                observing = onDesktop
            } catch {
                state = PlaybackState()
                observing = false
                closed = error as? DesktopError == .closed
                denied = error as? DesktopError == .permission
                failure = error.localizedDescription
            }
        }
    }
}

struct SpotifyCredit: View {
    var track: TrackID?
    var destination: URL?
    var body: some View {
        if track?.isDemo != true {
            Link(destination: destination ?? track?.url ?? URL(string: "https://open.spotify.com/")!) {
                Image("SpotifyLogo").resizable().scaledToFit().frame(width: 76, height: 24)
            }
            .buttonStyle(.plain).accessibilityLabel("Open in Spotify")
            .help("Open in Spotify")
        }
    }
}

struct Transport: View {
    let model: Workspace
    var mini = false
    @Environment(\.openWindow) private var openWindow
    @State private var showQueue = false
    @State private var outputs = false
    @State private var width: CGFloat = 880
    private var narrow: Bool { width < 710 }
    var player: Player { model.player }

    var body: some View {
        VStack(spacing: 8) {
            if let failure = player.failure {
                HStack {
                    Label(failure, systemImage: "exclamationmark.circle").fixedSize(horizontal: false, vertical: true)
                    if let id = player.requested, !model.demo {
                        Link("Open in Spotify", destination: id.url)
                    }
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { player.failure = nil }.labelStyle(.iconOnly)
                }
                .font(.callout)
            }
            HStack(spacing: mini ? 14 : 10) {
                if let track = player.state.track {
                    current(track).frame(minWidth: mini ? 0 : min(150, width * 0.23), alignment: .leading)
                    if model.spotify.connected, !mini, player.state.progressMS != nil {
                        Button("Explore this moment", systemImage: "waveform.badge.magnifyingglass") {
                            if NSEvent.modifierFlags.contains(.option) { model.lovePlayingMoment() }
                            else { model.showMoments(track) }
                        }.labelStyle(.iconOnly).foregroundStyle(Ink.action)
                            .help("Explore this moment (⌘6). Option-click to love it here (⌥⌘6).")
                    }
                    if !mini, width > 540, let entry = model.entry(for: track) {
                        Button(
                            entry.reaction == .love ? "Remove from Loved" : "Love this track",
                            systemImage: entry.reaction == .love ? "heart.fill" : "heart"
                        ) {
                            model.react(.love, to: entry)
                        }.labelStyle(.iconOnly).disabled(!model.editable)
                            .foregroundStyle(entry.reaction == .love ? Ink.action : .secondary)
                            .help("Love the track playing now in Cadence")
                    }
                    Spacer(minLength: 2)
                    if !mini {
                        VStack(spacing: 3) {
                            buttons
                            if !narrow, let duration = track.durationMS, player.state.progressMS != nil {
                                PlaybackProgress(player: player, id: track.id, duration: duration)
                                    .frame(width: min(340, width * 0.30)).id(track.id)
                            }
                        }
                        .layoutPriority(1)
                        Spacer(minLength: 2)
                    }
                } else {
                    status
                    Spacer(minLength: 0)
                }
                if !mini {
                    if narrow, model.spotify.hasPlayback, player.state.track != nil {
                        Menu("Playback Options", systemImage: "ellipsis.circle") {
                            if player.adapter.capabilities.liveQueue {
                                Button("Up Next") { showQueue = true }
                                Button("Refresh Playback", action: player.observe)
                            }
                            Button("Choose Output…") { outputs = true }
                        }
                        .labelStyle(.iconOnly).menuIndicator(.hidden).menuStyle(.borderlessButton)
                        .fixedSize().disabled(player.busy).help("Playback on \(player.output)")
                        SpotifyCredit(track: player.state.track?.id)
                    } else {
                        destinations
                    }
                }
            }
            if !mini, narrow, let track = player.state.track, let duration = track.durationMS,
                player.state.progressMS != nil
            {
                PlaybackProgress(player: player, id: track.id, duration: duration).id(track.id)
            }
            if mini {
                HStack(spacing: 14) {
                    if let track = player.state.track {
                        buttons
                        Button("Tag Current Track", systemImage: "tag") {
                            if let entry = model.entry(for: track) {
                                openWindow(id: "library")
                                model.sheet = .tags([entry])
                            }
                        }
                        .disabled(
                            !model.editable || model.sheet != nil || model.entry(for: track) == nil
                        )
                        .labelStyle(.iconOnly).help("Tag this track in the library")
                    }
                    Spacer(minLength: 0)
                    destinations
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .background(Ink.paper)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) {
            _ in
            player.checkDesktop()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) {
            _ in
            player.checkDesktop()
        }
        .onChange(of: player.state.track) {
            if let track = player.state.track, model.spotify.connected, model.spotify.info(track.id) == nil {
                model.spotify.cache([track])
            }
            model.refresh()
        }
        .popover(isPresented: $showQueue) { UpNext(model: model) }
        .sheet(isPresented: $outputs) { OutputPicker(model: model) }
        .confirmationDialog(
            "Play a smaller selection?",
            isPresented: Binding(
                get: { !mini && player.proposed != nil }, set: { if !$0 { player.proposed = nil } }
            ), presenting: player.proposed
        ) { tracks in
            Button("Play first \(player.adapter.capabilities.selectionLimit)") {
                player.playList(Array(tracks.prefix(player.adapter.capabilities.selectionLimit)))
            }
        } message: { tracks in
            Text(
                "There are \(tracks.count) tracks from this row. Cadence sends up to \(player.adapter.capabilities.selectionLimit) per request. Shuffle and device settings can change the order."
            )
        }
    }

    private func current(_ track: TrackInfo) -> some View {
        Button {
            if mini { openWindow(id: "library") }
            model.showPlayback()
        } label: {
            HStack(spacing: 10) {
                Sleeve(browser: model.spotify, track: track, size: mini ? 34 : 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).fontWeight(.semibold)
                    Text(track.artist).font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1)
            }
        }.buttonStyle(.plain).help("Now Playing\n" + track.title + "\n" + track.artist)
            .accessibilityLabel("Now Playing, \(track.title), \(track.artist)")
    }

    @ViewBuilder private var status: some View {
        Image(systemName: "waveform").foregroundStyle(.secondary)
        if model.demo {
            Text(
                model.stage == .library && model.tableMode
                    ? "Double-click a track to play" : "Click a cover to play or its title to browse"
            )
            .foregroundStyle(.secondary).lineLimit(2)
        } else if model.needsOutput {
            Text("Play in your browser or on another device").foregroundStyle(.secondary).lineLimit(2)
        } else if player.closed {
            Text("Spotify is closed").foregroundStyle(.secondary)
            Button("Open Spotify") {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: DesktopPlayback.bundleID) {
                    NSWorkspace.shared.openApplication(at: url, configuration: .init())
                } else {
                    NSWorkspace.shared.open(URL(string: "https://www.spotify.com/download/mac/")!)
                }
            }
        } else if player.denied {
            Button("Automation Settings") {
                NSWorkspace.shared.open(
                    URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
            Button("Check Again", action: player.observe)
        } else if player.observing {
            Text("No active track").foregroundStyle(.secondary)
            Button("Play/Pause", action: player.toggle)
        } else {
            Button("Play/Pause", systemImage: "playpause.fill", action: player.toggle)
                .labelStyle(.iconOnly).disabled(player.busy)
                .help("Play or pause on \(player.output) (Space)")
            Button(player.onDesktop ? "Show Current Track" : "Check Playback", action: player.observe)
                .disabled(player.busy)
        }
    }

    private var buttons: some View {
        HStack(spacing: 18) {
            Button("Previous", systemImage: "backward.fill", action: player.previous)
            Button(
                player.state.isPlaying ? "Pause" : "Play",
                systemImage: player.state.isPlaying ? "pause.fill" : "play.fill", action: player.toggle
            )
            .font(.title2)
            Button("Next", systemImage: "forward.fill", action: player.next)
        }
        .buttonStyle(.plain).labelStyle(.iconOnly).disabled(player.busy)
    }

    @ViewBuilder private var destinations: some View {
        if !player.selection.isEmpty || player.adapter.capabilities.liveQueue {
            Button("Up Next", systemImage: "list.bullet", action: { showQueue = true })
                .help("Up Next").labelStyle(.iconOnly)
        }
        if model.demo {
            Text("Demo · No audio").font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        } else {
            if model.spotify.hasPlayback {
                if !player.onDesktop {
                    Button("Refresh Playback", systemImage: "arrow.clockwise", action: player.observe)
                        .labelStyle(.iconOnly).help("Refresh playback on the selected device")
                        .disabled(player.busy)
                }
                Button {
                    outputs = true
                } label: {
                    Label(model.needsOutput ? "Choose Output" : player.output, systemImage: "hifispeaker")
                        .labelStyle(AdaptiveLabelStyle(compact: !mini && width < 800 && !model.needsOutput))
                        .lineLimit(1).frame(maxWidth: mini ? 135 : width < 800 ? 95 : 156)
                }
                .disabled(player.busy).help("Choose a Spotify Connect device\n\(player.output)")
            } else if !mini {
                Text(player.output).font(.callout)
                    .lineLimit(1).help("Spotify Desktop may be controlling another device. The output isn’t reported.")
            }
            SpotifyCredit(track: player.state.track?.id ?? model.single?.entry.trackID)
        }
    }
}

struct UpNext: View {
    let model: Workspace
    @State private var queue: [TrackInfo]?
    @State private var loading = false
    @State private var issue: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let queue {
                Text("Live Spotify queue").font(.headline)
                Text("Last requested queue for Spotify’s active device.").font(.callout).foregroundStyle(.secondary)
                List(Array(queue.enumerated()), id: \.offset) { _, track in
                    Link(track.title + " · " + track.artist, destination: track.id.url)
                }
                .overlay { if queue.isEmpty { Text("No available tracks in the queue.") } }
                Button("Show Local Selection") { self.queue = nil }
            } else {
                Text("Local selection · \(model.player.selection.count)").font(.headline)
                Text(
                    model.demo
                        ? "Frozen when you pressed Play."
                        : "Frozen at playback. Changes to rules won’t edit Spotify’s queue. Shuffle or device settings can change the order."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                List(model.player.selection, id: \.self) { id in
                    HStack {
                        Text(
                            model.info(for: id)?.title ?? model.library.entries.first { $0.trackID == id }?.label.nonempty
                                ?? "Track · \(id.rawValue.suffix(7))")
                        Spacer()
                        if !model.demo { Link("Open", destination: id.url) }
                    }
                }
            }
            if let issue { Text(issue).foregroundStyle(.secondary).font(.callout) }
            if model.player.adapter.capabilities.liveQueue {
                Button(loading ? "Loading…" : "Read Live Spotify Queue") {
                    loading = true
                    issue = nil
                    Task {
                        defer { loading = false }
                        do { queue = try await model.spotify.client.queue() } catch { issue = error.localizedDescription }
                    }
                }.disabled(loading)
            }
            if !model.demo { SpotifyCredit() }
        }.padding(16).frame(width: 350, height: 340)
    }
}

extension String {
    fileprivate var nonempty: String? { isEmpty ? nil : self }
}

struct MiniPlayer: View {
    let model: Workspace
    @AppStorage("player-on-top") private var floating = true
    var body: some View {
        VStack(spacing: 0) {
            Transport(model: model, mini: true)
        }
        .frame(minWidth: 386, maxWidth: .infinity, minHeight: 90, maxHeight: .infinity)
        .toolbar {
            Toggle("Always on Top", systemImage: "pin", isOn: $floating)
                .help("Keep the mini-player above other windows")
        }
        .background(WindowLevel(floating: floating))
    }
}

private struct WindowLevel: NSViewRepresentable {
    let floating: Bool
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            nsView.window?.level = floating ? .floating : .normal
        }
    }
}
