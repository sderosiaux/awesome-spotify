import Domain
import Foundation
import Testing
import os

@testable import Spotify

private func searchRow(_ number: Int, _ milliseconds: Int?) -> String {
    let id = String(format: "s%021d", number)
    let duration = milliseconds.map(String.init) ?? "null"
    return """
        {"type":"track","id":"\(id)","name":"Song \(number)","duration_ms":\(duration)}
        """
}

private func searchPage(_ offset: Int, rows: [String], more: Bool = true) -> SpotifyResponse {
    let next = more ? #""https://example.invalid/next""# : "null"
    return response(
        """
        {"tracks":{"items":[\(rows.joined(separator: ","))],"offset":\(offset),"limit":10,"next":\(next)}}
        """)
}

private func searchFixture(_ reply: @Sendable @escaping (Int, String) throws -> SpotifyResponse) -> ScriptedHTTP {
    ScriptedHTTP { request in
        if request.testPath == "/api/token" { return testToken }
        guard request.testPath == "/v1/search", request.httpMethod == "GET",
            let url = request.url, let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let offset = fields.first(where: { $0.name == "offset" })?.value.flatMap(Int.init),
            let query = fields.first(where: { $0.name == "q" })?.value
        else { throw SpotifyError.invalidRequest }
        return try reply(offset, query)
    }
}

struct TrackSearchTests {
    @Test func durationInputAcceptsMinutesOrClockTimesAndRejectsOverflow() {
        #expect(DurationFilter.parse(" 8 ") == 480)
        #expect(DurationFilter.parse("08:01") == 481)
        #expect(DurationFilter.parse("0:31") == 31)
        for input in ["", "0", "0:00", ":01", "1:2", "8:60", "2:15:00", "+8", "-8", "8m", "8.5", String(Int.max)] {
            #expect(DurationFilter.parse(input) == nil)
        }
    }

    @Test func exactMillisecondBoundariesAndUnknownDurations() {
        let around = DurationFilter.around(seconds: 480)
        #expect(around.matches(450_000) && around.matches(510_000))
        #expect(!around.matches(449_999) && !around.matches(510_001))
        let minimum = DurationFilter.atLeast(seconds: 480)
        #expect(minimum.matches(480_000) && !minimum.matches(479_999))
        let range = DurationFilter.between(minSeconds: 420, maxSeconds: 480)
        #expect(range.matches(420_000) && range.matches(480_000))
        #expect(!range.matches(419_999) && !range.matches(480_001))
        #expect(!range.matches(nil) && !minimum.matches(nil) && !around.matches(nil))
        #expect(DurationFilter.any.matches(nil))
        #expect(!DurationFilter.around(seconds: .max).matches(480_000))
        #expect(!DurationFilter.between(minSeconds: 540, maxSeconds: 480).matches(500_000))
    }

