import Domain
import Spotify
import Storage
import SwiftUI
import UniformTypeIdentifiers

struct MomentView: View {
    let model: Workspace
    private var session: MomentSession { model.moments }
    @State private var words = ""
    @State private var editNote = false
    @State private var note = ""
    @State private var passed = false
    @State private var page = 0
    @FocusState private var asking: Bool

    var body: some View {
        GeometryReader { proxy in
            let inset = min(50, max(18, proxy.size.width * 0.04))
            let width = max(1, proxy.size.width - 2 * inset)
            let wide = width >= 718
            ScrollView {
                VStack(alignment: .leading, spacing: 23) {
                    if let issue = session.issue {
                        HStack {
                            Label(issue, systemImage: "exclamationmark.circle")
                            Spacer()
                            Button("Dismiss", systemImage: "xmark") { session.issue = nil }.labelStyle(.iconOnly)
                        }.foregroundStyle(Ink.action)
                    }
                    if let focus = session.current {
                        let columns =
                            wide
                            ? AnyLayout(HStackLayout(alignment: .top, spacing: 38))
                            : AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
                        columns {
                            anchor(focus, width: wide ? width * 0.44 : width, compact: !wide)
                                .frame(width: wide ? width * 0.44 : width, alignment: .leading)
                            suggestions(focus)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .id(focus.track.id)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Start with a moment", systemImage: "waveform.badge.magnifyingglass")
                                .font(.title.weight(.bold))
                            Text("While a song is playing, press ⌘6 to hold that spot and explore from there.")
                                .foregroundStyle(Ink.quiet).fixedSize(horizontal: false, vertical: true)
                            Button("Find music", systemImage: "magnifyingglass") { model.navigate(to: .search) }
                                .buttonStyle(PressStyle(prominent: true))
                        }.padding(.vertical, 26)
                    }
                    if !session.marks.isEmpty { saved }
                }
                .frame(width: width, alignment: .topLeading)
                .padding(.horizontal, inset).padding(.vertical, 22)
            }
        }
        .background(ListeningBackdrop())
        .foregroundStyle(Ink.type)
        .buttonStyle(.plain)
        .task(id: session.request) { await session.find(in: model) }
        .onChange(of: session.current?.point, initial: true) {
            words = session.current?.words ?? ""
            editNote = false
        }
        .onChange(of: model.focusCommands) {
            if session.current != nil { asking = true } else { model.navigate(to: .search) }
        }
    }

