import Domain
import Foundation
import Testing
import os

@testable import Spotify

struct ListeningDirectionsTests {
    private func track(_ n: Int, _ artist: String) -> TrackInfo {
        TrackInfo(id: TrackID(String(format: "t%021d", n))!, title: "Title \(n)", artist: artist)
    }

    @Test func directionsRequirePlainWordsAndDifferentGenres() {
        #expect(ListeningDirection("Serene", #"metal" artist:"X"#, "") == nil)
        #expect(ListeningDirection("Serene", "NOT jazz", "") == nil)
        #expect(ListeningDirection("Dreamy", "Dreamy", "pop") == nil)
        #expect(ListeningDirection("Quiet", "Dream Pop", "dream pop")?.genres == ["dream pop"])
        #expect(ListeningDirection("Quiet", "", "ambient")?.genres == ["ambient"])
    }

    @Test func diversePlayableCoversRespectVotesAndVisitedTracks() {
        let love = track(1, "North")
        let passed = track(2, "West")
        let later = track(3, "East")
        let asleep = track(4, "East")
        let old = track(5, "South")
        let same = track(6, "North")
        let neutral = track(7, "Elsewhere")
        let related = track(8, "North")
        let rules = PickRules(
            entries: [
                Entry(trackID: love.id, reaction: .love), Entry(trackID: passed.id, reaction: .pass),
                Entry(trackID: later.id, reaction: .later),
                Entry(trackID: asleep.id, snoozedUntil: testStart.addingTimeInterval(500)),
            ], at: testStart
        ) { id in [love, passed, later, asleep].first { $0.id == id } }
        let mixes = [
            DirectionMix(
                title: "Light", detail: "Dream pop", genre: "dream pop",
                tracks: [old, asleep, passed, later, neutral, same]),
            DirectionMix(title: "Loud", detail: "Rock", genre: "rock", tracks: [same, related, neutral]),
            DirectionMix(title: "Dark", detail: "Metal", genre: "metal", tracks: [old, passed]),
        ]
        let ready = DirectionMix.playable(mixes, using: rules, skipping: [old.id])
        #expect(ready.map { $0.tracks[0].id } == [same.id, neutral.id])
        #expect(ready.flatMap(\.tracks).allSatisfy { [same, neutral, related].contains($0) })
    }

    @Test @MainActor func alternateGenreKeepsFiltersAndChecksRealAvailability() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let q = try #require(request.query("q"))
            #expect(q.contains("year:2022-2026"))
            let alt = q.contains("ambient")
            let rows =
                alt
                ? """
                {"type":"track","id":"t000000000000000000001","name":"Anchor","duration_ms":480000},
                {"type":"track","id":"t000000000000000000002","name":"Avoid","artists":[{"name":"West"}],"duration_ms":480000},
                {"type":"track","id":"t000000000000000000003","name":"New","duration_ms":477000},
                {"type":"track","id":"t000000000000000000004","name":"Short","duration_ms":101000},
                {"type":"track","id":"t000000000000000000005","name":"Unavailable","is_playable":false,"duration_ms":480000}
                """ : ""
            return response(
                """
                {"tracks":{"limit":10,"offset":0,"items":[\(rows)],"next":null}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        var filters = TrackFilters()
        filters.year = "2022-2026"
        let search = DirectionSearch(
            anchor: track(1, ""), filters: filters, duration: .around(seconds: 480), avoid: ["west"], skip: [])
        let idea = try #require(ListeningDirection("Ethereal", "space rock", "ambient"))
        var found: [DirectionMix] = []
        let hit = try await search.find([idea], local: [], open: false, using: client) { found = $0 }
        #expect(hit)
        #expect(found.first?.genre == "ambient")
        #expect(found.flatMap(\.tracks).map(\.title) == ["New"])
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 2)
    }

    @Test func unknownArtistCanExploreWithoutTheModelAndStopsOnQuotaErrors() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            #expect(request.query("q") == #"artist:"Echo""#)
            return SpotifyResponse(429, retryAfter: "60")
        }
        let client = http.client()
        _ = try await client.restore()
        let search = DirectionSearch(anchor: track(1, "Echo"), filters: .init(), duration: .any, avoid: [], skip: [])
        do {
            _ = try await search.find([], local: [], open: true, using: client) { _ in Issue.record("Unexpected batch")
            }
            Issue.record("Lost the quota error")
        } catch SpotifyError.rateLimited {}
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 1)
    }

    @Test @MainActor func sparsePagesLeaveRoomForTheFourthDirection() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let last = request.query("q")?.contains("ambient") == true
            let offset = try #require(Int(request.query("offset") ?? ""))
            return response(
                """
                {"tracks":{"limit":10,"offset":\(offset),"items":[
                    {"type":"track","id":"t000000000000000000002","name":"Test","duration_ms":\(last ? 480000 : 90000)}
                ],"next":"next"}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        let search = DirectionSearch(
            anchor: track(1, ""), filters: .init(), duration: .around(seconds: 480), avoid: [], skip: [])
        let ideas = [
            ListeningDirection("Soft", "jazz", "folk"), ListeningDirection("Fast", "metal", "rock"),
            ListeningDirection("Warm", "trance", "house"), ListeningDirection("Calm", "ambient", "drone"),
        ].compactMap { $0 }
        var found: [DirectionMix] = []
        _ = try await search.find(ideas, local: [], open: false, using: client) { found = $0 }
        #expect(found.map(\.title) == ["Calm"])
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 7)
    }

