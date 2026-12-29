import Domain
import Foundation
import Testing
import os

@testable import Spotify

private func trackID(_ n: Int) -> TrackID { TrackID(String(format: "s%021d", n))! }

private func item(_ n: Int, component: Int = 0) -> SoundRecord {
    var vector = [Float](repeating: 0, count: 64)
    vector[component] = 1
    return SoundRecord(
        track: TrackInfo(id: trackID(n), title: "Offline \(n)", artist: "Artist \(n)", durationMS: 480000),
        tempo: 120, energy: 500, styles: ["trance"], vector: vector)
}

private func live(_ n: Int, ms: Int = 480000, artist: Int? = nil, extra: String = "") -> String {
    """
    {"id":"\(trackID(n).rawValue)","name":"Live \(n)","type":"track","duration_ms":\(ms),
    "artists":[{"name":"Artist \(artist ?? n)"}],"album":{"release_date":"2022-02-14"}\(extra)}
    """
}

private func field(_ key: String, _ request: URLRequest) -> String {
    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == key }?.value ?? ""
}

private func page(_ songs: [String], next: Bool = false) -> SpotifyResponse {
    let url = next ? #""next""# : "null"
    return response(#"{"tracks":{"limit":10,"offset":0,"next":\#(url),"items":[\#(songs.joined(separator: ","))]}}"#)
}

private func verify(_ request: URLRequest) -> SpotifyResponse {
    let ids = field("ids", request).split(separator: ",").compactMap { Int($0.dropFirst()) }
    let rows = ids.map { n -> String in
        switch n {
        case 11: return "null"
        case 12: return live(n, extra: #","is_playable":false"#)
        case 13: return live(n, ms: 230000)
        case 14: return live(114, extra: #","linked_from":{"id":"\#(trackID(n).rawValue)"}"#)
        case 15: return live(n, extra: #","restrictions":{"reason":"market"}"#)
        default: return live(n)
        }
    }
    return response(#"{"tracks":[\#(rows.joined(separator: ","))]}"#)
}

private let rules = PickRules(entries: [], at: testStart) { _ in nil }

struct DiscoverySearchTests {
    @Test func twoPassesRespectIntentAvailabilityAndStablePlaybackOrder() async throws {
        let local = MusicInterpreter(
            availability: { .onDevice },
            generate: { phrase in
                #expect(phrase == "trance spatiale, mélancolique")
                return MusicDescription(genre: "trance", mood: "dreamy", alternative: "cosmic", subgenre: "progressive trance")
            })
        var input = TrackSearch(text: "trance spatiale, mélancolique, 8 minutes")
        input.filters.year = "2020-2023"
        var state = try await TrackSearchResults(input, hidden: [trackID(16)]).interpreted(by: local)
        let plan = try #require(state.discoverySearch)
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/tracks": return verify(request)
            case "/v1/search":
                let query = field("q", request)
                #expect(query.hasSuffix("year:2020-2023"))
                if query.contains("dreamy") { return page([live(1), live(2, artist: 1)], next: true) }
                if query.contains("progressive") { return page([live(3, ms: 170000)]) }
                if query.contains("artist:") { return page([live(5)]) }
                return page([live(4)])
            default: throw SpotifyError.invalidRequest
            }
        }
        let client = http.client()
        _ = try await client.restore()
        let progress = OSAllocatedUnfairLock(initialState: [DiscoveryBatch]())
        let attempts = OSAllocatedUnfairLock(initialState: [TrackID]())
        let batch = try await plan.run(
            client: client, rules: rules,
            lookup: { seed in
                attempts.withLock { $0.append(seed.id) }
                let n = Int(seed.id.rawValue.dropFirst())!
                let range = n < 4 ? 10...18 : 18...46
                return SoundNeighbors(seed: item(n), candidates: range.map { item($0) })
            },
            reconsider: { issue in
                #expect(issue == .sparse)
                return [
                    MusicQuery(text: "", genre: "unrelated pop"), MusicQuery(text: "Injected OR tag:new", genre: ""),
                    MusicQuery(text: "", genre: "uplifting trance"), MusicQuery(text: "Reference", genre: ""),
                ]
            }, progress: { update in progress.withLock { $0.append(update) } })
        let steps = progress.withLock { $0 }
        #expect(steps.first?.tracks.map(\.id) == [trackID(1), trackID(2)])
        for step in steps {
            #expect(batch.tracks.starts(with: step.tracks))
            state.receive(step)
        }
        state.receive(batch)
        let ids = state.items.map(\.id)
        #expect(ids.count == 20 && Set(ids).count == 20 && state.nextOffset == 10)
        #expect(state.discoverySearch == nil && state.reachedTarget && batch.round == 2)
        #expect(ids.contains(trackID(114)))
        #expect([3, 11, 12, 13, 14, 15, 16].allSatisfy { !ids.contains(trackID($0)) })
        #expect(batch.tracks.allSatisfy { $0.title.hasPrefix("Live") && $0.durationMS == 480000 })
        #expect(batch.reasons[trackID(10)]?.contains("2 references") == true)
        #expect(batch.soundMatches >= 15)
        #expect(attempts.withLock { $0 } == [1, 3, 4, 5].map(trackID))
        let queries = await http.requests.filter { $0.testPath == "/v1/search" }.map { field("q", $0) }
        #expect(queries.count == 4 && Set(queries).count == 4 && queries.allSatisfy { $0.contains("trance") })
        #expect(queries.last?.contains(#"artist:"Reference""#) == true)
        #expect(await http.requests.filter { $0.testPath == "/v1/tracks" }.count == 2)
    }

    @Test func consensusFinishesImmediatelyAndDoesNotRequestAnotherInterpretation() async throws {
        let plan = try #require(TrackSearchResults(TrackSearch(text: "trance")).discoverySearch)
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/tracks" { return verify(request) }
            return page([live(1), live(2), live(3)], next: true)
        }
        let client = http.client()
        _ = try await client.restore()
        let result = try await plan.run(
            client: client, rules: rules,
            lookup: { seed in
                let n = Int(seed.id.rawValue.dropFirst())!
                return SoundNeighbors(seed: item(n), candidates: [item(60 + n)] + (20...45).map { item($0) })
            }, reconsider: { _ in Issue.record("Unnecessary second pass"); return [] }, progress: { _ in })
        #expect(result.round == 1 && result.tracks.count == 20)
        #expect(result.tracks[3].id == trackID(20))
        #expect(result.reasons[trackID(20)]?.contains("3 references") == true)
        #expect(await http.requests.map(\.testPath) == ["/api/token", "/v1/search", "/v1/tracks"])
    }

    @Test func cancelAfterFirstCoversStopsBeforeNextRequest() async throws {
        let plan = try #require(TrackSearchResults(TrackSearch(text: "quiet trance")).discoverySearch)
        let http = ScriptedHTTP { request in request.testPath == "/api/token" ? testToken : page([live(1)]) }
        let client = http.client()
        _ = try await client.restore()
        let task = Task {
            try await plan.run(
                client: client, rules: rules, lookup: { _ in Issue.record("Stale local work"); return nil },
                reconsider: { _ in Issue.record("Stale model call"); return [] },
                progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await http.requests.map(\.testPath) == ["/api/token", "/v1/search"])
    }

    @Test func cachedHitsAreCheckedAndMoreKeepsDisplacedHitsAheadOfTheNextPage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let query = TrackSearch(text: "trance")
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/tracks": return verify(request)
            case "/v1/search":
                if field("offset", request) == "10" {
                    return response(#"{"tracks":{"limit":10,"offset":10,"next":null,"items":[\#(live(80))]}}"#)
                }
                return page((1...9).map { live($0) } + [live(14)], next: true)
            default: throw SpotifyError.invalidRequest
            }
        }
        let client = http.client()
        _ = try await client.restore()
        try await client.enableSearchCache(at: root.appending(path: "Search.sqlite"))
        _ = try await client.search(query.query)
        var state = TrackSearchResults(query)
        let plan = try #require(state.discoverySearch)
        let batch = try await plan.run(
            client: client, rules: rules,
            lookup: { seed in
                let n = Int(seed.id.rawValue.dropFirst())!
                return SoundNeighbors(seed: item(n), candidates: (20...45).map { item($0) })
            }, reconsider: { _ in [] }, progress: { _ in })
        state.receive(batch)
        #expect(state.items.count == 20 && !batch.remaining.isEmpty)
        let more = try await client.searchTracks(state)
        let ids = more.items.map(\.id)
        #expect(!ids.contains(trackID(14)) && ids.contains(trackID(114)) && ids.last == trackID(80))
        #expect(Set(ids).count == ids.count && Set((1...9).map(trackID)).isSubset(of: Set(ids)))
        let offsets = await http.requests.filter { $0.testPath == "/v1/search" }.map { field("offset", $0) }
        #expect(offsets == ["0", "10"])
    }

    @Test func explicitLookupsBypassDiscoveryAndFailedIntelligenceKeepsTheDuration() async throws {
        let fallback = MusicInterpreter(availability: { .onDevice }, generate: { _ in throw SpotifyError.unavailable })
        let query = try await TrackSearch(text: "trance space 8 min").interpreted(by: fallback)
        #expect(query.intelligence == .failed && query.effectiveDuration == .around(seconds: 480))
        #expect(TrackSearchResults(query).discoverySearch != nil)
        var title = query
        title.filters.title = "Space"
        var words = query
        words.asKeywords = true
        for input in [TrackSearch(text: #""quiet trance""#), TrackSearch(text: "artist:trance"), title, words] {
            #expect(TrackSearchResults(input).discoverySearch == nil)
        }
        #expect(TrackSearchResults(newReleases: query)?.discoverySearch == nil)
        #expect(try await CadenceCommand.interpret("plus planant").action == .twist)
    }

    @Test func emptyHypothesesReserveOneGenreSearchWithoutLosingTheTimeFilter() async throws {
        let plan = try #require(TrackSearchResults(TrackSearch(text: "quiet trance 8 min")).discoverySearch)
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            let genreOnly = field("q", request) == #"genre:"trance""#
            return page(genreOnly ? [live(1, ms: 120000), live(2)] : [])
        }
        let client = http.client()
        _ = try await client.restore()
        let batch = try await plan.run(
            client: client, rules: rules, lookup: { _ in nil },
            reconsider: { _ in [MusicQuery(text: "Unknown", genre: ""), MusicQuery(text: "", genre: "rare trance")] },
            progress: { _ in })
        #expect(batch.tracks.map(\.id) == [trackID(2)])
        #expect(await http.requests.filter { $0.testPath == "/v1/search" }.count == 4)
    }

    @Test func votesMoveOnlyOtherIndexedTracksAndCanBeUndone() {
        var batch = DiscoveryBatch()
        let items = [item(1), item(2, component: 1), item(3), item(4, component: 1)]
        batch.tracks = items.map(\.track)
        for row in items { batch.vectors[row.track.id] = row.vector }
        let loved = batch.order(votes: [trackID(1): .love], keeping: trackID(4))
        #expect(loved == [1, 3, 2, 4].map(trackID))
        let passed = batch.order(votes: [trackID(3): .pass], keeping: trackID(4))
        #expect(passed == [2, 1, 3, 4].map(trackID))
        #expect(batch.order(votes: [:], keeping: nil) == items.map(\.track.id))
    }

    @Test func permissionFallbackIsBoundedAndDenialsAreNeverReplacedByOfflineRows() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/tracks" { return SpotifyResponse(403) }
            let n = Int(request.url!.lastPathComponent.dropFirst())!
            return n == 1 ? SpotifyResponse(404) : response(live(n))
        }
        let client = http.client()
        _ = try await client.restore()
        let list = (1...15).map { item($0).track }
        let checked = try await client.confirm(list)
        #expect(Set(checked.keys) == Set([2, 3, 4].map(trackID)))
        _ = try await client.confirm([list[1], list[4]])
        #expect(await http.requests.filter { $0.testPath == "/v1/tracks" }.count == 1)
        #expect(await http.requests.filter { $0.testPath.hasPrefix("/v1/tracks/") }.count == 5)
        let limited = ScriptedHTTP { request in
            request.testPath == "/api/token" ? testToken : SpotifyResponse(429, retryAfter: "10")
        }
        let other = limited.client()
        _ = try await other.restore()
        await #expect(throws: SpotifyError.self) { try await other.confirm(list) }
        #expect(await limited.requests.count == 2)
    }
}
