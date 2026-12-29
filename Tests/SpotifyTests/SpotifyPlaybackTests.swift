import Domain
import Foundation
import Testing

@testable import Spotify

struct SpotifyPlaybackTests {
    @Test func selectedSuffixUsesOneTargetedRequestWithNoOffsetOrQueueChanges() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/me/player/devices" { return testDevices }
            return SpotifyResponse(204)
        }
        let client = http.client()
        _ = try await client.restore()
        let devices = try await client.devices()
        #expect(devices.map(\.canPlay) == [true, false, false])
        let adapter = WebPlayback(client: client, device: devices[0])
        let second = TrackID(String(repeating: "2", count: 22))!
        let last = TrackID(String(repeating: "3", count: 22))!
        try await adapter.playSelection([testID, second, last], startAt: 1)
        let history = await http.requests
        #expect(history.count == 3)
        let play = try #require(history.last)
        #expect(play.testPath == "/v1/me/player/play")
        #expect(play.httpMethod == "PUT")
        #expect(play.url?.query(percentEncoded: true) == "device_id=abc%2Bdef")
        let payload = try JSONDecoder().decode([String: [String]].self, from: #require(play.httpBody))
        #expect(payload == ["uris": [second.uri, last.uri]])

        let invalid = TrackID("CadenceDemo" + String(repeating: "1", count: 11))!
        await #expect(throws: SpotifyError.demo) { try await adapter.playTrack(invalid) }
        await #expect(throws: SpotifyError.demo) { try await client.search(invalid.uri) }
        await #expect(throws: SpotifyError.invalidRequest) { try await client.playlistItems(invalid.rawValue) }
        await #expect(throws: SpotifyError.invalidRequest) { try await adapter.playSelection([], startAt: 0) }
        await #expect(throws: SpotifyError.selectionLimit) {
            try await adapter.playSelection(Array(repeating: testID, count: WebPlayback.selectionLimit + 1), startAt: 0)
        }
        await #expect(throws: SpotifyError.restricted) {
            try await WebPlayback(client: client, device: devices[1]).playTrack(testID)
        }
        await #expect(throws: SpotifyError.deviceLost) {
            try await WebPlayback(client: client, device: devices[2]).playTrack(testID)
        }
        try await client.disconnect()
        await #expect(throws: SpotifyError.deviceLost) { try await adapter.playTrack(testID) }
        #expect(await http.requests.count == 3)
    }

    @Test(arguments: [404, 403, 429, 502, 0])
    func deviceLossAndAmbiguousWritesNeverRouteAgain(status: Int) async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/me/player/devices" { return testDevices }
            if status == 0 { throw URLError(.networkConnectionLost) }
            return SpotifyResponse(status, retryAfter: "30")
        }
        let client = http.client()
        _ = try await client.restore()
        let adapter = try await WebPlayback(client: client, device: client.devices()[0])
        let expected: SpotifyError =
            switch status {
            case 404: .deviceLost
            case 403: .restricted
            case 429: .rateLimited(until: testStart.addingTimeInterval(30), quota: false)
            default: .uncertainPlayback
            }
        await #expect(throws: expected) { try await adapter.playTrack(testID) }
        let history = await http.requests
        #expect(history.map(\.testPath) == ["/api/token", "/v1/me/player/devices", "/v1/me/player/play"])
    }

    @Test func transportReadsObservedStateAndQueueOnlyOnRequest() async throws {
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/me/player/devices": return testDevices
            case "/v1/me/player":
                return response(
                    """
                    {"item":\(testTrack),"is_playing":true,"shuffle_state":true,
                     "device":{"id":"abc+def","name":"Computer","is_active":true,"is_restricted":false}}
                    """)
            case "/v1/me/player/queue": return response(#"{"queue":[null,\#(testTrack),{"type":"episode"},\#(testTrack)]}"#)
            default: return SpotifyResponse(204)
            }
        }
        let client = http.client()
        _ = try await client.restore()
        let adapter = try await WebPlayback(client: client, device: client.devices()[0])
        let observed = try await adapter.observedState()
        #expect(observed.deviceName == "Computer")
        #expect(observed.track?.id == testID)
        #expect(observed.shuffle == true && observed.isPlaying)
        try await adapter.toggle()
        try await adapter.previous()
        try await adapter.next()
        let commands = await http.requests.filter {
            ["PUT", "POST"].contains($0.httpMethod) && $0.testPath != "/api/token"
        }
        #expect(commands.map(\.testPath) == ["/v1/me/player/pause", "/v1/me/player/previous", "/v1/me/player/next"])
        #expect(commands.map(\.httpMethod) == ["PUT", "POST", "POST"])
        #expect(commands.allSatisfy { $0.url?.query(percentEncoded: true) == "device_id=abc%2Bdef" })
        #expect(await !http.requests.contains(where: { $0.testPath.hasSuffix("/queue") }))
        #expect(try await client.queue().map(\.id) == [testID, testID])
    }

    @Test func otherActiveDeviceDoesNotReceiveCommand() async throws {
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/me/player/devices": return testDevices
            default:
                return response(
                    """
                    {"item":null,"is_playing":true,
                     "device":{"id":"another","name":"Other","is_active":true,"is_restricted":false}}
                    """)
            }
        }
        let client = http.client()
        _ = try await client.restore()
        let adapter = try await WebPlayback(client: client, device: client.devices()[0])
        await #expect(throws: SpotifyError.otherDevice) { try await adapter.toggle() }
        #expect(await http.requests.count == 3)
    }

    @Test func searchEncodesValuesAndEnforcesPersonalPaginationLimit() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            #expect(request.testPath == "/v1/search")
            #expect(request.url?.host == "api.spotify.com")
            let query = try #require(request.url?.query(percentEncoded: true))
            #expect(query.contains("type=track"))
            #expect(query.contains("limit=10"))
            #expect(query.contains("q=synthetic%2B%26%20terms"))
            let final = query.contains("offset=990")
            return response(
                """
                {"tracks":{"items":[\(testTrack)],"next":"https://example.invalid/",
                           "offset":\(final ? 990 : 0),"limit":10}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        let first = try await client.search("synthetic+& terms")
        #expect(first.items.first?.artist == "Example")
        #expect(first.nextOffset == 10)
        let end = try await client.search("synthetic+& terms", offset: 990)
        #expect(end.nextOffset == nil)
        await #expect(throws: SpotifyError.invalidRequest) { try await client.search("   ") }
        await #expect(throws: SpotifyError.invalidRequest) { try await client.search("anything", offset: 991) }
        #expect(await http.requests.count == 3)
    }

    @Test func currentPlaylistPayloadSkipsUnusableItemsWithoutDroppingGoodRows() async throws {
        let playlistID = String(repeating: "y", count: 22)
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/me/playlists":
                return response(
                    """
                    {"offset":0,"limit":50,"next":null,"items":[null,{"id":"\(playlistID)","name":"Test list"}]}
                    """)
            case "/v1/playlists/\(playlistID)/items":
                return response(
                    """
                    {"offset":0,"limit":100,"next":null,"items":[
                        null,{"item":null},{"is_local":true,"item":\(testTrack)},
                        {"item":{"type":"episode"}},{"item":{"type":"track","id":null}},
                        {"item":{"type":"track","is_playable":false,"id":"\(testID.rawValue)","name":"Restricted"}},
                        {"item":{"type":"track","id":"\(testID.rawValue)","name":"Blocked","restrictions":{"reason":"market"}}},
                        {"item":\(testTrack)}]}
                    """)
            case "/v1/me/tracks":
                return response(
                    """
                    {"offset":0,"limit":50,"next":null,"items":[{"track":null},{"track":\(testTrack)}]}
                    """)
            default: throw SpotifyError.invalidRequest
            }
        }
        let client = http.client()
        _ = try await client.restore()
        let playlists = try await client.playlists()
        #expect(playlists.skipped == 1)
        let list = try #require(playlists.items.first)
        #expect(list.url.absoluteString == "https://open.spotify.com/playlist/" + playlistID)
        let page = try await client.playlistItems(list.id)
        #expect(page.skipped == 7)
        #expect(page.items.map(\.id) == [testID])
        let saved = try await client.savedTracks()
        #expect(saved.items == page.items)
        #expect(saved.skipped == 1)
        await #expect(throws: SpotifyError.invalidRequest) { try await client.playlistItems("../other") }
        #expect(await http.requests.count == 4)
    }
}

@Test func trackColumnsFollowTheCurrentSourceAndUseMilliseconds() async throws {
    let metadata = """
        {"id":"\(testID.rawValue)","type":"track","name":"Glass Harbor","duration_ms":187999,
         "track_number":4,"explicit":true,"album":{"name":"Sample Album","release_date":"2023-09"}}
        """
    let service = ScriptedHTTP { request in
        let payload: String
        switch request.testPath {
        case "/api/token": return testToken
        case "/v1/me/tracks":
            payload = """
                {"items":[{"track":\(metadata),"added_at":"2026-10-11T00:00:00Z"},{"track":\(testTrack)}],
                "offset":0,"limit":50,"next":null}
                """
        case "/v1/tracks":
            #expect(request.url?.query == "ids=\(testID.rawValue)")
            payload = #"{"tracks":[null,\#(metadata)]}"#
        default:
            payload = """
                {"items":[{"item":\(metadata),"added_at":"2026-12-01T12:56:00.000Z"}],
                 "limit":100,"offset":0,"next":null}
                """
        }
        return response(payload)
    }
    let client = service.client()
    _ = try await client.restore()
    let saved = try await client.savedTracks()
    try #require(saved.items.count == 2)
    let track = saved.items[0]
    #expect(track.album == "Sample Album")
    #expect(track.releaseYear == 2023)
    #expect(track.trackNumber == 4)
    #expect(track.explicit == true)
    #expect(track.durationText == "3:07")
    #expect(track.sourceAddedAt?.ISO8601Format() == "2026-10-11T00:00:00Z")
    #expect(saved.items[1].durationText == nil)
    #expect(saved.items[1].sourceAddedAt == nil)
    let playlist = try await client.playlistItems(String(repeating: "y", count: 22))
    #expect(playlist.items.first?.sourceAddedAt?.ISO8601Format() == "2026-12-01T12:56:00Z")
    let details = try await client.trackDetails([testID])
    #expect(details.count == 1)
    #expect(details.first?.durationText == track.durationText)
    #expect(details.first?.sourceAddedAt == nil)
    #expect(TrackInfo(id: testID, title: "", durationMS: 3_658_000).durationText == "1:00:58")
    await #expect(throws: SpotifyError.invalidRequest) {
        try await client.trackDetails(Array(repeating: testID, count: 101))
    }
    await #expect(throws: SpotifyError.demo) {
        try await client.trackDetails([TrackID("CadenceDemo00000000004")!])
    }
    #expect(await service.requests.count == 4)
}
