import Domain
import Spotify
import SwiftUI

extension Workspace {
    // Store only the routing preference. Spotify device IDs can change between sessions.
    var needsOutput: Bool {
        spotify.hasPlayback && player.onDesktop
            && (player.closed || player.denied || defaults.bool(forKey: "personal.preferConnect"))
    }

    func play(_ id: TrackID, positionMS: Int = 0) {
        let start = TrackStart(id: id, positionMS: positionMS)
        if needsOutput || (positionMS > 0 && player.onDesktop) {
            sheet = .output(start)
        } else {
            player.play(start)
        }
    }

    func canSkipIntro(_ track: TrackInfo?) -> Bool {
        spotify.hasPlayback && (track?.durationMS ?? 0) > TrackStart.skipIntroMS
    }

    func playOrPause(_ id: TrackID, info: TrackInfo?, skipIntro: Bool = NSEvent.modifierFlags.contains(.option)) {
        if skipIntro, canSkipIntro(info) {
            play(id, positionMS: TrackStart.skipIntroMS)
        } else if !player.busy && player.state.track?.id == id {
            player.toggle()
        } else {
            play(id)
        }
    }

    func chooseOutput(_ device: SpotifyDevice?, playing track: TrackStart?) {
        guard !demo, spotify.hasPlayback, !player.busy, device?.canPlay != false else { return }
        guard device != nil || (track?.positionMS ?? 0) == 0 else { return }
        defaults.set(device != nil, forKey: "personal.preferConnect")
        player = device.map { Player(client: spotify.client, device: $0) } ?? Player()
        if let track { player.play(track) } else if device?.isActive == true { player.observe() }
    }
}

struct StartTimeActions: View {
    let model: Workspace
    let track: TrackInfo

    var body: some View {
        if model.spotify.connected, track.durationMS != nil {
            Button("Explore a moment…", systemImage: "waveform.badge.magnifyingglass") {
                model.showMoments(track)
            }
        }
        if model.spotify.hasPlayback, let duration = track.durationMS, duration > 1000 {
            if model.canSkipIntro(track) {
                Button("Play at 2:00", systemImage: "forward.end.fill") {
                    model.play(track.id, positionMS: TrackStart.skipIntroMS)
                }
            }
            Button("Start at…", systemImage: "timer") { model.sheet = .startAt(track) }
        }
    }
}

struct StartTimeEditor: View {
    let model: Workspace
    let track: TrackInfo
    @State private var time: String
    @FocusState private var editing: Bool

    init(model: Workspace, track: TrackInfo) {
        self.model = model
        self.track = track
        let seconds = model.canSkipIntro(track) ? TrackStart.skipIntroMS / 1000 : max(1, (track.durationMS ?? 0) / 2000)
        _time = State(initialValue: String(format: "%d:%02d", seconds / 60, seconds % 60))
    }

    private var position: Int? {
        guard let seconds = DurationFilter.parse(time), let duration = track.durationMS,
            seconds * 1000 < duration, seconds * 1000 <= Int32.max
        else { return nil }
        return seconds * 1000
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Start at").font(.title2.bold())
                Spacer()
                SpotifyCredit(track: track.id)
            }
            HStack(spacing: 12) {
                Sleeve(browser: model.spotify, track: track, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title).fontWeight(.semibold)
                    Text(track.artist).foregroundStyle(.secondary)
                }.lineLimit(1)
                Spacer()
                Text(track.durationText ?? "").monospacedDigit().foregroundStyle(.secondary)
            }
            TextField("Minutes or m:ss", text: $time)
                .accessibilityLabel("Start time").monospacedDigit()
                .textFieldStyle(.roundedBorder).focused($editing)
            Text(
                position == nil
                    ? "Choose a time before the end of the track, in minutes or m:ss."
                    : "Enter minutes or m:ss. Only this play starts here."
            )
            .font(.callout).foregroundStyle(position == nil ? Ink.action : Ink.quiet)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(model.player.onDesktop ? "Choose Output…" : "Play") {
                    guard let position else { return }
                    model.sheet = nil
                    model.play(track.id, positionMS: position)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(position == nil || !model.spotify.hasPlayback)
            }
        }
        .padding(20).frame(width: 386)
        .onAppear { editing = true }
    }
}

