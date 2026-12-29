import Domain
import Foundation
import Testing

@testable import Spotify

private let artistID = String(repeating: "A", count: 22)
private let albumID = String(repeating: "B", count: 22)
private let albumJSON = """
    {"id":"\(albumID)","name":"Night Tide","artists":[{"name":"Album artist"}],"total_tracks":76,
     "release_date":"2026-04-30","images":[{"url":"https://i.scdn.co/image/large"},{"url":"https://i.scdn.co/image/small"}]}
    """

extension URLRequest {
    fileprivate func field(_ key: String) -> String? {
        guard let url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == key }?.value
    }
}

struct AlbumDiscoveryTests {
    @Test func tagsOnlySearchAlbumsAndPreserveKeywordsAndOffsets() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            #expect(request.testPath == "/v1/search" && request.httpMethod == "GET")
            #expect(request.field("limit") == "10" && request.field("type") == "album")
            let offset = try #require(request.field("offset").flatMap(Int.init))
            #expect(request.field("q") == (offset == 0 ? "tag:new" : "Sea & Sun tag:hipster"))
            return response(
                """
                {"albums":{"offset":\(offset),"limit":10,"next":"next","items":[null,{"name":"Bad","id":"bad"},\(albumJSON)]}}
                """)
        }
        let client = http.client()
        _ = try await client.restore()
        let page = try await client.albums(.newReleases)
        #expect(page.items.map(\.name) == ["Night Tide"] && page.nextOffset == 10 && page.skipped == 2)
        let rare = try await client.albums(.hiddenGems, text: " Sea &  Sun ", offset: 990)
        #expect(rare.nextOffset == nil && rare.items.first?.year == 2026)
        #expect(rare.items.first?.url.absoluteString == "https://open.spotify.com/album/" + albumID)
        await #expect(throws: SpotifyError.invalidRequest) { try await client.albums(.newReleases, offset: 991) }
        #expect(await http.requests.count == 3)
    }

    @Test func appearancesUseArtistIDsAndNeverPlayUnrelatedCompilationTracks() async throws {
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/search":
                #expect(request.field("type") == "artist" && request.field("q") == "Sol")
                return response(
                    """
                    {"artists":{"items":[{"name":"Invalid","id":"x"},{"id":"\(artistID)","name":"Sol"}],
                      "limit":10,"offset":0,"next":null}}
                    """)
            case "/v1/artists/\(artistID)/albums":
                #expect(request.field("include_groups") == "appears_on")
                #expect(request.field("offset") == "10" && request.field("limit") == "10")
                return response(
                    """
                    {"items":[\(albumJSON)],"offset":10,"limit":10,"next":null}
                    """)
            case "/v1/albums/\(albumID)/tracks":
                #expect(request.field("limit") == "50")
                if request.field("offset") == "0" {
                    return response(
                        """
                        {"offset":0,"limit":50,"next":"next","items":[\(testTrack),
                         {"type":"track","name":"Namesake","id":"\(testID.rawValue)","artists":[{"name":"Sol","id":"\(albumID)"}]}]}
                        """)
                }
                #expect(request.field("offset") == "50")
                return response(
                    """
                    {"offset":50,"limit":50,"next":null,"items":[null,{"type":"track","name":"Sol mix",
                     "id":"\(testID.rawValue)","artists":[{"name":"Wave"},{"name":"Sol","id":"\(artistID)"}],
                     "duration_ms":481123,"track_number":55},
                    {"type":"track","id":"\(testID.rawValue)","name":"Blocked","is_playable":false,
                     "artists":[{"name":"Sol","id":"\(artistID)"}]}]}
                    """)
            default: throw SpotifyError.invalidRequest
            }
        }
        let client = http.client()
        _ = try await client.restore()
        let artists = try await client.artists("Sol")
        let artist = try #require(artists.items.first)
        let releases = try await client.appearances(of: artist, offset: 10)
        let album = try #require(releases.items.first)
        let first = try await client.albumTracks(album, featuring: artist)
        #expect(first.items.isEmpty && first.nextOffset == 50)
        let last = try await client.albumTracks(album, featuring: artist, offset: 50)
        #expect(last.items.count == 1 && last.nextOffset == nil)
        let track = try #require(last.items.first)
        #expect(track.artist == "Wave, Sol" && track.trackNumber == 55 && track.durationMS == 481123)
        #expect(track.album == "Night Tide" && track.releaseYear == 2026)
        #expect(track.artwork?.lastPathComponent == "large" && track.thumbnail?.lastPathComponent == "small")
        #expect(try await client.albumTracks(album).items.count == 2)
        #expect(SpotifyArtist(ArtistCredit(id: "CadenceDemo00000000000", name: "Demo")) == nil)
    }

    @Test func startAtUsesOneDeviceTargetedPlayAndNeverSeeksAfterwards() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/me/player/devices" { return testDevices }
            return SpotifyResponse(204)
        }
        let client = http.client()
        _ = try await client.restore()
        let adapter: any PlaybackController = try await WebPlayback(client: client, device: client.devices()[0])
        try await adapter.playTrack(testID, positionMS: 120_000)
        try await adapter.playTrack(testID, positionMS: 73_000)
        try await adapter.playTrack(testID)
        await #expect(throws: SpotifyError.invalidRequest) { try await adapter.playTrack(testID, positionMS: -1) }
        await #expect(throws: SpotifyError.invalidRequest) { try await adapter.playTrack(testID, positionMS: Int.max) }
        let calls = await http.requests.dropFirst(2)
        #expect(calls.count == 3)
        for (call, position) in zip(calls, [120_000, 73_000, nil]) {
            #expect(call.testPath == "/v1/me/player/play" && call.httpMethod == "PUT")
            #expect(call.field("device_id") == "abc+def")
            let data = try #require(call.httpBody)
            let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(payload["position_ms"] as? Int == position)
            #expect(payload["uris"] as? [String] == [testID.uri])
            #expect(payload["offset"] == nil)
        }
    }
}
