import Domain
import Spotify
import SwiftUI

/// The playing record and the four covers are part of the same control surface.
/// A branch plays its specific lead track. No command or generated text is executed.
struct MusicMap: View {
    let model: Workspace
    let song: Song
    let track: TrackInfo
    let reason: String?
    let size: CGSize
    let inset: CGFloat
    let play: () -> Void
    let explore: (Exploration) -> Void
    let playFromHere: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover: Int?
    @State private var request = 0

    private var width: CGFloat { size.width - 2 * inset }
    private var stacked: Bool { width < 600 }
    private var compact: Bool { width < 825 }
    private var cover: CGFloat {
        if width < 378 { return min(180, width * 0.62) }
        if stacked { return min(126, width * 0.3) }
        return min(315, width * 0.307, max(178, size.height * 0.412))
    }
    private var rowHeight: CGFloat {
        if stacked { return 75 }
        return max(83, min(121, size.height * 0.175, width * 0.133))
    }
    private var deck: ListeningDeck? {
        guard let value = model.trail.deck, value.anchor == track.id else { return nil }
        return value
    }
    private var player: Player { model.player }
    private var current: Bool { player.state.track?.id == track.id }
    private var playing: Bool { current && player.state.isPlaying }
    private var playLabel: String { playing ? "Pause" : current ? "Resume" : "Play" }
    private var color: Ink.SoundColor {
        Ink.sounds[model.exploring ? model.trail.current.colorIndex ?? 1 : 1]
    }
    private var heading: String {
        if model.demo { return "Follow a mood" }
        if let label = deck?.soundLabel { return label.isEmpty ? "By sound" : "By sound · " + label }
        if let artist = track.primaryArtist { return "From \(artist)" }
        return "Where to next?"
    }
    private var status: String {
        if current { return playing ? "Now playing" : "Paused" }
        if model.exploring, model.trail.current.colorIndex != nil { return model.trail.current.title }
        if song.entry.reaction == .love { return "From your Loves" }
        if song.entry.reaction == .later { return "Listen later" }
        if model.exploreHome, track.sourceAddedAt != nil { return "From saved tracks" }
        return "Starting track"
    }