    private func anchor(_ focus: MomentFocus, width: CGFloat, compact: Bool) -> some View {
        let track = focus.track
        let point = focus.point
        let vote = session.mark(at: point)
        let size = compact ? min(106, width * 0.25) : min(218, width * 0.56)
        let layout =
            compact
            ? AnyLayout(HStackLayout(spacing: 16))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                Button {
                    model.playMoment(point)
                } label: {
                    Sleeve(browser: model.spotify, track: track, size: size)
                        .shadow(color: Ink.shadow, radius: 13, y: 9)
                }
                .help("Hear the lead-in to \(point.clock)")
                .accessibilityLabel("Replay \(track.title) at \(point.clock)")
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title).font(.system(size: compact || width < 350 ? 24 : 30, weight: .bold))
                        .tracking(-0.7).lineLimit(2).minimumScaleFactor(0.8)
                    Text(track.artist).font(.title3.weight(.medium)).foregroundStyle(Ink.quiet).lineLimit(1)
                }
            }
            if let duration = track.durationMS, duration > 0 {
                MomentTimeline(
                    point: point, duration: duration, profile: session.profile,
                    marks: session.marks.filter { $0.point.track == track.id },
                    select: session.select)
            }
            HStack(spacing: 7) {
                Button {
                    model.playMoment(point)
                } label: {
                    Label(point.clock, systemImage: "play.fill").monospacedDigit()
                }.buttonStyle(PressStyle(prominent: true)).help("Play from seven seconds before this moment")
                Button {
                    session.react(to: point, love: true)
                } label: {
                    Label(
                        vote?.loved == true ? "Loved" : "Love",
                        systemImage: vote?.loved == true ? "heart.fill" : "heart"
                    )
                    .labelStyle(.titleAndIcon)
                }
                .buttonStyle(PressStyle(selected: vote?.loved == true, compact: width < 310))
                .disabled(session.saving || session.store == nil)
                .help("Love this moment without changing the song’s rating")
                Button("Pass", systemImage: vote?.loved == false ? "hand.thumbsdown.fill" : "hand.thumbsdown") {
                    session.react(to: point, love: false)
                }
                .labelStyle(.iconOnly).buttonStyle(PressStyle(selected: vote?.loved == false, compact: true))
                .disabled(session.saving || session.store == nil).help("Avoid just this moment")
                Menu {
                    Button("Love and describe…", systemImage: "pencil") {
                        note = vote?.note ?? ""
                        editNote = true
                    }.disabled(session.store == nil || session.saving)
                    if session.analyzing {
                        Button("Cancel analysis", action: session.cancelAnalysis)
                    } else {
                        Button("Analyze my copy…", systemImage: "waveform") { chooseFile(for: track) }
                            .disabled(session.store == nil || track.durationMS == nil)
                        if session.profile != nil {
                            Button("Remove analysis", role: .destructive) { session.analyze(nil) }
                        }
                    }
                    Divider()
                    Link("Open in Spotify", destination: track.id.url)
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title2)
                }
                .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Moment options")
            }
            if vote?.loved == true || editNote {
                if editNote {
                    HStack {
                        TextField("What stands out here?", text: $note)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { saveDescription(point) }
                        Button("Save") { saveDescription(point) }
                            .buttonStyle(PressStyle(compact: true)).disabled(session.saving)
                        Button("Cancel", systemImage: "xmark") { editNote = false }.labelStyle(.iconOnly)
                    }
                    HStack(spacing: 6) {
                        quality("Build", .build, at: point)
                        quality("Drop", .contrast, at: point)
                        quality("Calm", .quieter, at: point)
                        quality("Drive", .driving, at: point)
                    }.disabled(session.saving)
                } else {
                    Button {
                        note = vote?.note ?? ""
                        editNote = true
                    } label: {
                        Label(
                            vote?.note.isEmpty == false ? vote?.note ?? "" : "Describe what you love here…",
                            systemImage: "pencil"
                        )
                        .font(.callout.weight(.medium)).foregroundStyle(Ink.action).lineLimit(2)
                    }
                }
            }
            if session.analyzing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Analyzing on this Mac…")
                    Button("Cancel", action: session.cancelAnalysis).foregroundStyle(Ink.action)
                }.font(.callout)
            } else if let profile = session.profile {
                let description = profile.description(at: point.seconds)
                let bpm = profile.bpm.map { "\(Int($0.rounded())) BPM" }
                Label(
                    (["Your file", bpm, description.isEmpty ? nil : description] as [String?]).compactMap { $0 }
                        .joined(separator: " · "), systemImage: "waveform"
                )
                .font(.callout).foregroundStyle(Ink.quiet).help("Estimated from your local copy")
            }
            SpotifyCredit(track: track.id)
        }
    }

    private func saveDescription(_ point: MomentPoint) {
        guard !session.saving else { return }
        session.react(to: point, love: true, note: note)
        editNote = false
    }

    private func quality(_ label: String, _ direction: MomentDirection, at point: MomentPoint) -> some View {
        Button(label) {
            session.react(to: point, love: true, note: label, quality: direction)
            editNote = false
        }.buttonStyle(PressStyle(compact: true))
    }

    private func chooseFile(for track: TrackInfo) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.prompt = "Analyze"
        panel.message =
            "Choose your copy of the same version of “\(track.title)”. Only its sound profile stays on this Mac. Playback remains on Spotify."
        panel.begin { response in
            if response == .OK, let url = panel.url, session.current?.track.id == track.id {
                session.analyze(url)
            }
        }
    }

    private func suggestions(_ focus: MomentFocus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Where next?").font(.title2.weight(.bold))
                Spacer()
                if session.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button("New paths", systemImage: "shuffle") { session.refresh(more: true) }
                        .font(.callout.weight(.semibold)).foregroundStyle(Ink.action)
                }
            }
            HStack {
                Image(systemName: "waveform").foregroundStyle(Ink.quiet)
                TextField("Same lift, but with guitars…", text: $words)
                    .textFieldStyle(.plain).focused($asking).onSubmit(submit)
                Button("Explore", systemImage: "arrow.up.circle.fill", action: submit)
                    .labelStyle(.iconOnly).font(.title2).foregroundStyle(Ink.action).disabled(words.cleanedName.isEmpty)
            }
            .padding(.horizontal, 12).frame(height: 42).background(Ink.glaze, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(asking ? Ink.action : Ink.type.opacity(0.12)))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(
                        [MomentDirection.similar, .driving, .quieter, .contrast, .build, .guitars, .instrumental],
                        id: \.self
                    ) { d in
                        Button(d == .similar ? "More like here" : d.title) {
                            words = ""
                            session.steer(d)
                        }.buttonStyle(PressStyle(selected: focus.direction == d && focus.words.isEmpty, compact: true))
                    }
                }
            }
            if session.profile == nil {
                Text("Love a moment and describe it to find others. Catalog picks play from the start.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true).foregroundStyle(Ink.quiet)
            }
            VStack(spacing: 5) {
                ForEach(Array(session.choices.enumerated()), id: \.element.id) { idx, choice in
                    MomentRow(model: model, choice: choice, color: Ink.sounds[idx % Ink.sounds.count]) {
                        session.choose(choice, in: model)
                    }
                }
            }
            if let problem = session.problem {
                Text(problem).foregroundStyle(Ink.quiet).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func submit() {
        let text = words.cleanedName
        guard !text.isEmpty else { return }
        asking = false
        if text.lowercased().hasPrefix("goto ") {
            model.searchSpotify(String(text.dropFirst(5)))
        } else {
            session.steer(.similar, words: text)
        }
    }

    private var saved: some View {
        let filtered = session.marks.filter { $0.loved != passed }
        let lastPage = max(0, filtered.count - 1) / 12
        let start = min(page, lastPage) * 12
        let marks = Array(filtered.dropFirst(start).prefix(12))
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(passed ? "Passed moments" : "Loved moments").font(.title3.weight(.bold))
                Spacer()
                if lastPage > 0 {
                    Button("Previous", systemImage: "chevron.left") { page -= 1 }
                        .labelStyle(.iconOnly).disabled(start == 0)
                    Button("Next", systemImage: "chevron.right") { page += 1 }
                        .labelStyle(.iconOnly).disabled(page >= lastPage)
                }
                Button(passed ? "Show Loved" : "Show Passed") {
                    passed.toggle()
                    page = 0
                }
                .font(.callout).foregroundStyle(Ink.quiet)
            }
            if marks.isEmpty {
                Text(passed ? "No passed moments." : "Tap the heart beside a timestamp to save that moment.")
                    .foregroundStyle(Ink.quiet)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 17) {
                    ForEach(marks) { mark in
                        let info = model.info(for: mark.point.track)
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                if let info {
                                    session.choose(MomentChoice(track: info, point: mark.point, reason: ""), in: model)
                                } else {
                                    model.playMoment(mark.point)
                                }
                            } label: {
                                Sleeve(browser: model.spotify, track: info, size: 122)
                            }
                            .help("Play \(mark.point.clock) with lead-in").accessibilityLabel(
                                "Play moment at \(mark.point.clock)")
                            HStack {
                                Text(mark.point.clock).monospacedDigit().foregroundStyle(Ink.action)
                                Spacer()
                                Button("Remove moment", systemImage: "xmark.circle") {
                                    session.react(to: mark.point, love: mark.loved)
                                }.labelStyle(.iconOnly).help("Remove this moment").disabled(session.saving)
                            }
                            Text(mark.note.isEmpty ? info?.title ?? "Play on Spotify" : mark.note)
                                .font(.callout.weight(.semibold)).lineLimit(2)
                            if let info { Text(info.artist).font(.caption).lineLimit(1).foregroundStyle(Ink.quiet) }
                        }.frame(width: 122, alignment: .leading)
                    }
                }
            }.id(start)
        }
        .onChange(of: lastPage) { page = min(page, lastPage) }
        .task(id: marks.map(\.id)) {
            var seen = Set<TrackID>()
            let ids = marks.map(\.point.track).filter { seen.insert($0).inserted }
            do { try await session.resolve(ids, in: model) } catch {
                if !Task.isCancelled { session.issue = error.localizedDescription }
            }
        }
    }
}