    @Test func structuredFiltersCombineWithFreeTextAndCanBeUsedAlone() async throws {
        var filters = TrackFilters()
        filters.artist = #" "A & B" "#
        filters.album = "  Moving   Water "
        filters.year = "2000 – 2009"
        filters.title = "Extended"
        filters.isrc = "us-abc-24-12345"
        let request = TrackSearch(text: "  waves  ", genre: #" "uplifting   trance" "#, filters: filters)
        let expected =
            #"waves genre:"uplifting trance" artist:"A & B" track:"Extended" album:"Moving Water" year:2000-2009 isrc:USABC2412345"#
        #expect(request.validationIssue == nil)
        #expect(!TrackSearch(filters: filters).isEmpty)
        #expect(TrackSearch(text: "   ", genre: "\"\"").isEmpty)
        #expect(TrackSearch(text: #"  artist:"A & B"  "#, genre: "trance").query == #"artist:"A & B" genre:"trance""#)
        let http = searchFixture { offset, query in
            #expect(query == expected)
            return searchPage(offset, rows: (offset..<(offset + 10)).map { searchRow($0, nil) })
        }
        let client = http.client()
        _ = try await client.restore()
        let page = try await client.searchTracks(.init(request))
        #expect(page.items.count == 20 && page.nextOffset == 20 && page.examined == 20)
        #expect(await http.requests.count == 3)
    }

    @Test func invalidFiltersAreRejectedBeforeCallingSpotify() async throws {
        let http = searchFixture { _, _ in throw SpotifyError.invalidRequest }
        let client = http.client()
        _ = try await client.restore()
        var filters = TrackFilters()
        for input in ["1999", "1990-1999", "2020–2024"] {
            filters.year = input
            #expect(TrackSearch(filters: filters).validationIssue == nil)
        }
        for input in ["20", "2000-", "-2008", "0000", "2001-1998", "1234-5678-9999", "2020 artist:x"] {
            filters.year = input
            let request = TrackSearch(filters: filters)
            #expect(request.validationIssue != nil)
            await #expect(throws: SpotifyError.invalidRequest) { try await client.searchTracks(.init(request)) }
        }
        filters.year = ""
        filters.isrc = "ABC"
        #expect(TrackSearch(filters: filters).validationIssue != nil)
        #expect(TrackSearch(text: String(repeating: "s", count: 250), genre: "trance").validationIssue != nil)
        #expect(await http.requests.isEmpty)
    }

    @Test func scansPastFiftyAndCarriesOverflowAcrossBatchesWithoutRepeatingRequests() async throws {
        let http = searchFixture { offset, query in
            #expect(query == #"genre:"trance""#)
            let rows = (offset..<(offset + 10)).map { n in
                if n == 51 { return "null" }
                if n == 55 { return searchRow(52, 480_000) }
                return searchRow(n, n < 50 ? 240_000 : 480_000)
            }
            return searchPage(offset, rows: rows, more: offset < 90)
        }
        let client = http.client()
        _ = try await client.restore()
        let progress = SearchProgress()
        let request = TrackSearch(genre: "trance", duration: .around(seconds: 480))
        let first = try await client.searchTracks(.init(request)) { await progress.append($0) }
        #expect(first.matches == 20 && first.examined == 80 && first.skipped == 1)
        #expect(first.nextOffset == 80 && first.canContinue)
        #expect(first.items.first?.title == "Song 50" && first.items.last?.title == "Song 71")
        #expect(await progress.pages.map(\.matches) == [0, 0, 0, 0, 0, 8, 18])
        let second = try await client.searchTracks(first)
        #expect(second.matches == 40 && second.items.last?.title == "Song 91")
        #expect(second.nextOffset == nil && second.canContinue)
        let rest = try await client.searchTracks(second)
        let expected = (50..<100).filter { $0 != 51 && $0 != 55 }.map { "Song \($0)" }
        #expect(rest.items.map(\.title) == expected)
        #expect(rest.examined == 100 && !rest.canContinue)
        #expect(await http.requests.count == 11)
    }

    @Test func hiddenTracksStayAvailableWithoutCountingTowardTwenty() async throws {
        let http = searchFixture { offset, _ in
            searchPage(offset, rows: (offset..<(offset + 10)).map { searchRow($0, 500_000) })
        }
        let client = http.client()
        _ = try await client.restore()
        let hidden = try #require(TrackID(String(format: "s%021d", 1)))
        let results = try await client.searchTracks(.init(TrackSearch(genre: "trance"), hidden: [hidden]))
        #expect(results.matches == 20 && results.items.count == 21 && results.examined == 30)
        #expect(results.info(hidden)?.title == "Song 1")
    }

    @Test func rareSearchStopsAtTheCatalogBoundaryOrTheLastAvailablePage() async throws {
        let http = searchFixture { offset, query in
            searchPage(offset, rows: (offset..<(offset + 10)).map { searchRow($0, 179_000) }, more: query != "short")
        }
        let client = http.client()
        _ = try await client.restore()
        let request = TrackSearch(genre: "trance", duration: .atLeast(seconds: 480))
        let end = try await client.searchTracks(.init(request))
        #expect(end.items.isEmpty && end.examined == 1000 && !end.canContinue)
        #expect(await http.requests.count == 101)
        let short = try await client.searchTracks(.init(TrackSearch(text: "short", duration: request.duration)))
        #expect(short.examined == 10 && !short.canContinue && short.items.isEmpty)
    }

    @Test func interruptedSearchPreservesMatchesAndResumesAtFailedOffset() async throws {
        let clock = TestInstant()
        let http = searchFixture { offset, _ in
            if offset == 0 { return searchPage(0, rows: [searchRow(1, 525_000)]) }
            #expect(offset == 10)
            if clock.date() == testStart { return response("{}", status: 429, retryAfter: "8") }
            return searchPage(offset, rows: [searchRow(2, 535_000)], more: false)
        }
        let client = http.client(clock: clock)
        _ = try await client.restore()
        let progress = SearchProgress()
        let request = TrackSearch(genre: "trance", duration: .between(minSeconds: 480, maxSeconds: 540))
        let limit = SpotifyError.rateLimited(until: testStart.addingTimeInterval(8), quota: false)
        await #expect(throws: limit) {
            try await client.searchTracks(.init(request)) { await progress.append($0) }
        }
        let partial = try #require(await progress.pages.last)
        #expect(partial.nextOffset == 10 && partial.items.map(\.title) == ["Song 1"])
        await #expect(throws: limit) { try await client.searchTracks(partial) }
        #expect(await http.requests.count == 3)
        clock.advance(9)
        let rest = try await client.searchTracks(partial)
        #expect(rest.items.map(\.title) == ["Song 1", "Song 2"] && !rest.canContinue)
    }

