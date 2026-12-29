import Domain
import Spotify
import SwiftUI

struct CadenceSettings: View {
    let model: Workspace
    @State private var clientID = ""
    @State private var port = "43821"
    @State private var features = Set(SpotifyFeature.allCases)
    @State private var login: Task<Void, Never>?
    @State private var disconnecting = false
    @State private var erasing = false
    @State private var status: String?
    private var spotify: SpotifyBrowser { model.spotify }
    private var redirect: String { "http://127.0.0.1:\(port)/callback" }
    private var validPort: UInt16? {
        guard let value = UInt16(port), value >= 1024, String(value) == port else { return nil }
        return value
    }
    private var locked: Bool { !model.editable || model.sheet != nil || spotify.signingIn }

    private func chooseSoundFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Prepare locally"
        panel.message = "Choose your Embeat folder with model.pt and the three Parquet files. A new catalog needs about 37 GB."
        if panel.runModal() == .OK, let url = panel.url { model.sound.start(importing: url) }
    }

    var body: some View {
        TabView {
            Form {
                Section {
                    if model.demo {
                        Text(
                            "The demo uses a separate library and a silent player. Switch to your personal library to connect."
                        )
                        Button("Open Personal Library") { Task { await model.open(demo: false) } }
                            .disabled(locked)
                    } else {
                        setup
                    }
                } header: {
                    HStack {
                        SpotifyCredit()
                        Spacer()
                        Label(
                            model.demo ? "Demo" : spotify.connected ? "Connected" : "Local mode",
                            systemImage: spotify.connected ? "checkmark.circle" : "internaldrive"
                        )
                        .foregroundStyle(.secondary)
                    }
                }
                if !model.demo, spotify.binding != nil || model.defaults.bool(forKey: "spotify-linked") {
                    Section {
                        Button("Disconnect Spotify…", role: .destructive) { disconnecting = true }
                            .disabled(locked)
                    }
                }
            }
            .tabItem { Label("Spotify", systemImage: "music.note") }
            Form {
                Section(model.demo ? "Demo Library" : "Personal Library") {
                    LabeledContent("Tracks", value: model.library.entries.count.formatted())
                    LabeledContent("Tags", value: model.library.tags.count.formatted())
                    LabeledContent("Smart playlists", value: model.library.playlists.count.formatted())
                    Button("Show in Finder") { NSWorkspace.shared.open(model.directory) }
                }
                if !model.demo && spotify.binding != nil {
                    Section("Search cache") {
                        Text(spotify.cacheIssue ?? "Cadence searches this Mac first. Results stay cached while Spotify access is active. Use Reload to check Spotify. No audio is stored.")
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Clear Search Cache") {
                            Task {
                                do {
                                    try await spotify.client.clearSearchCache()
                                    status = "Search cache cleared."
                                } catch { status = error.localizedDescription }
                            }
                        }.disabled(locked)
                    }
                }
                Section("Local data") {
                    Text(
                        "Use Library → Back Up Library before erasing. Cadence never changes your saved tracks or playlists on Spotify."
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    if model.demo {
                        Button("Reset Demo Library…") { erasing = true }.disabled(locked)
                    } else {
                        Button("Erase Local Data…", role: .destructive) { erasing = true }.disabled(locked)
                    }
                }
                if let status { Text(status).foregroundStyle(.secondary) }
            }
            .tabItem { Label("Library", systemImage: "internaldrive") }
            if !model.demo {
                Form {
                    Section("Explore by sound") {
                        LabeledContent {
                            if model.sound.busy { ProgressView().controlSize(.small) }
                            Text(model.sound.status).foregroundStyle(.secondary)
                        } label: {
                            Label("Embeat", systemImage: "waveform")
                        }
                        if let error = model.sound.issue {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                        }
                        Text("Cadence compares tracks on this Mac. If a track has no local profile, Explore uses its other sources.")
                            .fixedSize(horizontal: false, vertical: true)
                        if model.sound.busy {
                            Button("Pause preparation") { model.sound.pause() }
                        } else if model.sound.popularityReady {
                            Button("Show catalog in Finder") { NSWorkspace.shared.open(model.sound.directory) }
                        } else {
                            Button("Choose source folder…") { chooseSoundFiles() }
                            Button("Check again") { model.sound.start() }
                        }
                    }
                    Section("Reinstalling Cadence") {
                        Text("Keep the three Embeat 45M Parquet files and the EmbeatMLP model.pt together in Music/Cadence/Embeat. Cadence rebuilds missing files at launch. You can also choose a different source folder.")
                            .fixedSize(horizontal: false, vertical: true)
                        if let folder = model.sound.recoveryFolder, FileManager.default.fileExists(atPath: folder.path) {
                            Button("Show source files in Finder") { NSWorkspace.shared.open(folder) }
                        }
                        Text("GD Studio · Embeat 45M (ae53c75e) · EmbeatMLP (69b0e6ca). Source terms apply.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .tabItem { Label("Sound", systemImage: "waveform") }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 570)
        .onChange(of: spotify.binding, initial: true) {
            let previous = spotify.binding
            clientID = previous?.clientID ?? model.defaults.string(forKey: "spotify-client-id") ?? ""
            port = String(previous?.port ?? 43821)
            features = previous?.features ?? Set(SpotifyFeature.allCases)
            if model.connectOnLaunch, model.editable {
                model.connectOnLaunch = false
                if !model.demo, !spotify.connected, !clientID.cleanedName.isEmpty { signIn() }
            }
        }
        .onDisappear { login?.cancel() }
        .confirmationDialog("Disconnect Spotify?", isPresented: $disconnecting) {
            Button("Disconnect", role: .destructive) {
                Task { await model.disconnect() }
            }
        } message: {
            Text(
                "Deletes the saved credential, cached Spotify content, moments, sound profiles, Spotify source pins and tracks added only through Spotify, including edits to those tracks. Pasted links, tags and smart playlists remain. Undo history will be cleared."
            )
        }
        .confirmationDialog(model.demo ? "Reset demo library?" : "Erase the personal library?", isPresented: $erasing) {
            Button(model.demo ? "Reset Demo" : "Erase Local Data", role: .destructive) {
                Task { status = await model.eraseLocalData() }
            }
        } message: {
            Text(
                model.demo
                    ? "Replace all demo edits with the original sample tracks. This can’t be undone."
                    : "This permanently removes personal links, labels, tags, playlists, snoozes, pins, moments, sound profiles and undo history. Spotify authorization stays in Keychain until you disconnect."
            )
        }
    }

    @ViewBuilder private var setup: some View {
        Text(
            spotify.connected
                ? "Select a track and press Return to play. Choose your browser or another device from the output menu at the bottom of the library."
                : "Connect for search, saved tracks and Spotify Connect. Organizing links and controlling Spotify Desktop work without a developer account."
        )
        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
        Link(
            "1. Create a personal Web API app in the Developer Dashboard ↗",
            destination: URL(string: "https://developer.spotify.com/dashboard")!)
        VStack(alignment: .leading, spacing: 6) {
            Text("2. Register this exact redirect URI")
            HStack {
                Text(redirect).monospaced().textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(redirect, forType: .string)
                }.disabled(validPort == nil)
            }
            HStack {
                TextField("Port", text: $port).textFieldStyle(.roundedBorder).frame(width: 125)
                Text("Register the new URI if you change ports.").font(.caption).foregroundStyle(.secondary)
            }
        }.disabled(spotify.signingIn)
        VStack(alignment: .leading, spacing: 6) {
            Text("3. Public Client ID")
            TextField("Paste Client ID", text: $clientID)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled().disabled(spotify.signingIn)
                .accessibilityLabel("Public Client ID")
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("Enable alongside catalog search")
            HStack(spacing: 16) {
                feature("Saved tracks", .saved)
                feature("Playlists", .playlists)
                feature("Playback & queue", .playback)
            }.toggleStyle(.checkbox)
        }.disabled(spotify.signingIn)
        if let issue = spotify.setupError {
            Label(issue, systemImage: "exclamationmark.triangle")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            if spotify.signingIn {
                ProgressView().controlSize(.small)
                Text("Waiting for your browser…")
                Spacer()
                Button("Cancel") { login?.cancel() }
            } else {
                Text("Requires Premium. Sign in through your browser.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(spotify.binding == nil ? "Connect" : "Authorize Again", action: signIn)
                    .disabled(locked || clientID.cleanedName.isEmpty || validPort == nil)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func signIn() {
        guard let port = validPort, !locked else { return }
        login = Task { [clientID, features] in
            await model.connect(clientID: clientID, port: port, features: features)
            if !Task.isCancelled, spotify.connected { NSApp.activate() }
        }
    }

    private func feature(_ name: String, _ feature: SpotifyFeature) -> some View {
        Toggle(
            name,
            isOn: Binding(
                get: { features.contains(feature) },
                set: {
                    if $0 { features.insert(feature) } else { features.remove(feature) }
                }))
    }
}