struct OutputPicker: View {
    let model: Workspace
    var pending: TrackStart?
    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var issue: String?
    @State private var generation = 0
    @State private var awaitingBrowser = false
    @State private var devices: [SpotifyDevice] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(pending == nil ? "Choose Output" : "Play on…").font(.title2.bold())
                Spacer()
                SpotifyCredit()
            }
            if let pending {
                HStack {
                    Text(
                        model.songs.first { $0.entry.trackID == pending.id }?.title
                            ?? model.info(for: pending.id)?.title ?? pending.id.uri
                    )
                    .foregroundStyle(.secondary).lineLimit(1)
                    if pending.positionMS > 0 {
                        Label(pending.time, systemImage: "timer").monospacedDigit().foregroundStyle(Ink.action)
                    }
                }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Label("On this Mac", systemImage: "globe").font(.headline)
                        Spacer()
                        Button("Open Web Player ↗", action: openBrowser)
                    }
                    Text(
                        "Sign in with the same Spotify account and leave the tab open. Return here and select your browser below."
                    )
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                }.padding(6)
            }
            HStack {
                Text("Spotify Connect").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Refresh", systemImage: "arrow.clockwise") { generation += 1 }
                    .buttonStyle(.borderless).disabled(loading)
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            } else if devices.isEmpty {
                Text(
                    loading
                        ? "Looking for devices…"
                        : "No devices found. Start playback in the browser or on a device, then refresh."
                )
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(Array(devices.enumerated()), id: \.offset) { _, device in
                            Button {
                                choose(device)
                            } label: {
                                HStack {
                                    Label(device.name, systemImage: pending == nil ? "hifispeaker" : "play.fill").lineLimit(
                                        1)
                                    Spacer()
                                    if device.isRestricted {
                                        Text("Restricted")
                                    } else if !device.canPlay {
                                        Text("Unavailable")
                                    } else if device.isActive {
                                        Text("Active").foregroundStyle(.secondary)
                                    }
                                }.frame(maxWidth: .infinity, minHeight: 23).contentShape(Rectangle())
                            }
                            .disabled(!device.canPlay || loading || model.player.busy)
                        }
                    }
                }.frame(height: CGFloat(min(devices.count, 5)) * 36)
            }
            Divider()
            HStack {
                if let pending, pending.positionMS > 0 {
                    Text("Choose a Connect device to start at \(pending.time).").foregroundStyle(.secondary)
                } else if DesktopPlayback.isRunning {
                    Button("Spotify Desktop", systemImage: "desktopcomputer") { choose(nil) }
                        .disabled(model.player.busy)
                        .help("Desktop may control another device. Check its output in Spotify.")
                } else {
                    Label("Spotify Desktop is closed", systemImage: "desktopcomputer").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Shuffle and device settings can affect track order.").font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.bordered)
        .padding(20).frame(width: 420)
        .task(id: generation) {
            guard model.spotify.hasPlayback else {
                dismiss()
                return
            }
            issue = nil
            loading = true
            do {
                let result = try await model.spotify.client.devices()
                try Task.checkCancellation()
                devices = result
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            loading = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard awaitingBrowser else { return }
            awaitingBrowser = false
            generation += 1
        }
        .onChange(of: model.spotify.hasPlayback) { if !model.spotify.hasPlayback { dismiss() } }
    }

    private func choose(_ device: SpotifyDevice?) {
        model.chooseOutput(device, playing: pending)
        dismiss()
    }

    private func openBrowser() {
        let workspace = NSWorkspace.shared
        let message = "Couldn’t open the web player. Visit open.spotify.com in your browser."
        guard let browser = workspace.urlForApplication(toOpen: URL(string: "https:")!) else {
            issue = message
            return
        }
        awaitingBrowser = true
        Task {
            do {
                _ = try await workspace.open(
                    [URL(string: "https://open.spotify.com/")!], withApplicationAt: browser, configuration: .init())
            } catch {
                awaitingBrowser = false
                issue = message
            }
        }
    }
}
