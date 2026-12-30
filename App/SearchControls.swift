import Domain
import Spotify
import SwiftUI

struct SearchMethodBadge: View {
    let method: SearchIntelligence
    let compact: Bool
    @State private var details = false

    private var explanation: String {
        switch method {
        case .onDevice:
            "Apple Intelligence reads your request on this Mac. Cadence sends only search terms and filters to Spotify. Your library stays out of the model."
        case .disabled:
            "Basic search uses built-in genre and mood rules. Turn on Apple Intelligence in System Settings to interpret more descriptions."
        case .preparing:
            "Apple Intelligence is getting ready. Cadence uses built-in search rules until the model is available."
        case .failed:
            "Apple Intelligence couldn’t complete this search. Cadence used its built-in rules. Reload to try again."
        case .unsupported:
            "Cadence uses built-in search rules. On-device interpretation requires a Mac with Apple Intelligence and macOS 26 or later."
        case .direct:
            "Cadence sends explicit searches directly to Spotify."
        }
    }

    var body: some View {
        let local = method == .onDevice
        Button {
            details.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: local ? "sparkles" : "info.circle")
                if !compact { Text(local ? "On device" : "Basic") }
            }
            .font(.caption.weight(.medium)).fixedSize()
            .foregroundStyle(local ? Ink.action : Ink.quiet)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background((local ? Ink.action : Ink.type).opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(local ? "On-device search with Apple Intelligence" : "Basic search")
        .help(explanation)
        .popover(isPresented: $details) {
            Text(explanation).font(.callout).frame(width: 240, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(14)
        }
    }
}

extension PopularityOrder {
    var title: String {
        switch self {
        case .relevance: "Relevance"
        case .popular: "Most popular"
        case .rare: "Less known"
        }
    }
}

extension TrackPopularity {
    var label: String {
        guard let percentile else { return "\(score)/100" }
        let edge = max(1, Int(ceil(min(percentile, 1 - percentile) * 100)))
        return percentile >= 0.5 ? "Top \(edge)%" : "Bottom \(edge)%"
    }

    var explanation: String {
        let source = "Historical Spotify popularity saved by Embeat · \(score)/100. This is not a stream count."
        guard let genre, let population else { return source }
        return "\(label) among \(population.formatted()) \(genre) tracks matching the length and year filters. Genres come from artist tags. Ties share the middle rank. \(source)"
    }
}

struct PopularityPicker: View {
    let model: Workspace