private struct MomentRow: View {
    let model: Workspace
    let choice: MomentChoice
    let color: Ink.SoundColor
    let action: () -> Void
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Sleeve(browser: model.spotify, track: choice.track, size: 69)
                    .shadow(color: Ink.shadow.opacity(0.5), radius: 4, y: 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        if let point = choice.point { Text(point.clock).monospacedDigit() }
                        Text(choice.reason)
                    }.font(Ink.mapLabel).foregroundStyle(color.text)
                    Text(choice.track.title).font(.headline)
                    Text(choice.track.artist).font(Ink.mapDetail).foregroundStyle(Ink.quiet)
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "play.fill").foregroundStyle(hover ? Ink.onAction : color.text)
                    .frame(width: 33, height: 33).background(hover ? color.text : color.wash.opacity(0.6), in: Circle())
            }
            .padding(7).background(
                hover ? color.wash.opacity(0.65) : Ink.glaze.opacity(0.5), in: RoundedRectangle(cornerRadius: 12)
            )
            .contentShape(Rectangle())
        }
        .help(choice.point == nil ? "Play this track from the beginning" : "Hear the lead-in to this moment")
        .onHover { hover = $0 }.animation(reduceMotion ? nil : Ink.pathMotion, value: hover)
    }
}

private struct MomentTimeline: View {
    let point: MomentPoint
    let duration: Int
    let profile: MomentProfile?
    let marks: [MomentMark]
    let select: (Int) -> Void
    @State private var preview: Int?

