import Domain
import Foundation
import Testing

@testable import Spotify

struct ListeningControlTests {
    @Test func seekAndEnqueueSendOneCommandToTheSelectedDevice() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/me/player/devices" { return testDevices }
            return SpotifyResponse(204)
        }
        let client = http.client()
        _ = try await client.restore()
        let devices = try await client.devices()
        let player: any PlaybackController = WebPlayback(client: client, device: devices[0])
        #expect(player.capabilities.canSeek && player.capabilities.canQueue)
        try await player.seek(toMS: 12_345)
        try await player.seek(toMS: 0)
        try await player.enqueue(testID)
        await #expect(throws: SpotifyError.invalidRequest) { try await player.seek(toMS: -1) }
        await #expect(throws: SpotifyError.invalidRequest) { try await player.seek(toMS: .max) }
        await #expect(throws: SpotifyError.demo) { try await player.enqueue(TrackID("CadenceDemo00000000000")!) }
        await #expect(throws: SpotifyError.restricted) {
            try await WebPlayback(client: client, device: devices[1]).enqueue(testID)
        }
        try await client.disconnect()
        await #expect(throws: SpotifyError.deviceLost) { try await player.seek(toMS: 200) }
        let commands = await http.requests.dropFirst(2)
        #expect(commands.map(\.testPath) == ["/v1/me/player/seek", "/v1/me/player/seek", "/v1/me/player/queue"])
        #expect(commands.map(\.httpMethod) == ["PUT", "PUT", "POST"])
        #expect(commands.allSatisfy { $0.httpBody == nil })
        #expect(
            commands.map { $0.url?.query(percentEncoded: true) } == [
                "device_id=abc%2Bdef&position_ms=12345", "device_id=abc%2Bdef&position_ms=1",
                "device_id=abc%2Bdef&uri=spotify%3Atrack%3A\(testID.rawValue)",
            ])
    }

    @Test func ambiguousQueueWriteIsNotRepeated() async throws {
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/me/player/devices" { return testDevices }
            return SpotifyResponse(502)
        }
        let client = http.client()
        _ = try await client.restore()
        let player = try await WebPlayback(client: client, device: client.devices()[0])
        await #expect(throws: SpotifyError.uncertainPlayback) { try await player.enqueue(testID) }
        #expect(await http.requests.map(\.testPath) == ["/api/token", "/v1/me/player/devices", "/v1/me/player/queue"])
    }

    @Test func progressAndSafeArtworkComeFromObservedMetadata() async throws {
        let images = """
            [{"url":"https://untrusted.example/cover"},{"url":"https://i.scdn.co/full"},
             {"url":"https://image.spotifycdn.com/thumb"},{"url":"http://i.scdn.co/unsafe"},
             {"url":"https://user@i.scdn.co/cover"},{"url":"https://i.scdn.co:4321/cover"}]
            """
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token": return testToken
            case "/v1/me/player/devices": return testDevices
            case "/v1/me/player":
                return response(
                    """
                    {"item":{"type":"track","id":"\(testID.rawValue)","name":"Track","duration_ms":240000,
                     "artists":[{"name":"Artist, One"},{"name":"Guest"}],
                     "album":{"images":\(images)}},"is_playing":false,"progress_ms":36604,
                     "device":{"id":"abc+def","name":"Computer","is_active":true,"is_restricted":false}}
                    """)
            case "/v1/me/playlists":
                return response(
                    """
                    {"items":[{"id":"\(testID.rawValue)","name":"Set","images":\(images)}],
                     "offset":0,"limit":50,"next":null}
                    """)
            default: throw SpotifyError.invalidRequest
            }
        }
        let client = http.client()
        _ = try await client.restore()
        let player = try await WebPlayback(client: client, device: client.devices()[0])
        let state = try await player.observedState()
        #expect(state.progressMS == 36_604)
        #expect(state.track?.primaryArtist == "Artist, One")
        #expect(state.track?.artist == "Artist, One, Guest")
        #expect(state.track?.artwork?.absoluteString == "https://i.scdn.co/full")
        #expect(state.track?.thumbnail?.absoluteString == "https://image.spotifycdn.com/thumb")
        #expect(PlaybackState(track: state.track, progressMS: -1).progressMS == nil)
        #expect(PlaybackState(track: state.track, progressMS: 250_000).progressMS == 240_000)
        let playlists = try await client.playlists()
        #expect(playlists.items.first?.artwork == state.track?.artwork)
        #expect(await http.requests.dropFirst().allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func desktopSeeksInSecondsAndHasNoQueueCommand() async throws {
        struct Recorder: DesktopEvents {
            let command: Confirmation
            func send(_ action: DesktopCommand) throws {
                #expect(action == .seek(seconds: 12.345))
                command()
            }
            func observe() throws -> PlaybackState { throw DesktopError.unavailable }
        }
        try await confirmation("one Desktop seek") { command in
            let player: any PlaybackController = DesktopPlayback(events: Recorder(command: command))
            #expect(player.capabilities.canSeek && !player.capabilities.canQueue)
            try await player.seek(toMS: 12_345)
            await #expect(throws: SpotifyError.invalidRequest) { try await player.seek(toMS: -1) }
            await #expect(throws: SpotifyError.unsupportedControl) { try await player.enqueue(testID) }
        }
    }
}