    var body: some View {
        if model.sound.popularityReady {
            Picker("Sort tracks", selection: Binding(get: { model.popularityOrder }, set: model.orderByPopularity)) {
                ForEach(PopularityOrder.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .help("Historical Spotify popularity from Embeat. Unrated tracks stay at the end in either direction.")
        } else if model.popularityOrder != .relevance {
            Button(model.sound.busy ? "Preparing popularity…" : "Enable popularity…", systemImage: "waveform") {
                model.sheet = .sound
            }.buttonStyle(PressStyle(compact: true)).help("View sound catalog options")
        }
    }
}

struct CommandBar: View {
    let model: Workspace
    private var browser: SpotifyBrowser { model.spotify }
    private var tracks: Bool { model.stage == .library && model.source == .search }
    @State private var showDuration = false
    @State private var showFilters = false
    @State private var narrow = false
    private var homeControls: Bool { model.exploreHome && browser.search.effectiveDuration == .any }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                if model.canTravel, !model.trail.previous.isEmpty || !model.trail.next.isEmpty {
                    ListeningHistory(model: model, compact: narrow || !model.exploring)
                }
                CommandField(model: model)
                if tracks && (!narrow || homeControls) { HStack(spacing: 9) { options }.frame(height: 39) }
            }
            if tracks && narrow && !homeControls { HStack(spacing: 9) { options } }
            if tracks
                && (browser.search.filters != TrackFilters()
                    || (!browser.interpreting && browser.searchResults?.interpretation != nil)
                    || browser.search.asKeywords || model.popularityOrder != .relevance
                    || (model.sound.popularityReady && !browser.results.isEmpty))
            {
                activeFilters
            }
            if tracks, !browser.results.isEmpty, let error = browser.searchIssue {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Ink.quiet).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.paper)
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 780 }, action: { narrow = $0 })
    }

    @ViewBuilder private var options: some View {
        let duration = browser.search.effectiveDuration
        if duration != .any {
            HStack(spacing: 5) {
                Button(duration.label, systemImage: "clock") { showDuration = true }
                    .buttonStyle(PressStyle(selected: duration != .any, compact: true))
                    .fixedSize()
                    .help(duration.hint)
                    .popover(isPresented: $showDuration) { DurationEditor(initial: duration) { apply($0) } }
                Button("Clear Duration", systemImage: "xmark.circle.fill") { apply(.any) }
                    .labelStyle(.iconOnly).foregroundStyle(Ink.quiet).help("Any duration")
            }
        }
        Button("Filters", systemImage: "slider.horizontal.3") { showFilters = true }
            .labelStyle(.iconOnly)
            .buttonStyle(PressStyle(selected: browser.search.filters != TrackFilters(), compact: true))
            .fixedSize()
            .help("Duration, artist, version, album, year or ISRC")
            .popover(isPresented: $showFilters) {
                SearchFilterEditor(draft: browser.search) { input in
                    showFilters = false
                    if input != browser.search { model.searchSpotify(input) }
                }
            }
        if narrow { Spacer(minLength: 0) }
        if let results = browser.searchResults {
            HStack(spacing: 8) {
                if browser.refining || (results.discovery?.soundMatches ?? 0) > 0 {
                    let count = results.discovery?.soundMatches ?? 0
                    Label(browser.refining ? "Refining…" : "\(count) by sound", systemImage: "waveform")
                        .font(.caption.weight(.medium)).foregroundStyle(Ink.quiet).lineLimit(1)
                        .help("Embeat compares tracks on this Mac. Spotify checks availability. Love or Pass to adjust the order.")
                } else if results.localOnly && !browser.loading {
                    Label("On Mac", systemImage: "internaldrive")
                        .font(.caption.weight(.medium)).foregroundStyle(Ink.quiet).lineLimit(1)
                        .help("Results from earlier searches on this Mac. Reload to check Spotify.")
                } else if results.examined > 0 && (duration != .any || browser.loading) {
                    Text("\(results.examined) checked")
                        .font(.caption.monospacedDigit()).foregroundStyle(Ink.quiet)
                        .help("\(results.matches) matches · \(results.skipped) unavailable")
                        .lineLimit(1)
                }
                if browser.loading {
                    Button("Stop", systemImage: "stop.fill", action: browser.pauseSearch)
                        .buttonStyle(PressStyle(compact: true)).fixedSize()
                        .help("Pause the search and keep these results")
                } else if results.canContinue {
                    Button(results.reachedTarget ? "+\(TrackSearchResults.batchSize)" : results.localOnly ? "More" : "Resume") {
                        browser.continueSearch()
                    }
                    .fixedSize().buttonStyle(PressStyle(selected: true, compact: true))
                    .help(
                        results.localOnly ? "Get more tracks, using Spotify once local matches run out."
                            : results.reachedTarget ? "Find another \(TrackSearchResults.batchSize) tracks" : "Continue where you stopped")
                } else if !browser.results.isEmpty {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(Ink.quiet)
                        .accessibilityLabel("End of search results")
                        .help("End of Spotify search results")
                }
                if !browser.loading {
                    Button("Reload Search", systemImage: "arrow.clockwise") { model.searchSpotify(browser.search, forceReload: true) }
                        .labelStyle(.iconOnly).foregroundStyle(Ink.quiet).help("Get fresh results from Spotify")
                }
            }
        }
    }

    private var activeFilters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if !browser.results.isEmpty || model.popularityOrder != .relevance {
                    PopularityPicker(model: model)
                }
                if !browser.interpreting, let state = browser.searchResults,
                    state.interpretation != nil || browser.search.asKeywords
                {
                    Label(
                        state.interpretation ?? "Matching by words",
                        systemImage: state.broadened ? "arrow.triangle.branch" : "music.note"
                    )
                    .font(.callout.weight(.medium)).foregroundStyle(Ink.quiet).lineLimit(1)
                    if state.detectedGenre != nil,
                        browser.search.filters == TrackFilters(), browser.search.duration == .any
                    {
                        Button("New Releases", systemImage: "opticaldisc") {
                            model.showAlbums()
                            browser.albums.showNewReleases(matching: browser.search.text, in: browser)
                        }.buttonStyle(PressStyle(compact: true)).help("Find releases from the last 14 days")
                    }
                    if !browser.search.text.contains("genre:"), !state.activeGenre.isEmpty || browser.search.asKeywords {
                        Button(browser.search.asKeywords ? "Detect genre" : "Search as words") {
                            var input = browser.search
                            input.asKeywords.toggle()
                            model.searchSpotify(input)
                        }.buttonStyle(.link).font(.callout).padding(.horizontal, 5)
                    }
                }
                filterChip("Artist", \.artist)
                filterChip("Title", \.title)
                filterChip("Album", \.album)
                filterChip("Year", \.year)
                filterChip("ISRC", \.isrc)
            }
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func filterChip(_ label: String, _ key: WritableKeyPath<TrackFilters, String>) -> some View {
        let value = browser.search.filters[keyPath: key]
        if !value.isEmpty {
            Button {
                var filters = browser.search.filters
                filters[keyPath: key] = ""
                setFilters(filters)
            } label: {
                HStack(spacing: 5) {
                    Text(label).fontWeight(.regular).foregroundStyle(Ink.quiet)
                    Text(value).lineLimit(1).frame(maxWidth: 155)
                    Image(systemName: "xmark").imageScale(.small)
                }
            }
            .buttonStyle(PressStyle(compact: true))
            .accessibilityLabel("Remove \(label) filter, \(value)")
            .help("Remove \(label.lowercased()) filter • \(value)")
        }
    }

    private func setFilters(_ filters: TrackFilters) {
        var input = browser.search
        guard input.filters != filters else { return }
        input.filters = filters
        model.searchSpotify(input)
    }

    private func apply(_ duration: DurationFilter) {
        showDuration = false
        var request = browser.search
        guard duration != request.effectiveDuration else { return }
        request.setDuration(duration)
        model.searchSpotify(request)
        if request.isEmpty, duration != .any { model.focusSearch += 1 }
    }
}