    @Test func cancellingAfterFirstPageStopsBeforeRequestingTheNext() async throws {
        let http = searchFixture { offset, _ in searchPage(offset, rows: [searchRow(1, 500_000)]) }
        let client = http.client()
        _ = try await client.restore()
        let task = Task {
            try await client.searchTracks(.init(TrackSearch(genre: "trance"))) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await http.requests.count == 2)
    }
}

private actor SearchProgress {
    private(set) var pages = [TrackSearchResults]()
    func append(_ page: TrackSearchResults) { pages.append(page) }
}

struct MusicQueryTests {
    @Test func inlineLengthKeepsTheMasterFieldAndDurationControlInSync() async throws {
        for phrase in ["4 Minutes", "Gone in 60 minutes", "Trance 8", "Trance 0 min"] {
            #expect(TrackSearch(text: phrase).effectiveDuration == .any)
        }
        let http = searchFixture { _, query in
            #expect(query == #"quiet genre:"trance""#)
            return searchPage(
                0,
                rows: [
                    searchRow(1, 449_999), searchRow(2, 450_000), searchRow(3, 510_000),
                    searchRow(4, 510_001),
                ], more: false)
        }
        let client = http.client()
        _ = try await client.restore()
        var request = TrackSearch(text: "quiet trance 8 min")
        #expect(request.effectiveDuration == .around(seconds: 480))
        let matches = try await client.searchTracks(.init(request))
        #expect(matches.items.map(\.title) == ["Song 2", "Song 3"])
        request.asKeywords = true
        #expect(request.query == "quiet trance" && request.effectiveDuration == .around(seconds: 480))
        request.setDuration(.any)
        #expect(request.text == "quiet trance" && request.effectiveDuration == .any)
        let release = try #require(TrackSearchResults(newReleases: "black metal 6:30min"))
        #expect(release.request.effectiveDuration == .around(seconds: 390))
    }

    @Test func wordsAreTheLastResortAndNeverUsedAsAGenreForReleases() async throws {
        let http = searchFixture { _, query in
            searchPage(0, rows: query == "atmospheric trance" ? [searchRow(1, 300_000)] : [], more: false)
        }
        let client = http.client()
        _ = try await client.restore()
        let tracks = try await client.searchTracks(.init(.init(text: "trance atmostpherique")))
        #expect(tracks.interpretation == "Matching by words · atmospheric trance" && tracks.items.count == 1)
        let request = try #require(TrackSearchResults(newReleases: "trance atmostpherique"))
        let releases = try await client.searchTracks(request)
        #expect(releases.releases.isEmpty && releases.activeGenre == "trance")
        #expect(!releases.canContinue && releases.broaderGenre == "trance")
    }

    @Test func oneFieldUnderstandsGenresDescriptionsAndLiteralTitles() {
        #expect(TrackSearch(text: "quiet trance").query == #"quiet genre:"trance""#)
        for phrase in ["trance atmostpherique", "Atmosphérique TRANCE", "  trance  atmo "] {
            #expect(TrackSearch(text: phrase).query == #"atmospheric genre:"trance""#)
        }
        #expect(TrackSearch(text: "black metal").query == #"genre:"black metal""#)
        #expect(TrackSearch(text: "atmo rock").query == #"atmospheric genre:"rock""#)
        #expect(TrackSearch(text: "atmospheric black metal").query == #"genre:"atmospheric black metal""#)
        #expect(TrackSearch(text: #"extended genre:"liquid funk""#).query == #"extended genre:"liquid funk""#)
        #expect(TrackSearch(text: "Quiet Riot").query == "Quiet Riot")
        #expect(TrackSearch(text: "The Rock Show").query == "The Rock Show")
        #expect(TrackSearch(text: #"artist:"Black Metal" year:2000"#).query == #"artist:"Black Metal" year:2000"#)
        var literal = TrackSearch(text: "quiet trance")
        literal.asKeywords = true
        #expect(literal.query == literal.text)
    }