    var body: some View {
        let ms = preview ?? point.milliseconds
        VStack(spacing: 0) {
            Canvas { context, size in
                let w = size.width
                let mid = size.height / 2
                func x(_ i: Int) -> CGFloat { w * min(1, CGFloat(i) / CGFloat(duration)) }
                if let profile {
                    for i in 0..<Int(w / 3) {
                        let position = CGFloat(i) * 3
                        let beat = profile.beat(Double(position / w) * Double(duration) / 1000)
                        let height = 3 + (mid - 4) * profile.level(beat)
                        let bar = CGRect(x: position, y: mid - height, width: 2, height: height * 2)
                        context.fill(
                            Path(roundedRect: bar, cornerRadius: 1),
                            with: .color(
                                position <= x(ms) ? Ink.action : Ink.quiet.opacity(0.45)))
                    }
                } else {
                    context.fill(
                        Path(CGRect(x: 0, y: mid - 2, width: w, height: 4)), with: .color(Ink.type.opacity(0.14)))
                    context.fill(Path(CGRect(x: 0, y: mid - 2, width: x(ms), height: 4)), with: .color(Ink.action))
                }
                for mark in marks {
                    let position = x(mark.point.milliseconds)
                    let icon = Image(systemName: mark.loved ? "heart.fill" : "minus.circle.fill")
                    context.draw(icon, at: CGPoint(x: min(w - 8, max(8, position)), y: 8))
                }
                context.fill(
                    Path(ellipseIn: CGRect(x: min(w - 14, max(0, x(ms) - 7)), y: mid - 7, width: 14, height: 14)),
                    with: .color(Ink.action))
            }
            .frame(height: 49).contentShape(Rectangle())
            .overlay {
                GeometryReader { geo in
                    Color.clear.contentShape(Rectangle()).gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged {
                                preview = Int(
                                    min(1, max(0, $0.location.x / max(1, geo.size.width))) * CGFloat(duration - 1))
                            }
                            .onEnded { _ in
                                if let preview {
                                    select(
                                        marks.min(by: {
                                            abs($0.point.milliseconds - preview) < abs($1.point.milliseconds - preview)
                                        })
                                        .flatMap {
                                            abs($0.point.milliseconds - preview) < 2500 ? $0.point.milliseconds : nil
                                        } ?? preview)
                                }
                                preview = nil
                            })
                }
            }
            .accessibilityElement().accessibilityLabel("Choose a moment").accessibilityValue(point.clock)
            .accessibilityAdjustableAction { action in
                select(max(0, min(duration - 1, ms + (action == .increment ? 5000 : -5000))))
            }
            HStack {
                Text(MomentPoint(track: point.track, milliseconds: ms).clock).foregroundStyle(Ink.action)
                Spacer()
                Text(MomentPoint(track: point.track, milliseconds: duration).clock)
            }.font(.caption.monospacedDigit()).foregroundStyle(Ink.quiet)
        }
    }
}