    @Test func clearingWhileFetchingDoesNotRestoreDeletedPages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let (replies, reply) = AsyncStream<Void>.makeStream()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            arrived.yield()
            for await _ in replies { break }
            return response(
                """
                {"tracks":{"limit":10,"offset":0,"items":[
                    {"type":"track","id":"t000000000000000000001","name":"Requested"}
                ],"next":null}}
                """)
        }
        let client = http.client()
        try await client.enableSearchCache(at: root.appending(path: "Search.sqlite"))
        async let page = client.search("a query")
        for await _ in arrivals { break }
        try await client.clearSearchCache()
        reply.yield()
        let delivered = try await page
        #expect(delivered.items.count == 1)
        #expect(try await client.cachedPage("a query", offset: 0, allowOld: true) == nil)
    }

    @Test func cachedPagesSurviveRelaunchRefilterRefreshAndExpire() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appending(path: "Search.sqlite")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestInstant()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let isOld = clock.date() == testStart
            let title = isOld ? "First" : "Second"
            return response(
                """
                {"tracks":{"limit":10,"offset":0,"items":[
                    {"type":"track","id":"t000000000000000000001","name":"\(title)","duration_ms":480000},
                    {"type":"track","id":"t000000000000000000002","name":"Short","duration_ms":102000}
                ],"next":null}}
                """)
        }
        let started = http.client(clock: clock)
        try await started.enableSearchCache(at: url)
        let query = TrackSearch(genre: "trance", duration: .around(seconds: 480))
        let initial = try await started.search(query.query)
        #expect(initial.items.count == 2)
        let client = http.client(clock: clock)
        try await client.enableSearchCache(at: url)
        let matches = try await client.searchTracks(TrackSearchResults(query))
        #expect(matches.items.map(\.title) == ["First"])
        #expect(matches.reusedPage)
        #expect(await http.requests.count == 2)
        clock.advance(SearchCache.freshFor + 1)
        let previews = OSAllocatedUnfairLock(initialState: [String]())
        let fresh = try await client.searchTracks(TrackSearchResults(query)) { page in
            if page.refreshingCache { previews.withLock { $0 += page.items.map(\.title) } }
        }
        #expect(previews.withLock { $0 } == ["First"])
        #expect(fresh.items.map(\.title) == ["Second"])
        #expect(!fresh.refreshingCache)
        let forced = try await client.searchTracks(TrackSearchResults(query, forceReload: true))
        #expect(!forced.reusedPage)
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 3)
        clock.advance(SearchCache.lifetime)
        #expect(try await client.cachedPage(query.query, offset: 0, allowOld: true) == nil)
        _ = try await client.search(query.query)
        try await client.disconnect()
        let reopened = http.client(clock: clock)
        try await reopened.enableSearchCache(at: url)
        #expect(try await reopened.cachedPage(query.query, offset: 0) == nil)
    }

    @Test @MainActor func previousMoodSearchFillsSparseGenreWithoutRelaxingFilters() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let long = request.query("q")?.hasPrefix("quiet ") == true
            return response(
                """
                {"tracks":{"limit":10,"offset":0,"items":[
                    {"type":"track","id":"t00000000000000000000\(long ? 2 : 3)","name":"Song","duration_ms":\(long ? 480000 : 105000)}
                ],"next":null}}
                """)
        }
        let clock = TestInstant()
        let client = http.client(clock: clock)
        try await client.enableSearchCache(at: root.appending(path: "Search.sqlite"))
        _ = try await client.search(TrackSearch(text: "quiet", genre: "trance").query)
        clock.advance(SearchCache.lifetime - 1)
        let idea = try #require(ListeningDirection("Warm", "trance", ""))
        let anchor = track(1, "")
        func directions(_ filters: TrackFilters) async throws -> [DirectionMix] {
            let search = DirectionSearch(
                anchor: anchor, filters: filters, duration: .around(seconds: 480), avoid: [], skip: [])
            var found: [DirectionMix] = []
            _ = try await search.find([idea], local: [], open: false, using: client) { found = $0 }
            return found
        }
        let mixed = try await directions(TrackFilters())
        #expect(mixed.first?.tracks.first?.id == track(2, "").id)
        #expect(try await client.relatedTracks(in: "psytrance").isEmpty)
        var filtered = TrackFilters()
        filtered.year = "2020"
        let strict = try await directions(filtered)
        #expect(strict.isEmpty)
        clock.advance(1)
        #expect(try await client.relatedTracks(in: "trance").isEmpty)
    }

    @Test func cacheIsIsolatedBoundedAndClearable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let first = try SearchCache(at: url, account: "A", now: testStart)
        let page = SpotifyPage(items: [track(1, "Test")], nextOffset: nil, skipped: 0)
        for i in 0...SearchCache.pageLimit {
            try first.save(page, query: "query \(i)", offset: 0, now: testStart)
        }
        #expect(try first.read("query 0", offset: 0, now: testStart, allowOld: true) == nil)
        #expect(try first.read("query 1", offset: 0, now: testStart, allowOld: true) == page)
        let second = try SearchCache(at: url, account: "B", now: testStart)
        #expect(try second.read("query 1", offset: 0, now: testStart, allowOld: true) == nil)
        try second.save(page, query: "other", offset: 0, now: testStart)
        try second.clear()
        #expect(try second.read("other", offset: 0, now: testStart, allowOld: true) == nil)
    }
}

extension URLRequest {
    fileprivate func query(_ name: String) -> String? {
        url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }
    }
}
