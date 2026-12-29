import Domain
import Foundation

public enum DurationFilter: Equatable, Sendable {
    case any
    case around(seconds: Int)
    case atLeast(seconds: Int)
    case between(minSeconds: Int, maxSeconds: Int)

    public static func parse(_ value: String) -> Int? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
            let first = parts.first, let minutes = Int(first), minutes <= Int.max / 60_000
        else { return nil }
        var seconds = minutes * 60
        if parts.count == 2 {
            guard parts[1].count == 2, let remainder = Int(parts[1]), remainder < 60 else { return nil }
            seconds += remainder
        }
        return (1...Int.max / 1_000).contains(seconds) ? seconds : nil
    }

    var milliseconds: ClosedRange<Int>? {
        let valid = 1...Int.max / 1_000
        switch self {
        case .any: return nil
        case .around(let seconds):
            guard valid.contains(seconds) else { return nil }
            let center = seconds * 1_000
            return max(1, center - 30_000)...(min(Int.max - 30_000, center) + 30_000)
        case .atLeast(let seconds):
            guard valid.contains(seconds) else { return nil }
            return (seconds * 1_000)...Int.max
        case .between(let lower, let upper):
            guard valid.contains(lower), valid.contains(upper), lower <= upper else { return nil }
            return (lower * 1_000)...(upper * 1_000)
        }
    }

    public func matches(_ durationMS: Int?) -> Bool {
        self == .any || durationMS.flatMap { milliseconds?.contains($0) } == true
    }
}

public struct TrackFilters: Equatable, Sendable {
    public var artist = ""
    public var title = ""
    public var album = ""
    public var year = ""
    public var isrc = ""

    public init() {}

    fileprivate static func phrase(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "").cleanedName
    }

    public var normalized: Self {
        var value = self
        value.artist = Self.phrase(artist)
        value.title = Self.phrase(title)
        value.album = Self.phrase(album)
        value.year = year.filter { !$0.isWhitespace }.replacingOccurrences(of: "–", with: "-")
        value.isrc = isrc.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
        return value
    }

    fileprivate var validationIssue: String? {
        if !year.isEmpty {
            let parts = year.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count <= 2,
                parts.allSatisfy({ $0.utf8.count == 4 && $0.utf8.allSatisfy { (48...57).contains($0) } && $0 != "0000" }
                ),
                let first = parts.first, let last = parts.last, first <= last
            else { return "Enter a year or an increasing range, such as 2000–2009." }
        }
        if !isrc.isEmpty, isrc.wholeMatch(of: #/[A-Z]{2}[A-Z0-9]{3}[0-9]{7}/#) == nil {
            return "An ISRC has 12 letters and digits, such as US-ABC-24-12345."
        }
        return nil
    }
}

public struct TrackSearch: Equatable, Sendable {
    public var text: String {
        didSet {
            if text != oldValue {
                interpretation = nil
                popularityIntent = PopularityIntent(text)
                preferredOrder = nil
            }
        }
    }
    public var genre: String {
        didSet { if genre != oldValue { interpretation = nil } }
    }
    public var asKeywords = false
    public var duration: DurationFilter
    public var filters: TrackFilters
    private var interpretation: MusicInterpretation?
    private var popularityIntent: PopularityIntent?
    public var preferredOrder: PopularityOrder?
    public var popularityOrder: PopularityOrder {
        preferredOrder ?? (asKeywords ? nil : popularityIntent?.order) ?? .relevance
    }
    private var lookupText: String { asKeywords ? text : popularityIntent?.music ?? text }

    public init(text: String = "", genre: String = "", duration: DurationFilter = .any, filters: TrackFilters = .init())
    {
        self.text = text
        popularityIntent = PopularityIntent(text)
        self.genre = genre
        self.duration = duration
        self.filters = filters
    }

