import Domain
import Foundation
import GRDB
import Testing

@testable import Spotify

struct ListeningDirectionsTests {
    private func track(_ n: Int, _ artist: String) -> TrackInfo {
        TrackInfo(id: TrackID(String(format: "t%021d", n))!, title: "Title \(n)", artist: artist)
    }

    private func seed(_ track: TrackInfo, genre: String? = nil) async -> RecommendationSeed {
        await .lookup(id: track.id, credits: track.credits, notes: [], sound: nil, intent: nil, genre: genre)
    }

    @Test func directionInputsAreIndependentAndOnlyAllowPlainSearchPhrases() async {
        #expect(ListeningDirection(artist: #"X" artist:"Other"#, song: "", mood: "", genre: "") == nil)
        #expect(ListeningDirection(artist: "West", song: "track:Other", mood: "", genre: "") == nil)
        let idea = ListeningDirection(artist: "West", song: "One", mood: "Calm", genre: "NOT jazz")
        #expect(idea?.genre == nil)
        var input = track(1, "Must not be sent")
        let artistID = "7wU1naftD3lNq7rNsiDvOR"
        input.credits = [ArtistCredit(id: artistID, name: input.artist)]
        let reference = await seed(input, genre: "folk")
        #expect(reference.artists == ["Paul van Dyk"])
        #expect(reference.intent == nil)
        #expect(!reference.neighbors.isEmpty)
        #expect(reference.neighbors.allSatisfy { $0.id != artistID && reference.styles.contains($0.style) })
        #expect(!reference.prompt.contains(artistID) && !reference.prompt.contains(input.artist))
        #expect(!reference.prompt.contains(input.title))
        let unknown = await seed(track(2, "No public reference"))
        #expect(!unknown.hasTrackContext && unknown.prompt.isEmpty)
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

    @Test @MainActor func directionVerifiesArtistAndSongAndKeepsFilters() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let q = try #require(request.query("q"))
            #expect(q.hasSuffix("year:2022-2026"))
            #expect(q.hasPrefix(#"artist:"East""#))
            let rows =
                q.contains("track:")
                ? """
                    {"type":"track","id":"t000000000000000000001","name":"Wanted","artists":[{"id":"east","name":"East"}],"duration_ms":480000},
                    {"type":"track","id":"t000000000000000000002","name":"Wanted","artists":[{"id":"homonym","name":"East"}],"duration_ms":480000},
                    {"type":"track","id":"t000000000000000000003","name":"Another","artists":[{"id":"east","name":"East"}],"duration_ms":480000}
                    """
                : """
                    {"type":"track","id":"t000000000000000000004","name":"Avoid","artists":[{"id":"east","name":"East"},{"name":"West"}],"duration_ms":480000},
                    {"type":"track","id":"t000000000000000000005","name":"Short","artists":[{"id":"east","name":"East"}],"duration_ms":105000},
                    {"type":"track","id":"t000000000000000000006","name":"Unavailable","is_playable":false,"artists":[{"id":"east","name":"East"}],"duration_ms":480000},
                    {"type":"track","id":"t000000000000000000007","name":"Actual song","artists":[{"id":"east","name":"East"}],"duration_ms":477000}
                    """
            return response("""
                {"tracks":{"limit":10,"offset":0,"items":[\(rows)],"next":null}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        var filters = TrackFilters()
        filters.year = "2022-2026"
        let anchor = track(1, "")
        let search = DirectionSearch(
            anchor: anchor, filters: filters, duration: .around(seconds: 480), avoid: ["west"], skip: [])
        let idea = try #require(ListeningDirection(
            artist: "East", artistID: "east", song: "Wanted", mood: "Ethereal", genre: "trance"))
        var found: [DirectionMix] = []
        let hit = try await search.find(from: await seed(anchor, genre: "trance"), using: client,
            suggest: { _, _ in [idea] }) { found = $0 }
        #expect(hit && found.first?.source == .suggestedArtist)
        #expect(found.first?.detail == "Your search")
        #expect(found.flatMap(\.tracks).map(\.title) == ["Actual song"])
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 2)
    }

    @Test func directionStopsOnQuotaErrors() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            #expect(request.query("q") == #"artist:"Echo""#)
            return SpotifyResponse(429, retryAfter: "60")
        }
        let client = http.client()
        _ = try await client.restore()
        let anchor = track(1, "Echo")
        let search = DirectionSearch(anchor: anchor, filters: .init(), duration: .any, avoid: [], skip: [])
        do {
            _ = try await search.find(from: await seed(anchor), using: client, suggest: { _, _ in [] }) { _ in
                Issue.record("Unexpected batch")
            }
            Issue.record("Lost the quota error")
        } catch SpotifyError.rateLimited {}
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 1)
    }

    @Test @MainActor func directionChecksAlbumIdentityAndRecordingCopiesWithoutAModel() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let rows = request.query("q")?.hasPrefix("album:") == true
                ? """
                    {"type":"track","id":"t000000000000000000002","name":"Different release","album":{"name":"Night","id":"other"}},
                    {"type":"track","id":"t000000000000000000003","name":"Reissue","album":{"id":"same"},"external_ids":{"isrc":"USZZZ0000001"}},
                    {"type":"track","id":"t000000000000000000004","name":"Next song","album":{"id":"same"}}
                    """ : ""
            return response("""
                {"tracks":{"limit":10,"offset":0,"items":[\(rows)],"next":null}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        var anchor = track(1, "Echo")
        anchor.isrc = "USZZZ0000001"
        anchor.album = "Night"
        anchor.albumID = "same"
        let search = DirectionSearch(anchor: anchor, filters: .init(), duration: .any, avoid: [], skip: [])
        var found: [DirectionMix] = []
        _ = try await search.find(from: await seed(anchor), using: client, suggest: { _, _ in [] }) { found = $0 }
        #expect(found.map(\.title) == ["Same album"])
        #expect(found.flatMap(\.tracks).map(\.title) == ["Next song"])
        #expect(found.first?.tracks.first?.albumID == "same")
    }

    @Test @MainActor func sparseDirectionsLeaveRoomForTheFourthArtist() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let offset = try #require(Int(request.query("offset") ?? ""))
            let last = request.query("q") == #"artist:"South""#
            return response("""
                {"tracks":{"limit":10,"offset":\(offset),"items":[
                  {"type":"track","id":"t000000000000000000002","name":"Song",
                   "artists":[{"name":"South"}],"duration_ms":\(last ? 480000 : 90000)}
                ],"next":"next"}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        let anchor = track(1, "")
        let search = DirectionSearch(
            anchor: anchor, filters: .init(), duration: .around(seconds: 480), avoid: [], skip: [])
        let ideas = ["West", "East", "North", "South"].compactMap {
            ListeningDirection(artist: $0, song: "", mood: "Driving", genre: "trance")
        }
        var found: [DirectionMix] = []
        _ = try await search.find(from: await seed(anchor), using: client, suggest: { _, _ in ideas }) { found = $0 }
        #expect(found.flatMap(\.tracks).map(\.artist) == ["South"])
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
        #expect(try await client.cachedPage("a query", offset: 0) == nil)
    }

    @Test func cachedPagesSurviveRelaunchAndRefilterUntilReloadOrDisconnect() async throws {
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
        clock.advance(120 * 86_400)
        let offline = try await client.searchTracks(TrackSearchResults(query))
        #expect(offline.items.map(\.title) == ["First"])
        #expect(offline.localOnly)
        #expect(await http.requests.count == 2)
        let forced = try await client.searchTracks(TrackSearchResults(query, forceReload: true))
        #expect(forced.items.map(\.title) == ["Second"])
        #expect(!forced.reusedPage)
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 2)
        #expect(try await client.localTracks("First").isEmpty)
        #expect(try await client.localTracks("Second").count == 1)
        try await client.disconnect()
        let reopened = http.client(clock: clock)
        try await reopened.enableSearchCache(at: url)
        #expect(try await reopened.cachedPage(query.query, offset: 0) == nil)
    }

    @Test @MainActor func directionSearchBypassesStalePagesWithoutChangingManualSearches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let cache = try SearchCache(at: url, account: testLink.accountID)
        let anchor = track(1, "Echo")
        let stale = track(2, "Echo")
        let query = #"artist:"Echo""#
        try cache.save(SpotifyPage(items: [stale], nextOffset: nil, skipped: 0),
            query: query, offset: 0, now: testStart)
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let rows: String
            switch request.query("q") {
            case query:
                rows = #"{"type":"track","id":"t000000000000000000003","name":"New","artists":[{"name":"Echo"}]}"#
            case #"artist:"Air" track:"Cloud""#:
                rows = #"{"type":"track","id":"t000000000000000000004","name":"Cloud","artists":[{"name":"Air"}]}"#
            default: rows = ""
            }
            return response("""
                {"tracks":{"limit":10,"offset":0,"items":[\(rows)],"next":null}}
                """)
        }
        let client = http.client()
        try await client.enableSearchCache(at: url)
        let idea = try #require(ListeningDirection(artist: "Air", song: "Cloud", mood: "Soft", genre: "ambient"))
        let search = DirectionSearch(anchor: anchor, filters: .init(), duration: .any, avoid: [], skip: [])
        var publications: [[DirectionMix]] = []
        _ = try await search.find(from: await seed(anchor), using: client, suggest: { _, _ in [idea] }) {
            publications.append($0)
        }
        #expect(publications.first?.first?.tracks.first?.title == "New")
        #expect(publications.last?.map(\.source) == [.catalog, .suggestedSong])
        #expect(publications.last?.last?.tracks.first?.title == "Cloud")
        #expect(try await client.search(query).items == [stale])
        #expect(try await client.recentSearchTracks(excluding: []) == [stale])
    }

    @Test func expiredAuthorizationClearsAllSearchIndices() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let clock = TestInstant()
        let http = ScriptedHTTP { _ in throw SpotifyError.network }
        let cache = try SearchCache(at: url, account: testLink.accountID)
        let first = track(1, "Test")
        let query = TrackSearch(genre: "trance").query
        try cache.save(SpotifyPage(items: [first], nextOffset: nil, skipped: 0), query: query, offset: 0, now: testStart)
        let client = http.client(clock: clock)
        try await client.enableSearchCache(at: url)
        #expect(try await client.cachedGenres(for: first.id) == ["trance"])
        clock.advance(180 * 86_400)
        await #expect(throws: SpotifyError.reauthorize) { try await client.restore() }
        #expect(try cache.read(query, offset: 0) == nil)
        #expect(try cache.genres(for: first.id).isEmpty)
        #expect(try cache.details([first.id]).isEmpty)
        #expect(await http.requests.isEmpty)
    }

    @Test func cacheRetainsOlderPagesAcrossThousandsOfHitsAndIsolatesAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let first = try SearchCache(at: url, account: "A")
        let old = SpotifyPage(items: [track(1, "Test")], nextOffset: nil, skipped: 0)
        try first.save(old, query: "earliest", offset: 0, now: testStart)
        for i in 0..<305 {
            let records = (0..<10).map { track(10 + i * 10 + $0, "Another Band") }
            let page = SpotifyPage(items: records, nextOffset: nil, skipped: 0)
            try first.save(page, query: "query \(i)", offset: 0, now: testStart)
        }
        #expect(try first.read("earliest", offset: 0) == old)
        #expect(try first.details([track(1, "").id]).count == 1)
        let second = try SearchCache(at: url, account: "B")
        #expect(try second.read("earliest", offset: 0) == nil)
        #expect(try second.details([track(1, "").id]).isEmpty)
        try second.save(old, query: "other", offset: 0, now: testStart)
        try second.clear()
        #expect(try second.read("other", offset: 0) == nil)
        #expect(try second.details([track(1, "").id]).isEmpty)
    }

    @Test func migratedPagesRemainSearchableWithoutAnAgeCutoff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "Search.sqlite")
        let old = SpotifyPage(items: [track(1, "Night Tide")], nextOffset: 10, skipped: 1)
        let legacy = try DatabaseQueue(path: url.path)
        try legacy.write { db in
            try db.execute(
                sql: "CREATE TABLE pages(account TEXT, query TEXT, position INTEGER, fetched REAL, payload BLOB)")
            try db.execute(
                sql: "INSERT INTO pages VALUES ('A','ocean',0,?,?)",
                arguments: [testStart.addingTimeInterval(-5 * 365 * 86_400).timeIntervalSince1970, try JSONEncoder().encode(old)])
        }
        try legacy.close()
        let cache = try SearchCache(at: url, account: "A")
        #expect(try cache.read("ocean", offset: 0) == old)
        let matches = try cache.matches(
            "tide", duration: .any, before: .max, count: 20, excluding: [], avoiding: [])
        #expect(matches.items == old.items)
        #expect(try cache.details([old.items[0].id]) == old.items)
    }

    @Test func cachedTracksLinkDifferentSearchesAndPageWithoutAPIRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let cache = try SearchCache(at: url, account: testLink.accountID)
        for i in 0..<5 {
            let records = (1...10).map { n in
                TrackInfo(
                    id: track(i * 9 + n, "").id, title: "Light \(n) - Extended",
                    artist: "Écho North", album: "Islands", releaseYear: 2021, durationMS: 481000)
            }
            let page = SpotifyPage(items: records, nextOffset: nil, skipped: 0)
            try cache.save(
                page, query: TrackSearch(text: "quiet \(i)", genre: "trance").query, offset: 0, now: testStart)
        }
        let http = ScriptedHTTP { _ in throw SpotifyError.network }
        let client = http.client()
        try await client.enableSearchCache(at: url)
        var fields = TrackFilters()
        fields.artist = "Echo North"
        fields.album = "Islands"
        fields.year = "2019-2023"
        fields.title = "Extended"
        let request = TrackSearch(genre: "trance", duration: .around(seconds: 480), filters: fields)
        let hidden = Set([track(2, "").id])
        let first = try await client.searchTracks(TrackSearchResults(request, hidden: hidden))
        let next = try await client.searchTracks(first)
        let last = try await client.searchTracks(next)
        #expect([first, next, last].map(\.matches) == [20, 40, 45])
        #expect(last.nextOffset == 0)
        #expect(last.localOnly)
        #expect(Set(last.items.map(\.id)).count == 45)
        #expect(!last.items.map(\.id).contains(track(2, "").id))
        #expect(try await client.localTracks("Echo Isl").count == 20)
        #expect(try await client.localTracks("light", duration: .atLeast(seconds: 600)).isEmpty)
        #expect(try await client.localTracks("artist:\"Islands\"").isEmpty)
        #expect(try await client.localTracks("track:\"Echo\"").isEmpty)
        #expect(try await client.localTracks("genre:\"trance\" year:2022").isEmpty)
        #expect(try await client.localTracks("isrc:USZZZ0000001").isEmpty)
        #expect(try await client.localTracks("quiet genre:\"trance\"").count == 20)
        #expect(await http.requests.isEmpty)
    }

    @Test @MainActor func oneSongConnectsTwoPriorGenresWithoutNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let cache = try SearchCache(at: url, account: testLink.accountID)
        let anchor = track(1, "Northern Lights")
        let soft = track(2, "Another Band")
        let fast = track(3, "Faster")
        let alternative = track(4, "Northern Lights")
        for (style, entries) in [("ambient", [anchor, soft]), ("trance", [anchor, fast, alternative])] {
            try cache.save(
                SpotifyPage(items: entries, nextOffset: nil, skipped: 0),
                query: TrackSearch(genre: style).query, offset: 0, now: testStart)
        }
        let http = ScriptedHTTP { _ in throw SpotifyError.network }
        let client = http.client()
        try await client.enableSearchCache(at: url)
        let recent = try await client.recentSearchTracks(excluding: [alternative.id])
        #expect(Set(recent.map(\.id)) == [anchor.id, soft.id, fast.id])
        #expect(Set(try await client.cachedGenres(for: anchor.id)) == ["ambient", "trance"])
        #expect(Set(try await client.localTracks(#"genre:"trance""#).map(\.id)) == [anchor.id, fast.id, alternative.id])
        #expect(try await client.localTracks(#"genre:"psytrance""#).isEmpty)
        #expect(await http.requests.isEmpty)
    }

    @Test func partialLocalResultsOnlyCallSpotifyOnExplicitMore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Search.sqlite")
        let cache = try SearchCache(at: url, account: testLink.accountID)
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            #expect(request.query("offset") == "0")
            return response(
                """
                {"tracks":{"limit":10,"offset":0,"next":null,"items":[
                    {"type":"track","id":"t000000000000000000001","name":"Title 1"},
                    {"type":"track","id":"t000000000000000000002","name":"Title 2"}
                ]}}
                """)
        }
        try cache.save(
            SpotifyPage(items: [track(1, "Coast")], nextOffset: nil, skipped: 0),
            query: "coast", offset: 0, now: testStart)
        let client = http.client()
        try await client.enableSearchCache(at: url)
        let first = try await client.searchTracks(TrackSearchResults(TrackSearch(text: "title")))
        #expect(first.items.count == 1 && first.localOnly && first.canContinue)
        #expect(await http.requests.isEmpty)
        let more = try await client.searchTracks(first)
        #expect(more.items.map(\.title) == ["Title 1", "Title 2"])
        #expect(!more.localOnly && !more.canContinue)
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 1)
    }

}

extension URLRequest {
    fileprivate func query(_ name: String) -> String? {
        url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }
    }
}
