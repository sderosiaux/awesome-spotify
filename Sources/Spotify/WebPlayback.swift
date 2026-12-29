import Domain
import Foundation

private struct DeviceDTO: Decodable {
    let id: String?
    let name: String
    let isActive: Bool
    let isRestricted: Bool
}

private struct DevicesDTO: Decodable { let devices: [DeviceDTO] }
private struct QueueDTO: Decodable { let queue: [TrackDTO?] }
private struct PlayerDTO: Decodable {
    let device: DeviceDTO
    let isPlaying: Bool
    let shuffleState: Bool?
    let progressMs: Int?
    let item: TrackDTO?
}

extension SpotifyClient {
    public func devices() async throws -> [SpotifyDevice] {
        let data = try await api(.devices, "/me/player/devices")
        return try data.spotifyDecoded(DevicesDTO.self).devices.map {
            SpotifyDevice(
                id: $0.id, name: $0.name, isActive: $0.isActive, isRestricted: $0.isRestricted, session: sessionID)
        }
    }

    public func queue() async throws -> [TrackInfo] {
        let data = try await api(.queue, "/me/player/queue")
        return try data.spotifyDecoded(QueueDTO.self).queue.compactMap { $0?.track }
    }

    private func deviceID(_ device: SpotifyDevice) throws -> String {
        guard device.session == sessionID, let id = device.id, !id.isEmpty else { throw SpotifyError.deviceLost }
        guard !device.isRestricted else { throw SpotifyError.restricted }
        return id
    }

    fileprivate func currentState(on device: SpotifyDevice) async throws -> PlaybackState {
        let target = try deviceID(device)
        let data = try await api(.player, "/me/player")
        if data.isEmpty { return PlaybackState(deviceName: device.name) }
        let state = try data.spotifyDecoded(PlayerDTO.self)
        guard state.device.id == target else { throw SpotifyError.otherDevice }
        guard !state.device.isRestricted else { throw SpotifyError.restricted }
        return PlaybackState(
            track: state.item?.track, isPlaying: state.isPlaying, deviceName: state.device.name,
            shuffle: state.shuffleState, progressMS: state.progressMs
        )
    }

    fileprivate enum Command: String {
        case play, pause, next, previous, seek, queue
        var method: String {
            switch self {
            case .play, .pause, .seek: "PUT"
            case .next, .previous, .queue: "POST"
            }
        }
    }

    fileprivate func command(
        _ command: Command, on device: SpotifyDevice, fields: [String: String] = [:], body: Data? = nil
    ) async throws {
        var parameters = fields
        parameters["device_id"] = try deviceID(device)
        _ = try await api(
            .player, "/me/player/\(command.rawValue)", method: command.method, fields: parameters, body: body
        )
    }
}

public struct WebPlayback: PlaybackController {
    // The Personal playback schema has no maxItems. Limit each user-approved snapshot locally.
    public static let selectionLimit = 100
    public let capabilities = PlaybackCapabilities(
        selectionLimit: selectionLimit, liveQueue: true, canSeek: true, canQueue: true)
    private let client: SpotifyClient
    private let device: SpotifyDevice

    public init(client: SpotifyClient, device: SpotifyDevice) {
        self.client = client
        self.device = device
    }

    public func observedState() async throws -> PlaybackState {
        try await client.currentState(on: device)
    }

    public func playTrack(_ id: TrackID) async throws {
        try await playTrack(id, positionMS: 0)
    }

    public func playTrack(_ id: TrackID, positionMS: Int) async throws {
        guard !id.isDemo else { throw SpotifyError.demo }
        guard (0...Int(Int32.max)).contains(positionMS) else { throw SpotifyError.invalidRequest }
        try await start([id.uri], positionMS: positionMS)
    }

    public func playSelection(_ ids: [TrackID], startAt index: Int) async throws {
        guard ids.indices.contains(index) else { throw SpotifyError.invalidRequest }
        guard ids.count - index <= Self.selectionLimit else { throw SpotifyError.selectionLimit }
        guard !ids.contains(where: \.isDemo) else { throw SpotifyError.demo }
        try await start(ids[index...].map(\.uri), positionMS: 0)
    }

    // Send one command. A second seek can land on a different track during rapid browsing.
    private func start(_ uris: [String], positionMS: Int) async throws {
        struct Start: Encodable {
            let uris: [String]
            let position_ms: Int?
        }
        let payload = try JSONEncoder().encode(Start(uris: uris, position_ms: positionMS == 0 ? nil : positionMS))
        try await client.command(.play, on: device, body: payload)
    }

    public func toggle() async throws {
        let observed = try await observedState()
        try await client.command(observed.isPlaying ? .pause : .play, on: device)
    }

    public func previous() async throws { try await client.command(.previous, on: device) }
    public func next() async throws { try await client.command(.next, on: device) }

    public func seek(toMS position: Int) async throws {
        guard (0...Int(Int32.max)).contains(position) else { throw SpotifyError.invalidRequest }
        // Spotify requires a positive millisecond position, including for a seek to the start.
        try await client.command(.seek, on: device, fields: ["position_ms": String(max(1, position))])
    }

    public func enqueue(_ id: TrackID) async throws {
        guard !id.isDemo else { throw SpotifyError.demo }
        try await client.command(.queue, on: device, fields: ["uri": id.uri])
    }
}