    private var trailingTime: (phrase: String, seconds: Int)? {
        let text = lookupText
        guard genre.isEmpty, text.count <= 250,
            let time = text.firstMatch(of: #/(?i)\s+([0-9]{1,3}(?::[0-5][0-9])?)\s*min(?:ute)?s?\s*$/#),
            let seconds = DurationFilter.parse(String(time.1))
        else { return nil }
        return (String(text[..<time.range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,")), seconds)
    }

    /// Only a free-form phrase reaches the model. Explicit Spotify syntax, filters and durations bypass it.
    public var modelInput: String? {
        let phrase = (trailingTime?.phrase ?? lookupText).cleanedName
        guard !asKeywords, genre.isEmpty, (2...250).contains(phrase.count),
            !phrase.contains(":"), !phrase.contains("\""), phrase.contains(where: \.isLetter)
        else { return nil }
        return phrase
    }

    public var intelligence: SearchIntelligence? {
        modelInput == nil ? .direct : interpretation?.mode
    }

    public func interpreted(by interpreter: MusicInterpreter) async throws -> Self {
        try Task.checkCancellation()
        var resolved = self
        guard let phrase = modelInput else { return resolved }
        var plan = try await interpreter.interpret(phrase)
        try Task.checkCancellation()
        if let readings = plan.readings {
            if readings.first?.genre.isEmpty == true {
                plan.readings = [MusicQuery(text: lookupText.cleanedName, genre: "")]
            } else {
                let valid = readings.filter { query(for: $0).count <= 250 }
                plan =
                    valid.isEmpty
                    ? MusicInterpretation(mode: .failed) : MusicInterpretation(mode: .onDevice, readings: valid)
            }
        }
        resolved.interpretation = plan
        return resolved
    }

    // Only parse a trailing unit after a recognised genre. A title like "4 Minutes" stays intact.
    private var inlineTime: (phrase: String, seconds: Int)? {
        guard let time = trailingTime else { return nil }
        let choices = interpretation?.readings ?? MusicQuery.readings(of: time.phrase)
        return choices.contains { !$0.genre.isEmpty } ? time : nil
    }

    public var effectiveDuration: DurationFilter {
        inlineTime.map { .around(seconds: $0.seconds) } ?? duration
    }

    public mutating func setDuration(_ value: DurationFilter) {
        if let inlineTime {
            let order = popularityOrder
            text = inlineTime.phrase
            preferredOrder = order == .relevance ? nil : order
        }
        duration = value
    }

    var readings: [MusicQuery] {
        if !genre.isEmpty || asKeywords {
            return [
                MusicQuery(
                    text: (inlineTime?.phrase ?? lookupText).trimmingCharacters(in: .whitespacesAndNewlines),
                    genre: TrackFilters.phrase(genre))
            ]
        }
        return interpretation?.readings ?? MusicQuery.readings(of: inlineTime?.phrase ?? lookupText)
    }

    public var isEmpty: Bool { query.isEmpty }

    /// Keep exact lookups, fielded queries and release browsing on Spotify's own search path.
    public var canExplore: Bool {
        let f = filters.normalized
        return modelInput != nil && f.artist.isEmpty && f.title.isEmpty && f.album.isEmpty && f.isrc.isEmpty
            && (intelligence == nil && SearchIntelligence.current == .onDevice || readings.contains { !$0.genre.isEmpty })
    }
    public var query: String { query(for: readings[0]) }

    func query(for reading: MusicQuery) -> String {
        let f = filters.normalized
        var parts = [reading.text]
        for (key, value) in [
            ("genre", reading.genre), ("artist", f.artist), ("track", f.title), ("album", f.album),
        ]
        where !value.isEmpty {
            parts.append("\(key):\"\(value)\"")
        }
        if !f.year.isEmpty { parts.append("year:\(f.year)") }
        if !f.isrc.isEmpty { parts.append("isrc:\(f.isrc)") }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    public var validationIssue: String? {
        if let issue = filters.normalized.validationIssue { return issue }
        return query.count > 250 ? "Shorten your search. Spotify accepts up to 250 characters including filters." : nil
    }
}

/// One active query, bounded by Spotify's catalog window. Keep a partially used page so
/// “More” never skips a match or has to download that page a second time.
public struct TrackSearchResults: Sendable {
    public static let batchSize = 20
    public let request: TrackSearch
    public var localOnly: Bool { reusedPage && !usedNetwork }
    fileprivate var usedNetwork = false
    fileprivate var localBefore: Int64?
    public fileprivate(set) var reusedPage = false
    fileprivate var forceReload = false
    fileprivate let duration: DurationFilter
    public private(set) var items: [TrackInfo] = []
    public fileprivate(set) var examined = 0
    public private(set) var skipped = 0
    public private(set) var nextOffset: Int?
    public private(set) var matches = 0
    public private(set) var target = batchSize
    public private(set) var releases: [SpotifyAlbum] = []
    public private(set) var discovery: DiscoveryBatch?
    private var highlights: [String: TrackInfo] = [:]
    private var releaseDays: Set<String>?
    private var readings: [MusicQuery]
    private var reading = 0
    fileprivate let hidden: Set<TrackID>
    fileprivate var index: [TrackID: Int] = [:]
    fileprivate var remaining: [SearchHit] = []

    public init(_ request: TrackSearch, offset: Int = 0, hidden: Set<TrackID> = [], forceReload: Bool = false) {
        self.forceReload = forceReload
        self.request = request
        self.duration = request.effectiveDuration
        self.nextOffset = offset
        self.hidden = hidden
        self.readings = request.readings
    }

    public func interpreted(by interpreter: MusicInterpreter) async throws -> Self {
        guard examined == 0, nextOffset == 0, !groupedByRelease, !broadened else { return self }
        return try await Self(request.interpreted(by: interpreter), hidden: hidden, forceReload: forceReload)
    }

    /// Spotify's tag:new is album-only and genre is track-only. Freeze the local calendar
    /// window for this search so pagination still agrees across midnight and New Year.
    public init?(newReleases text: String, now: Date = Date(), timeZone: TimeZone = .current) {
        self.init(newReleases: TrackSearch(text: text), now: now, timeZone: timeZone)
    }

    public init?(newReleases input: TrackSearch, now: Date = Date(), timeZone: TimeZone = .current) {
        var request = input
        guard request.readings.contains(where: { !$0.genre.isEmpty }) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let format = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
        let dates = (0..<14).compactMap { calendar.date(byAdding: .day, value: -$0, to: now)?.formatted(format) }
        guard let first = dates.last?.prefix(4), let last = dates.first?.prefix(4) else { return nil }
        request.filters.year = first == last ? String(last) : "\(first)-\(last)"
        self.init(request)
        readings.removeAll { $0.genre.isEmpty }
        releaseDays = Set(dates)
    }

    public var activeGenre: String { readings[reading].genre }
    public var detectedGenre: String? { readings.first { !$0.genre.isEmpty }?.genre }
    public var broaderGenre: String? {
        readings.first(where: { !$0.genre.isEmpty && !$0.text.isEmpty })?.genre
    }
    public var broadened: Bool { reading > 0 }
    public var interpretation: String? {
        let choice = readings[reading]
        if broadened {
            return choice.genre.isEmpty ? "Matching by words · \(choice.label)" : "Related · \(choice.label)"
        }
        guard !choice.genre.isEmpty else { return nil }
        return choice.text.isEmpty ? "Genre · \(choice.genre)" : "\(choice.genre) · \(choice.text)"
    }
    fileprivate var query: String { request.query(for: readings[reading]) }
    fileprivate var groupedByRelease: Bool { releaseDays != nil }
    public func highlight(for album: SpotifyAlbum) -> TrackInfo? { highlights[album.id] }
    public var canContinue: Bool { nextOffset != nil || localBefore != nil || !remaining.isEmpty }
    public var reachedTarget: Bool { matches >= target }
    public func info(_ id: TrackID) -> TrackInfo? { index[id].map { items[$0] } }

    public var discoverySearch: DiscoverySearch? {
        guard !groupedByRelease, discovery == nil, nextOffset == 0, !broadened, examined == 0 else { return nil }
        return DiscoverySearch(request: request, hidden: hidden, refresh: forceReload)
    }

    public mutating func receive(_ batch: DiscoveryBatch) {
        guard !groupedByRelease, batch.tracks.count >= (discovery?.tracks.count ?? 0) else { return }
        let new = batch.tracks.dropFirst(discovery?.tracks.count ?? 0)
        discovery = batch
        nextOffset = batch.nextOffset
        examined = batch.examined
        skipped = batch.skipped
        usedNetwork = true
        append((new + batch.remaining).map { SearchHit(track: $0, release: nil) })
    }

    fileprivate mutating func begin() {
        if reachedTarget { target += Self.batchSize }
        let carry = remaining
        remaining = []
        append(carry)
    }

    fileprivate mutating func consume(_ page: SpotifyPage<SearchHit>) {
        nextOffset = page.items.isEmpty && page.skipped == 0 ? nil : page.nextOffset
        examined += page.items.count + page.skipped
        skipped += page.skipped
        append(page.items)
        // Only broaden an empty Spotify response, never silently drop an explicit filter
        // or mix unrelated results into a duration-filtered list.
        if examined == 0, nextOffset == nil, reading + 1 < readings.count {
            reading += 1
            nextOffset = 0
        }
    }

    fileprivate mutating func append(_ hits: [SearchHit]) {
        for hit in hits {
            let track = hit.track
            guard index[track.id] == nil, duration.matches(track.durationMS) else { continue }
            if let releaseDays {
                guard let album = hit.release, let date = album.releaseDate, releaseDays.contains(date),
                    highlights[album.id] == nil
                else { continue }
            }
            if reachedTarget {
                remaining.append(hit)
            } else {
                if let album = hit.release {
                    releases.append(album)
                    highlights[album.id] = track
                }
                index[track.id] = items.count
                items.append(track)
                // Passed and snoozed tracks remain accessible in All without filling the Explore shelf.
                if !hidden.contains(track.id) { matches += 1 }
            }
        }
    }
}

extension SpotifyClient {
    /// Try the original Spotify order first, then matching tracks from other searches.
    /// Local cursors never advance the Spotify offset. Only an explicit More can extend a partial local batch.
    public func localSearch(_ initial: TrackSearchResults) throws -> TrackSearchResults? {
        try Task.checkCancellation()
        guard initial.canContinue, !initial.groupedByRelease, !initial.forceReload,
            initial.request.validationIssue == nil, !initial.request.isEmpty, !initial.usedNetwork
        else { return nil }
        var results = initial
        results.begin()
        while !results.reachedTarget, let position = results.nextOffset,
            let page = try cachedPage(results.query, offset: position)
        {
            results.consume(page.hits)
            results.reusedPage = true
        }
        if !results.reachedTarget || (results.nextOffset == nil && results.remaining.isEmpty) {
            let batch = try localBatch(
                results.query, duration: results.duration, before: results.localBefore ?? .max,
                count: max(1, results.target - results.matches),
                excluding: Set(results.index.keys).union(results.hidden))
            results.localBefore = batch.before
            if !batch.items.isEmpty {
                results.append(batch.items.map { SearchHit(track: $0, release: nil) })
                results.examined += batch.items.count
                results.reusedPage = true
            }
        }
        guard results.reusedPage, results.matches > initial.matches || !results.canContinue else { return nil }
        return results
    }

    public func searchTracks(
        _ initial: TrackSearchResults,
        progress: @Sendable (TrackSearchResults) async -> Void = { _ in }
    ) async throws -> TrackSearchResults {
        try Task.checkCancellation()
        guard initial.canContinue else { return initial }
        let request = initial.request
        guard request.validationIssue == nil, !request.isEmpty else { throw SpotifyError.invalidRequest }
        if let cached = try localSearch(initial) { return cached }
        var results = initial
        results.begin()
        if results.items.count != initial.items.count { await progress(results) }
        while let position = results.nextOffset, !results.reachedTarget {
            try Task.checkCancellation()
            let page: SpotifyPage<SearchHit>
            if !results.groupedByRelease, !results.forceReload,
                let cached = try cachedPage(results.query, offset: position)
            {
                if results.discovery != nil {
                    let live = try await confirm(cached.items)
                    page = cached.verified(live).hits
                } else {
                    page = cached.hits
                }
                results.reusedPage = true
            } else {
                page = try await searchHits(
                    results.query, offset: position, includeRelease: results.groupedByRelease,
                    replaceSearch: results.forceReload && position == 0)
                results.usedNetwork = true
                results.reusedPage = false
            }
            try Task.checkCancellation()
            results.consume(page)
            if !results.reachedTarget && results.canContinue { await progress(results) }
        }
        try Task.checkCancellation()
        return results
    }
}