    var body: some View {
        let choices = deck?.visible(in: model) ?? []
        let pending = deck?.loading != false
        let count = pending ? 4 : choices.count
        let split = width * 0.485
        let layout =
            stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 22))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 0))
        layout {
            record(width: stacked ? width : split * 0.94)
                .frame(width: stacked ? width : split, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(heading).font(.headline).foregroundStyle(Ink.quiet).lineLimit(1)
                        .help("Click a suggestion to play it and explore from there.")
                    Spacer(minLength: 0)
                    if pending {
                        ProgressView().controlSize(.small).accessibilityLabel("Finding directions")
                    } else {
                        Button("New paths", systemImage: "shuffle") { request += 1 }
                            .buttonStyle(.plain).font(.callout.weight(.semibold)).foregroundStyle(Ink.action)
                            .help("Find other directions from this track")
                    }
                }
                .frame(height: 28)
                VStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { index in
                        if choices.indices.contains(index), let lead = choices[index].tracks.first {
                            let mix = choices[index]
                            let accent = Ink.sounds[index]
                            PathButton(
                                model: model, track: lead, mix: mix, color: accent,
                                height: rowHeight, compact: compact, hover: hover == index,
                                action: { model.follow(mix, colorIndex: index, from: track) }
                            )
                            .onHover { active in
                                if active { hover = index } else if hover == index { hover = nil }
                            }
                            .transition(.opacity)
                        } else {
                            PathPlaceholder(height: rowHeight)
                        }
                    }
                }
                .background(alignment: .leading) {
                    if !stacked && count > 0 {
                        SoundLines(count: count, hover: hover)
                            .frame(width: split * 0.65, height: rowHeight * CGFloat(count))
                            .offset(x: -split * 0.62)
                    }
                }
                if !pending,
                    let issue = deck?.issue ?? (choices.isEmpty ? "Try another track or shuffle for more ideas." : nil)
                {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(issue).fixedSize(horizontal: false, vertical: true).foregroundStyle(Ink.quiet)
                        if model.exploring, model.trail.current.duration != .any {
                            Button("Any duration") { model.liftDuration(from: track) }.buttonStyle(
                                PressStyle(compact: true))
                        }
                    }.padding(.vertical, Ink.mapSpacing)
                }
            }
            .frame(width: stacked ? width : width - split, alignment: .leading)
        }
        .frame(width: width)
        .padding(.horizontal, inset)
        .padding(.top, stacked ? 12 : 18)
        .padding(.bottom, stacked ? 22 : 32)
        .background {
            RadialGradient(
                colors: [color.wash.opacity(0.9), color.wash.opacity(0.32), Ink.paper.opacity(0)],
                center: .init(x: 0.16, y: stacked ? 0.10 : 0.33), startRadius: 0, endRadius: cover * 1.7
            ).padding(.bottom, -18)
        }
        .animation(reduceMotion ? nil : Ink.pathMotion, value: hover)
        .onChange(of: "\(track.id.rawValue)-\(request)-\(model.sound.ready)", initial: true) {
            guard let page = model.listeningPage(focus: track) else { return }
            if request == 0, let deck, !deck.mixes.isEmpty, !model.sound.ready || deck.checkedSound { return }
            let active = deck ?? ListeningDeck(anchor: track.id)
            model.trail.deck = active
            active.start(for: track, page: page, in: model, shuffle: request > 0)
        }
    }

    private func record(width: CGFloat) -> some View {
        let offset = cover * (stacked ? 0.15 : 0.26)
        let layout =
            stacked && width >= 378
            ? AnyLayout(HStackLayout(alignment: .center, spacing: Ink.mapSpacing))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 17))
        return layout {
            Button(action: play) {
                ZStack(alignment: .leading) {
                    Vinyl().frame(width: cover * 0.97, height: cover * 0.97)
                        .offset(x: offset + cover * 0.03).shadow(color: Ink.shadow, radius: 9, y: 7)
                    Sleeve(browser: model.spotify, track: track, size: cover)
                        .shadow(color: Ink.shadow, radius: 13, y: 9)
                        .shadow(color: Ink.shadow, radius: 2, x: 2, y: 1)
                }.frame(width: cover + offset, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(playLabel) \(song.title) by \(track.artist)")
                .help("\(playLabel) \(song.title)")
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: playing ? "waveform" : "opticaldisc")
                    Text(status.uppercased()).tracking(1.1).lineLimit(1).help(status)
                    if track.explicit == true { Image(systemName: "e.square.fill").accessibilityLabel("Explicit") }
                }.font(Ink.mapLabel).foregroundStyle(color.text)
                Text(song.title).font(.system(size: stacked ? 23 : compact ? 30 : 37, weight: .bold))
                    .tracking(-0.8).lineLimit(2).minimumScaleFactor(0.78).help(song.title)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 7) {
                    if model.spotify.connected,
                        let artist = track.primaryArtist ?? (!track.artist.isEmpty ? track.artist : nil)
                    {
                        Button(track.artist) { explore(.artist(artist, excluding: track.id)) }
                            .buttonStyle(.plain).lineLimit(1).help("More by \(artist)")
                    } else {
                        Text(track.artist).lineLimit(1)
                    }
                    if let duration = track.durationText {
                        Text("·  " + duration).monospacedDigit().fixedSize()
                    }
                }.font(.system(size: compact ? 14 : 16, weight: .medium)).foregroundStyle(Ink.quiet)
                if reason != nil || model.popularityOrder != .relevance {
                    HStack(spacing: 8) {
                        if model.popularityOrder != .relevance {
                            if let rating = song.popularity {
                                Text(rating.label + (rating.genre.map { " in \($0)" } ?? " · Embeat"))
                                    .fontWeight(.semibold).foregroundStyle(color.text)
                                    .help(rating.explanation).accessibilityLabel(rating.explanation)
                                    .layoutPriority(1)
                            } else {
                                Text("Unrated").help("No verified match in the historical Embeat catalog.")
                            }
                        }
                        if let reason { Text(reason).help(reason) }
                    }
                    .font(.callout).foregroundStyle(Ink.quiet).lineLimit(1)
                }
                ViewThatFits(in: .horizontal) {
                    controls(compactPlay: false)
                    controls(compactPlay: true)
                }.padding(.top, stacked ? 3 : 9)
                if model.spotify.connected { SpotifyCredit(track: track.id).padding(.top, 2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .zIndex(1)
    }

    private func controls(compactPlay: Bool) -> some View {
        HStack(spacing: 8) {
            Button(action: play) {
                if player.chosenTrack == track.id {
                    ProgressView().controlSize(.small)
                } else {
                    Label(playLabel, systemImage: playing ? "pause.fill" : "play.fill")
                }
            }.labelStyle(AdaptiveLabelStyle(compact: compactPlay))
                .buttonStyle(PressStyle(prominent: true)).disabled(player.busy).help(playLabel)
            ReactionButtons(model: model, entry: song.entry, compact: true)
            Menu {
                if let playFromHere {
                    Button("Play from Here", systemImage: "play.square.stack", action: playFromHere).disabled(
                        player.busy)
                }
                TrackOptions(model: model, song: song, explore: explore)
            } label: {
                Image(systemName: "ellipsis.circle").font(.title2)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Track actions").help("Blend, queue, versions, tags and more")
        }.fixedSize()
    }
}

private struct PathButton: View {
    let model: Workspace
    let track: TrackInfo
    let mix: DirectionMix
    let color: Ink.SoundColor
    let height: CGFloat
    let compact: Bool
    let hover: Bool
    let action: () -> Void

    private var size: CGFloat { height - 16 }
    private var connection: String {
        if model.demo { return mix.title }
        if mix.source == .sound {
            return [mix.title, mix.leadMeasurement].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if mix.source == .catalog { return mix.title }
        return mix.detail + " · " + mix.title
    }

    private var explanation: String {
        switch mix.source {
        case .catalog: return mix.title + " · " + mix.detail
        case .sound: return "Matched on this Mac using Embeat sound profiles. " + connection
        case .suggestedSong: return "Apple Intelligence suggested this track. Found on Spotify."
        case .suggestedArtist: return "Apple Intelligence suggested the artist. Spotify Search found this track."
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 12 : 18) {
                Sleeve(browser: model.spotify, track: track, size: size)
                    .shadow(color: Ink.shadow.opacity(hover ? 0.85 : 0.5), radius: hover ? 7 : 4, y: 3)
                VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                    HStack(spacing: 4) {
                        if mix.source == .sound { Image(systemName: "waveform") }
                        else if mix.source != .catalog { Image(systemName: "sparkles") }
                        ViewThatFits(in: .horizontal) {
                            Text(connection.uppercased()).tracking(0.9).fixedSize()
                            Text(mix.title.uppercased()).tracking(0.7)
                        }
                    }.font(Ink.mapLabel).foregroundStyle(color.text)
                    Text(track.title).font(Ink.moodFont(small: compact)).tracking(-0.5)
                        .foregroundStyle(hover ? color.text : Ink.type).minimumScaleFactor(0.8)
                    HStack(spacing: 5) {
                        Text(track.artist)
                        if let duration = track.durationText {
                            Text("·").accessibilityHidden(true)
                            Text(duration).monospacedDigit().fixedSize()
                        }
                    }.font(Ink.mapDetail).foregroundStyle(Ink.quiet)
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "play.fill").font(.system(size: compact ? 12 : 14, weight: .semibold))
                    .foregroundStyle(hover ? Ink.onAction : color.text)
                    .frame(width: compact ? 32 : 38, height: compact ? 32 : 38)
                    .background(hover ? color.text : color.wash.opacity(0.5), in: Circle())
                    .padding(.trailing, 9)
            }
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            .background(hover ? color.wash.opacity(0.24) : .clear, in: .rect(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Play \(track.title) by \(track.artist)\n\(explanation)")
        .accessibilityLabel("Play \(track.title) by \(track.artist). \(connection). \(explanation)")
        .contextMenu {
            ForEach(Reaction.allCases, id: \.self) { reaction in
                Button(reaction.verb, systemImage: reaction.icon) {
                    model.spotify.cache([track])
                    model.react(reaction, to: model.song(for: track).entry)
                }
                .disabled(!model.editable)
            }
            if model.spotify.connected {
                Divider()
                Link("Open in Spotify ↗", destination: track.id.url)
            }
        }
    }
}

// Fanned grooves trace each playable choice back to the record, even with motion turned off.
private struct SoundLines: View {
    let count: Int
    let hover: Int?
    var body: some View {
        Canvas { context, size in
            let start = size.height * 0.31
            for branch in 0..<count {
                let y = size.height * (CGFloat(branch) + 0.5) / CGFloat(count)
                let color = Ink.sounds[branch].line
                let active = hover == branch
                var curves = Path()
                for line in -7...7 {
                    let spread = CGFloat(line)
                    curves.move(to: CGPoint(x: 0, y: start + spread * 3))
                    curves.addCurve(
                        to: CGPoint(x: size.width, y: y + spread * 1.4),
                        control1: CGPoint(x: size.width * (branch == count - 1 ? 0.94 : 0.68), y: start + spread * 4),
                        control2: CGPoint(x: size.width * (branch == count - 1 ? 0.80 : 0.62), y: y - spread * 3.5))
                }
                context.stroke(
                    curves, with: .color(color.opacity(active ? 0.88 : hover == nil ? 0.55 : 0.22)),
                    lineWidth: active ? 1.05 : 0.78)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct PathPlaceholder: View {
    let height: CGFloat
    var body: some View {
        HStack(spacing: Ink.mapSpacing) {
            RoundedRectangle(cornerRadius: 8).frame(width: height - 16, height: height - 16)
            VStack(alignment: .leading, spacing: 9) {
                Capsule().frame(width: 77, height: 9)
                Capsule().frame(maxWidth: 185, maxHeight: 15)
                Capsule().frame(maxWidth: 230, maxHeight: 10)
            }
            Spacer()
        }.frame(height: height).foregroundStyle(Ink.quiet.opacity(0.09)).accessibilityHidden(true)
    }
}

struct MapLoading: View {
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        let side = min(width * 0.3, height * 0.42)
        HStack {
            if width > 640 {
                RoundedRectangle(cornerRadius: 10).fill(Ink.quiet.opacity(0.09))
                    .frame(width: side, height: side)
                Spacer(minLength: width * 0.15)
            }
            VStack {
                ForEach(0..<4) { _ in PathPlaceholder(height: min(118, max(82, height * 0.17))) }
            }
        }.padding(32).frame(maxWidth: .infinity).accessibilityLabel("Loading your music")
    }
}