    @Test func emptyFirstSearchBroadensWithoutLosingFiltersOrRepeatingPages() async throws {
        let http = searchFixture { offset, query in
            #expect(query.hasSuffix(#" genre:"trance" artist:"Studio Ember" year:2007"#))
            if query.hasPrefix("quiet ") { return searchPage(0, rows: [], more: false) }
            #expect(query.hasPrefix("chill "))
            return searchPage(
                offset, rows: (offset..<(offset + 10)).map { searchRow($0, $0 == 0 ? 5000 : 480000) },
                more: offset < 20)
        }
        var request = TrackSearch(text: "quiet trance", duration: .around(seconds: 480))
        request.filters.artist = "Studio Ember"
        request.filters.year = "2007"
        let client = http.client()
        _ = try await client.restore()
        let page = try await client.searchTracks(.init(request))
        #expect(page.interpretation == "Related · chill trance")
        #expect(page.request.text == "quiet trance" && page.matches == 20 && page.examined == 30)
        #expect(page.items.first?.title == "Song 1")
        let rest = try await client.searchTracks(page)
        #expect(rest.items.count == 29 && !rest.canContinue && rest.broadened)
        #expect(await http.requests.count == 5)
    }

    @Test func unrelatedResultsCannotReplaceARequestedDurationOrAPermissionError() async throws {
        let http = searchFixture { _, query in
            if query.hasPrefix("quiet ") { return searchPage(0, rows: [searchRow(1, 12345)], more: false) }
            return SpotifyResponse(403)
        }
        let client = http.client()
        _ = try await client.restore()
        let result = try await client.searchTracks(.init(.init(text: "quiet trance", duration: .around(seconds: 480))))
        #expect(!result.broadened && result.items.isEmpty && result.examined == 1)
        await #expect(throws: SpotifyError.restricted) {
            try await client.searchTracks(.init(.init(text: "trance atmosphérique")))
        }
        #expect(await http.requests.count == 3)
    }

    @Test func genreReleasesRequireExactLocalDatesAndKeepTheMatchingTrack() async throws {
        let now = try Date("2027-01-04T04:30:00Z", strategy: .iso8601)
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let search = try #require(TrackSearchResults(newReleases: "black metal", now: now, timeZone: zone))
        #expect(TrackSearchResults(newReleases: "Studio Ember") == nil)
        let http = searchFixture { offset, query in
            #expect(query == #"genre:"black metal" year:2026-2027"#)
            @Sendable func track(_ n: Int, _ album: Int, _ date: String, precision: String = "day") -> String {
                let trackID = String(format: "T%021d", n)
                let albumID = String(format: "R%021d", album)
                return """
                    {"type":"track","id":"\(trackID)","name":"Match \(n)","duration_ms":480000,
                     "album":{"id":"\(albumID)","name":"Album \(album)","release_date":"\(date)",
                     "release_date_precision":"\(precision)","total_tracks":12,"artists":[{"name":"Studio Ember"}]}}
                    """
            }
            if offset == 0 {
                return searchPage(
                    0,
                    rows: [
                        track(1, 1, "2026-12-20"), track(2, 2, "2026-12-21"), track(3, 2, "2026-12-21"),
                        track(4, 4, "2027-01-03"), track(5, 5, "2027-01-04"), track(6, 6, "2027-01"),
                        track(7, 7, "2027-01-01", precision: "month"), track(8, 8, "2026-12-32"),
                        "null", searchRow(9, 12345),
                    ])
            }
            if offset < 60 {
                return searchPage(offset, rows: (offset..<(offset + 10)).map { track($0, $0, "2026-12-20") })
            }
            return searchPage(offset, rows: (offset..<(offset + 10)).map { track($0, $0, "2027-01-01") }, more: offset < 70)
        }
        let client = http.client()
        _ = try await client.restore()
        let batch = try await client.searchTracks(search)
        #expect(batch.releases.count == 20 && batch.examined == 80 && batch.canContinue)
        let album = try #require(batch.releases.first)
        #expect(album.name == "Album 2" && album.artists.first?.name == "Studio Ember")
        #expect(batch.highlight(for: album)?.title == "Match 2")
        let all = try await client.searchTracks(batch)
        #expect(all.releases.count == 22 && all.releases.last?.name == "Album 79" && !all.canContinue)
        #expect(await http.requests.count == 9)
    }
}