struct SearchFilterEditor: View {
    @State var draft: TrackSearch
    @State private var showDuration = false
    let apply: (TrackSearch) -> Void
    @Environment(\.dismiss) private var dismiss
    private var year: Int { Calendar(identifier: .gregorian).component(.year, from: Date()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label("Search filters", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Button(draft.effectiveDuration.label, systemImage: "clock") { showDuration = true }
                    .popover(isPresented: $showDuration) {
                        DurationEditor(initial: draft.effectiveDuration) { duration in
                            showDuration = false
                            draft.setDuration(duration)
                        }
                    }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                field("Artist", "Any artist", $draft.filters.artist)
                field("Title", "Track name or version", $draft.filters.title)
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.vertical, .horizontal])
                    HStack(spacing: 5) {
                        ForEach(["Extended", "Remix", "Radio Edit"], id: \.self) { version in
                            shortcut(version, value: version, field: $draft.filters.title)
                        }
                    }
                }
                field("Album", "Any album", $draft.filters.album)
                field("Year", "One year or a range, e.g. 1998–2004", $draft.filters.year)
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.vertical, .horizontal])
                    HStack(spacing: 5) {
                        shortcut("This year", value: String(year), field: $draft.filters.year)
                        ForEach(1...3, id: \.self) { step in
                            let first = (year / 10 - step) * 10
                            shortcut("\(first)s", value: "\(first)-\(first+9)", field: $draft.filters.year)
                        }
                    }
                }
                field("ISRC", "Recording code", $draft.filters.isrc)
            }
            .textFieldStyle(.roundedBorder)
            if let issue = draft.validationIssue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Ink.action).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("Clear filters") {
                    draft.filters = TrackFilters()
                    draft.setDuration(.any)
                    apply(draft)
                }.buttonStyle(.link)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    draft.filters = draft.filters.normalized
                    apply(draft)
                }
                .keyboardShortcut(.defaultAction).disabled(draft.validationIssue != nil)
            }
        }
        .buttonStyle(.bordered)
        .padding(18).frame(width: 390)
        .background(Ink.paper)
    }

    private func field(_ label: String, _ placeholder: String, _ value: Binding<String>) -> some View {
        GridRow {
            Text(label).font(.callout.weight(.medium))
            TextField(placeholder, text: value)
                .frame(minWidth: 290, maxWidth: .infinity)
                .accessibilityLabel(label)
        }
    }

    private func shortcut(_ label: String, value: String, field: Binding<String>) -> some View {
        let selected = field.wrappedValue == value
        return Button(label) { field.wrappedValue = selected ? "" : value }
            .buttonStyle(PressStyle(selected: selected, compact: true))
            .fixedSize()
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension DurationFilter {
    fileprivate static func clock(_ seconds: Int) -> String {
        String(format: "%ld:%02ld", seconds / 60, seconds % 60)
    }

    fileprivate var label: String {
        switch self {
        case .any: "Duration"
        case .around(let seconds): "≈ \(Self.clock(seconds))"
        case .atLeast(let seconds): "\(Self.clock(seconds))+"
        case .between(let start, let end): "\(Self.clock(start))–\(Self.clock(end))"
        }
    }

    fileprivate var hint: String {
        switch self {
        case .any: "Filter by track length"
        case .around(let seconds): "\(Self.clock(max(0, seconds - 30))) to \(Self.clock(seconds + 30)) (±30s)"
        case .atLeast(let seconds): "At least \(Self.clock(seconds))"
        case .between(let start, let end): "From \(Self.clock(start)) to \(Self.clock(end))"
        }
    }
}

struct DurationEditor: View {
    private enum Mode: String, CaseIterable {
        case around = "Around"
        case minimum = "At least"
        case range = "Range"
    }

    @State private var mode: Mode
    @State private var start: String
    @State private var end: String
    @FocusState private var enteringTime: Bool
    private let apply: (DurationFilter) -> Void

    init(initial: DurationFilter, apply: @escaping (DurationFilter) -> Void) {
        self.apply = apply
        let values: (Mode, Int, Int)
        switch initial {
        case .any: values = (.around, 480, 600)
        case .around(let seconds): values = (.around, seconds, seconds + 60)
        case .atLeast(let seconds): values = (.minimum, seconds, seconds + 60)
        case .between(let a, let b): values = (.range, a, b)
        }
        _mode = State(initialValue: values.0)
        _start = State(initialValue: DurationFilter.clock(values.1))
        _end = State(initialValue: DurationFilter.clock(values.2))
    }

    private var value: DurationFilter? {
        guard let seconds = DurationFilter.parse(start) else { return nil }
        switch mode {
        case .around: return .around(seconds: seconds)
        case .minimum: return .atLeast(seconds: seconds)
        case .range:
            guard let last = DurationFilter.parse(end), seconds <= last else { return nil }
            return .between(minSeconds: seconds, maxSeconds: last)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("Track length", systemImage: "clock").font(.headline)
            Picker("Match", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            HStack(spacing: 9) {
                TextField("8:00", text: $start).focused($enteringTime)
                    .accessibilityLabel(mode == .range ? "Minimum length" : "Length")
                if mode == .range {
                    Text("to")
                    TextField("10:00", text: $end).accessibilityLabel("Maximum length")
                }
            }.textFieldStyle(.roundedBorder).monospacedDigit()
            Text(
                value?.hint
                    ?? (mode == .range
                        ? "Enter an increasing range, e.g. 7:30 to 9:00." : "Use minutes or m:ss, e.g. 8 or 8:30.")
            )
            .font(.callout).foregroundStyle(value == nil ? Ink.action : Ink.quiet)
            HStack {
                Button("Any Duration") { apply(.any) }.buttonStyle(.link)
                Spacer()
                Button("Apply") { if let value { apply(value) } }.keyboardShortcut(.defaultAction).disabled(value == nil)
            }
        }
        .buttonStyle(.bordered)
        .padding(17).frame(width: 282)
        .onAppear { enteringTime = true }
    }
}

private struct ListeningHistory: View {
    let model: Workspace
    let compact: Bool
    private var past: [DiscoveryPage] { model.trail.previous }

    var body: some View {
        HStack(spacing: 4) {
            Button("Back", systemImage: "chevron.left") { model.travel(forward: false) }
                .disabled(past.isEmpty)
                .help(past.last.map { "Back to \($0.title) (⌘[)" } ?? "Back")
            Button("Forward", systemImage: "chevron.right") { model.travel(forward: true) }
                .disabled(model.trail.next.isEmpty)
                .help(model.trail.next.last.map { "Forward to \($0.title) (⌘])" } ?? "Forward")
            if !compact {
                ForEach(past.suffix(4)) { page in
                    if let track = page.tracks.first(where: { $0.id == page.focus }) ?? page.tracks.first {
                        if page.id == past.suffix(4).first?.id {
                            Divider().frame(height: 18).padding(.horizontal, 4)
                        } else {
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Ink.quiet.opacity(0.65))
                                .accessibilityHidden(true)
                        }
                        Button {
                            model.travel(forward: false, to: page.id)
                        } label: {
                            Sleeve(browser: model.spotify, track: track, size: 32)
                        }.buttonStyle(.plain).accessibilityLabel("Back to \(track.title)")
                            .help("\(page.title)\n\(track.title) · \(track.artist)")
                    }
                }
                if let last = past.last {
                    Button(last.tracks.first { $0.id == last.focus }?.title ?? last.title) {
                        model.travel(forward: false)
                    }
                    .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(Ink.quiet)
                    .lineLimit(1).frame(maxWidth: 158, alignment: .leading).padding(.leading, 4)
                }
            }
        }
        .frame(height: 39).buttonStyle(.borderless).labelStyle(.iconOnly).font(.body.weight(.medium))
    }
}
