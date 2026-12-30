import Domain
import Spotify
import SwiftUI

private func gigabytes(_ bytes: Int) -> String {
    (Double(bytes) / 1_000_000_000).formatted(.number.precision(.fractionLength(0...1))) + " GB"
}

private extension Workspace {
    var soundAnchor: TrackInfo? {
        guard spotify.connected else { return nil }
        if let current = player.state.track { return current }
        if exploring, let seed = trail.current.similarTo { return seed }
        return commandEntries.first.flatMap { info(for: $0.trackID) }
    }

    func trySound(_ track: TrackInfo) {
        sound.dismissNotice()
        steer(.closer, from: track)
    }
}

struct SoundBanner: View {
    let model: Workspace
    @State private var hidden = false
    private var sound: SoundLibrary { model.sound }

    var body: some View {
        if model.sheet == nil {
            if sound.notice {
                strip {
                    Text("Sound is ready").fontWeight(.semibold)
                    Spacer()
                    if let track = model.soundAnchor {
                        Button("Explore this track") { model.trySound(track) }.help(track.title)
                    }
                    Button("Dismiss") { sound.dismissNotice() }
                }
            } else if sound.installing && (sound.stage == .downloading || sound.stage == .preparing) {
                strip {
                    Text(sound.status).lineLimit(1)
                    Spacer()
                    if sound.stage == .downloading {
                        Text(gigabytes(sound.received) + " / " + gigabytes(SoundLibrary.downloadSize)).monospacedDigit()
                    }
                    Button("Details") { model.sheet = .sound }
                }
            } else if sound.installing && [.access, .authorizing, .storage, .paused].contains(sound.stage) {
                strip {
                    Text(sound.status).lineLimit(1)
                    Spacer()
                    Button("View setup") { model.sheet = .sound }
                    Button("Dismiss") { sound.dismissNotice() }
                }
            } else if model.exploring, model.trail.current.similarTo != nil, !model.trail.loading,
                !model.trail.current.tracks.isEmpty, sound.stage == .offer, !hidden,
                !model.defaults.bool(forKey: "sound-offer-dismissed")
            {
                strip {
                    Text("More like this").fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Button("Compare tempo & energy") {
                        dismissOffer()
                        model.sheet = .sound
                    }
                    Button("Later") { dismissOffer() }.help("Available in Settings → Sound")
                }
            }
        }
    }

    private func dismissOffer() {
        hidden = true
        model.defaults.set(true, forKey: "sound-offer-dismissed")
    }

    private func strip(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "waveform").foregroundStyle(Ink.action)
            content()
        }
        .font(.callout).foregroundStyle(Ink.type).buttonStyle(PressStyle(compact: true))
        .padding(.horizontal, 16).padding(.vertical, 5)
        .background(Ink.butter.opacity(0.32)).overlay(alignment: .bottom) { Divider() }
    }
}

struct SoundSetup: View {
    let model: Workspace
    let inSettings: Bool
    @State private var explainAccess = false
    @State private var confirmRemoval = false
    @State private var keepSources = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    private var sound: SoundLibrary { model.sound }
    private var terms: Bool { explainAccess && sound.stage == .offer }
    private var size: String { gigabytes(SoundLibrary.downloadSize) }