struct MusicInterpreterTests {
    @Test func explicitBlendKeepsBothStylesEvenIfTheModelDrifts() async throws {
        let pair = try await CadenceCommand.interpret("trance + jazz")
        #expect(pair.action == .blend && pair.method == .direct)
        let drift = StyleRoute(start: "jazz", change: "hip hop", bridge: "acid jazz", further: "soul jazz")
        let route = MusicRoute(
            turn: .blend(pair.term), anchor: nil, suggested: drift, baseGenre: "folk",
            avoid: [], skip: [], duration: .any)
        #expect(route.lanes.map(\.query).prefix(2) == [#"jazz genre:"trance""#, #"trance genre:"jazz""#])
        #expect(!route.lanes.contains { $0.query.contains("hip hop") })
        let mix = CadenceCommand.validated(
            .blend, candidate: "post-rock", days: 0,
            input: "mélange avec du post-rock", words: "mélange avec du post-rock")
        #expect(mix.term == "post-rock")
        let change = CadenceCommand.validated(
            .style, candidate: "planant", days: 0,
            input: "un peu plus planant", words: "un peu plus planant")
        #expect(change.action == .twist && change.term == "un peu plus planant")
    }

    @Test func musicAndFiltersHaveSeparateInputsAndOnePredictionAcrossScreens() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let local = MusicInterpreter(
            availability: { .onDevice },
            generate: { words in
                calls.withLock { $0.append(words) }
                return MusicDescription(genre: "bossa nova", mood: "sunny", alternative: "warm")
            })
        var input = TrackSearch(text: "bossa nova ensoleillée 8 min")
        input.filters.artist = "Studio Ember"
        input.filters.year = "2007"
        let ready = try await TrackSearchResults(input).interpreted(by: local)
        #expect(ready.request.intelligence == .onDevice)
        #expect(ready.request.query == #"sunny genre:"bossa nova" artist:"Studio Ember" year:2007"#)
        #expect(ready.request.effectiveDuration == .around(seconds: 480))
        var updated = ready.request
        updated.setDuration(.atLeast(seconds: 320))
        let changed = try await updated.interpreted(by: local)
        #expect(changed.effectiveDuration == .atLeast(seconds: 320))
        let album = try await TrackSearch(text: input.text).interpreted(by: local)
        let releases = try #require(TrackSearchResults(newReleases: album))
        #expect(releases.activeGenre == "bossa nova" && releases.request.effectiveDuration == .around(seconds: 480))
        #expect(calls.withLock { $0 } == ["bossa nova ensoleillée"])
        updated.text = "Nightfall"
        #expect(updated.intelligence == nil && updated.query.hasPrefix("Nightfall "))
        let http = searchFixture { _, query in
            #expect(query.hasSuffix(#"artist:"Studio Ember" year:2007"#))
            let hits = query.contains(#"genre:"sunny bossa nova""#) ? [searchRow(1, 480000), searchRow(2, 250000)] : []
            return searchPage(0, rows: hits, more: false)
        }
        let client = http.client()
        _ = try await client.restore()
        let result = try await client.searchTracks(ready)
        #expect(result.items.map(\.title) == ["Song 1"] && result.broadened)
    }