    private var heading: String {
        switch sound.stage {
        case .offer: terms ? "Your access to Embeat" : "Explore by sound"
        case .authorizing: "Connect Hugging Face"
        case .access: "Allow dataset access"
        case .storage: "Choose a drive"
        case .downloading: "Downloading profiles"
        case .preparing: "Preparing your catalog"
        case .paused: "Setup paused"
        case .offline: "Drive unavailable"
        case .retained: "Rebuild offline"
        case .ready: "Sound is ready"
        case .removing: "Removing files"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("EMBEAT   /   GD STUDIO").font(.caption.bold()).tracking(1.35).foregroundStyle(Ink.action)
                        Text(heading).font(.system(size: 30, weight: .bold, design: .serif))
                    }
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
                    .padding(.trailing, 68)
                    content
                    if let issue = sound.issue {
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Ink.action).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28).padding(.top, 14).padding(.bottom, 20)
                .background(alignment: .topTrailing) {
                    Vinyl().overlay {
                        Circle().fill(Ink.action).padding(48)
                        Circle().fill(Ink.paper).frame(width: 9)
                    }
                    .frame(width: 150, height: 150).rotationEffect(.degrees(26))
                    .shadow(color: Ink.shadow, radius: 7, y: 5)
                    .offset(x: 42, y: -44).accessibilityHidden(true)
                }
            }
            Divider()
            HStack(spacing: 10) {
                actions
                Spacer(minLength: 0)
                if !inSettings {
                    Button(sound.stage == .offer && !terms ? "Later" : "Back to music") {
                        if sound.stage == .offer { sound.leaveSetup() }
                        dismiss()
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.quiet).keyboardShortcut(.cancelAction)
                }
            }
            .buttonStyle(PressStyle()).padding(.horizontal, 24).frame(height: 72)
            .background(Ink.paper)
        }
        .background { ListeningBackdrop() }
        .foregroundStyle(Ink.type).tint(Ink.action)
        .preferredColorScheme(.light)
        .onChange(of: sound.stage) {
            if sound.stage == .storage || sound.stage == .ready { explainAccess = false }
        }
        .confirmationDialog(keepSources ? "Remove the sound index?" : "Remove Cadence’s catalog files?",
            isPresented: $confirmRemoval
        ) {
            Button(keepSources ? "Remove Index" : "Remove Files", role: .destructive) {
                sound.remove(keepSources: keepSources)
            }
        } message: {
            Text(keepSources
                ? "Keep \(size) of source files on this drive. You can rebuild here without downloading again."
                : "This deletes the managed download and index. Your library, Spotify account and original imports stay intact.")
        }
    }

    @ViewBuilder private var content: some View {
        switch sound.stage {
        case .offer where !terms:
            note("You can already search by artist, style and duration. Add 45 million track profiles to compare the sound of songs on this Mac.")
            VStack(spacing: 15) {
                feature("metronome", "Same pulse", "Find tracks within two beats per minute.")
                feature("waveform", "More energy", "Turn up the intensity or try something softer.")
                feature("binoculars", "Less known", "Sort by historical popularity within a style.")
                feature("heart", "Love & Pass", "Move similar sounds up or down in your mix.")
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text("\(size) download  ·  About 37 GB on disk").fontWeight(.semibold)
                note("Profiles only. Spotify still plays the music.")
            }
        case .offer, .access:
            note("GD Studio limits this dataset to noncommercial study. Hugging Face asks you to share your account details with the author when you request access.")
            if sound.stage == .access {
                note("Request access on the dataset page with the same account you used to connect. Once approved, return here and check again.")
            } else {
                note("Continue only if you’re eligible. Sign in through your browser to let Cadence read public gated datasets you can access. You’ll choose a drive before downloading.")
            }
            Link(destination: SoundLibrary.datasetURL) {
                Label(sound.stage == .access ? "Request access on Hugging Face" : "Review Embeat 45M on Hugging Face",
                    systemImage: "arrow.up.right.square")
            }.fontWeight(.semibold)
            note("Cadence keeps your Spotify account and listening history private. It only contacts Hugging Face during setup.")
        case .authorizing:
            progress
            note("Finish in your browser. You can keep listening while you connect.")
        case .storage:
            note("Keep the source files and the search index together. You can rebuild from this drive without downloading again.")
            location(sound.destination)
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Source files", value: size)
                LabeledContent("Local index", value: "≈ 27.2 GB")
                Divider()
                LabeledContent("Space needed during setup", value: gigabytes(SoundLibrary.spaceBudget)).fontWeight(.semibold)
            }.monospacedDigit()
            if let free = sound.available {
                Label(gigabytes(free) + " available", systemImage: sound.canDownload ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(sound.canDownload ? Ink.quiet : Ink.action)
            } else { note("Cadence couldn’t read the free space. Choose another folder.") }
            if !sound.canDownload { Button("Check again") { sound.updateSpace() } }
        case .downloading, .preparing, .paused, .removing:
            progress
            if sound.stage != .removing {
                note("Keep listening. You can pause and resume in Settings → Sound, even after quitting Cadence.")
                if sound.isManaged { location(sound.directory) }
            }
            if sound.stage == .paused { removalOptions }
        case .ready:
            Label(sound.status, systemImage: "checkmark.circle.fill").fontWeight(.semibold)
            note("Choose More like this to compare tempo and energy where profiles are available. Other tracks still use Spotify Search.")
            location(sound.directory)
            if sound.isManaged { removalOptions }
            else if let recovery = sound.recoveryFolder {
                note("For offline recovery, keep your three Parquet files and model.pt in \(recovery.path). You can also choose your source folder after reinstalling.")
            }
            Link("Embeat 45M · ae53c75e   /   EmbeatMLP · 69b0e6ca", destination: SoundLibrary.datasetURL)
                .font(.caption)
        case .offline:
            note("Reconnect the drive or locate the catalog folder. Spotify search and playback remain available.")
            location(sound.directory)
            Button("Forget this location and keep the files") { sound.forgetMissingDrive() }.buttonStyle(.link)
        case .retained:
            note("The index was removed. Your \(size) of source files are still here. Rebuilding uses about 27.2 GB plus temporary space.")
            location(sound.directory)
            removalOptions
        }
    }

    @ViewBuilder private var actions: some View {
        switch sound.stage {
        case .offer where !terms:
            primary("Set up with Hugging Face") { explainAccess = true }
            Button("Use local files…") { choose(importing: true) }
        case .offer:
            primary("Connect Hugging Face ↗") { sound.connect() }
            Button("Back") { explainAccess = false; sound.leaveSetup() }
        case .access:
            primary("Check access again") { sound.connect() }
            Button("Switch account") { sound.connect(newAccount: true) }
            if !sound.isManaged {
                Button("Cancel") { explainAccess = false; sound.leaveSetup() }
            }
        case .storage:
            primary("Download \(size)") { sound.download() }.disabled(!sound.canDownload)
            Button("Choose drive…") { choose() }
            Button("Cancel") { explainAccess = false; sound.leaveSetup() }
        case .authorizing:
            Button("Cancel sign-in") { sound.pause() }
        case .preparing, .downloading:
            Button("Pause") { sound.pause() }
        case .ready:
            if let track = model.soundAnchor {
                primary("Explore this track") {
                    if inSettings { openWindow(id: "library") } else { dismiss() }
                    model.trySound(track)
                }.help(track.title)
            }
            Button("Show in Finder") { NSWorkspace.shared.open(sound.directory) }
        case .offline:
            primary("Reconnect") { sound.resume() }
            Button("Locate catalog…") { choose() }
        case .paused:
            primary(sound.needsDownload ? "Resume download" : "Resume preparation") { sound.resume() }
        case .retained:
            primary("Rebuild index") { sound.resume() }
        case .removing:
            ProgressView().controlSize(.small)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(sound.status).fontWeight(.semibold)
            if sound.stage == .downloading || (sound.stage == .paused && sound.needsDownload) {
                ProgressView(value: Double(sound.received), total: Double(SoundLibrary.downloadSize))
                Text("\(gigabytes(sound.received)) of \(size)").monospacedDigit()
            } else if sound.busy { ProgressView().progressViewStyle(.linear) }
        }
    }

    private var removalOptions: some View {
        HStack(spacing: 18) {
            if sound.stage == .ready {
                Button("Remove index only…") { keepSources = true; confirmRemoval = true }
            }
            Button(sound.stage == .paused ? "Cancel and remove files…" : "Remove all catalog files…") {
                keepSources = false
                confirmRemoval = true
            }
        }.buttonStyle(.link)
    }

    private func location(_ url: URL) -> some View {
        Label(url.path(percentEncoded: false), systemImage: "externaldrive")
            .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private func feature(_ symbol: String, _ label: String, _ description: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).frame(width: 21).foregroundStyle(Ink.action)
            Text(label).fontWeight(.semibold).frame(width: 109, alignment: .leading)
            note(description)
            Spacer(minLength: 0)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(Ink.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(PressStyle(prominent: true))
    }

    private func choose(importing: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = !importing
        panel.allowsMultipleSelection = false
        panel.prompt = importing ? "Use folder" : "Choose"
        panel.message = importing
            ? "Choose a Cadence Sound folder or the folder with model.pt and three Embeat Parquet files. A new local copy needs about 37 GB."
            : "Choose a location for Cadence Sound or select an existing catalog folder."
        if panel.runModal() == .OK, let url = panel.url {
            if importing { sound.start(importing: url) } else { sound.chooseDestination(url) }
        }
    }
}