    @Test func exactQueriesAndNamesStayIntact() async throws {
        let local = MusicInterpreter(
            availability: { .onDevice },
            generate: { words in
                #expect(words == "Gone in")
                return MusicDescription(genre: "", mood: "", alternative: "")
            })
        var literal = TrackSearch(text: "trance")
        literal.asKeywords = true
        var artist = TrackSearch()
        artist.filters.artist = "Example"
        for input in [literal, artist, TrackSearch(text: #"genre:"breakcore""#), TrackSearch(text: #""quiet trance""#)] {
            let direct = try await input.interpreted(by: local)
            #expect(direct.intelligence == .direct && direct.query == input.query)
        }
        let name = try await TrackSearch(text: "Gone in 60 minutes").interpreted(by: local)
        #expect(name.query == "Gone in 60 minutes" && name.effectiveDuration == .any)
        let plain = MusicDescription(genre: "jazz", mood: "peaceful", alternative: "calm")
        #expect(plain.readings(for: "Jazz")?.first?.text == "")
    }

    @Test func untrustedPredictionsAndDowntimeLeaveBasicSearchAvailable() async throws {
        let request = TrackSearch(text: "quiet trance 8 min")
        for mode in [SearchIntelligence.preparing, .disabled, .unsupported, .onDevice] {
            let parser = MusicInterpreter(
                availability: { mode },
                generate: { _ in
                    #expect(mode == .onDevice)
                    return MusicDescription(genre: #"trance" artist:"someone"#, mood: "", alternative: "")
                })
            let result = try await request.interpreted(by: parser)
            #expect(result.intelligence == (mode == .onDevice ? .failed : mode))
            #expect(result.query == request.query && result.effectiveDuration == .around(seconds: 480))
        }
        let failed = MusicInterpreter(availability: { .onDevice }, generate: { _ in throw SpotifyError.invalidRequest })
        let fallback = try await request.interpreted(by: failed)
        #expect(fallback.intelligence == .failed && fallback.query == request.query)
    }

    @Test func cancelledPredictionsCannotPublishOrPopulateTheCache() async throws {
        let interpreter = MusicInterpreter(
            availability: { .onDevice },
            generate: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return MusicDescription(genre: "cinematic", mood: "", alternative: "")
            })
        let task = Task { try await TrackSearch(text: "cinematic").interpreted(by: interpreter) }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func commandArgumentsAreGroundedInWhatWasTyped() async throws {
        let invented = CadenceCommand.validated(
            .tag, candidate: "Fiction", days: 1, input: "tag Voyage", words: "tag Voyage")
        #expect(invented.action == .unsupported)
        let invalid = CadenceCommand.validated(.snooze, candidate: "", days: -15, input: "snooze", words: "snooze")
        #expect(invalid.action == .unsupported)
        let releases = CadenceCommand.validated(
            .newReleases, candidate: "trance", days: 0,
            input: "nouveautés trance 8 min", words: "nouveautés trance")
        #expect(releases.term == "trance 8 min")
        let direct = try await CadenceCommand.interpret("goto black metal")
        let blend = try await CadenceCommand.interpret("+ dream pop")
        #expect(direct.action == .jump && direct.term == "black metal" && direct.method == .direct)
        #expect(blend.action == .blend && blend.term == "dream pop" && blend.method == .direct)
    }

    @Test func branchesPreferCrossoverTracksKeepDurationAndExcludePassedOrUnwantedArtists() throws {
        func track(_ n: Int, _ artist: String, ms: Int = 480000) -> TrackInfo {
            let id = TrackID(String(format: "A%021d", n))!
            return TrackInfo(id: id, title: "Track \(n)", artist: artist, durationMS: ms)
        }
        let anchor = track(1, "Studio Ember")
        let overlap = track(2, "Golden Bird")
        let passed = track(3, "North Peak")
        let other = track(4, "Studio Ember")
        let short = track(5, "Noon", ms: 213000)
        let styles = StyleRoute(start: "trance", change: "rock", bridge: "electronic rock", further: "post rock")
        func route(_ turn: MusicTurn) -> MusicRoute {
            MusicRoute(
                turn: turn, anchor: anchor, suggested: styles, baseGenre: "trance", avoid: [],
                skip: [passed.id], duration: .around(seconds: 480))
        }
        let blend = route(.blend("rock"))
        #expect(blend.lanes.first?.query == #"rock genre:"trance""#)
        let batches = blend.lanes.map { lane in
            lane.genre == "trance"
                ? [anchor, other, overlap, passed] : lane.genre == "electronic rock" ? [short, overlap] : []
        }
        let found = blend.combine(batches)
        #expect(found.map(\.track.id) == [overlap.id, other.id])
        #expect(found.first?.reason.contains("electronic rock") == true)
        let away = route(.away)
        #expect(!away.accepts(other) && away.accepts(overlap))
        let closer = route(.closer)
        #expect(closer.accepts(other) && !closer.accepts(anchor))
        #expect(closer.lanes.first?.query == #"artist:"Studio Ember""#)
    }
}
