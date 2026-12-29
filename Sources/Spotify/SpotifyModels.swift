import Foundation

public enum SpotifyFeature: String, CaseIterable, Codable, Sendable {
    case saved, playlists, playback

    var scopes: [String] {
        switch self {
        case .saved: ["user-library-read"]
        case .playlists: ["playlist-read-private", "playlist-read-collaborative"]
        case .playback: ["user-read-playback-state", "user-modify-playback-state"]
        }
    }
}

public struct SpotifyConnection: Codable, Hashable, Sendable {
    public let clientID: String
    public let port: UInt16
    public let features: Set<SpotifyFeature>
    public let accountID: String
}

public struct SpotifyPage<Item: Hashable & Sendable>: Hashable, Sendable {
    public let items: [Item]
    public let nextOffset: Int?
    public let skipped: Int
}

extension SpotifyPage: Codable where Item: Codable {}

public enum AlbumTag: String, Sendable {
    case newReleases = "tag:new"
    case hiddenGems = "tag:hipster"
}

public struct SpotifyArtist: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let artwork: URL?
    public var url: URL { URL(string: "https://open.spotify.com/artist/" + id)! }

    public init?(_ credit: ArtistCredit, artwork: URL? = nil) {
        guard let id = credit.id, validCatalogID(id), !credit.name.isEmpty else { return nil }
        self.id = id
        self.name = credit.name
        self.artwork = artwork
    }
}

public struct SpotifyAlbum: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let artists: [ArtistCredit]
    public let artwork: URL?
    public let thumbnail: URL?
    public let releaseDate: String?
    public let totalTracks: Int?
    public var url: URL { URL(string: "https://open.spotify.com/album/" + id)! }
    public var year: Int? {
        releaseDate?.split(separator: "-").first.flatMap { $0.count == 4 ? Int($0) : nil }
    }
}

public struct SpotifyPlaylist: Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let url: URL
    public let artwork: URL?

    public init(id: String, name: String, url: URL, artwork: URL? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.artwork = artwork
    }
}

public struct SpotifyDevice: Hashable, Sendable, Identifiable {
    public let id: String?
    public let name: String
    public let isActive: Bool
    public let isRestricted: Bool
    public var canPlay: Bool { !isRestricted && id?.isEmpty == false }

    // A stale picker or mini-player must not address a device after reconnect.
    let session: UUID
}

public enum SpotifyError: LocalizedError, Equatable, Sendable {
    case invalidClient, portInUse, invalidPort, browser, listener, timeout, denied
    case invalidCallback, differentAccount, connecting, keychain, reauthorize
    case restricted, deviceLost, otherDevice, disabled, unavailable, invalidRequest
    case malformedResponse, network, uncertainPlayback, selectionLimit, demo, unsupportedControl
    case rateLimited(until: Date, quota: Bool)
    case http(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidClient: "Check the public Client ID and redirect URI in the Spotify Developer Dashboard."
        case .portInUse: "That port is busy. Choose another port, register the displayed redirect URI, then connect again."
        case .invalidPort: "Choose a callback port from 1024 to 65535."
        case .browser: "Couldn’t open your default browser. Choose one in System Settings and try again."
        case .listener: "Couldn’t start the sign-in listener on this Mac. Check the callback port."
        case .timeout: "Spotify sign-in timed out. Connect again to start a new session."
        case .denied: "Spotify sign-in was declined. Your local library is still available."
        case .invalidCallback: "The Spotify sign-in response didn’t match this request. Start again in Settings."
        case .differentAccount:
            "This library is linked to a different Spotify account. Disconnect it first or sign in with the original account."
        case .connecting: "A Spotify sign-in is already in progress."
        case .keychain:
            "Cadence couldn’t access its Spotify item. Unlock or allow access in Keychain Access, then try again."
        case .reauthorize: "Sign in again in Settings → Spotify to restore access."
        case .restricted:
            "Spotify denied access. Check Premium, the app’s allowed users, permissions and source or device restrictions."
        case .deviceLost: "Spotify can’t reach that device. Open Spotify on it and select a device again."
        case .otherDevice: "Another device is active. Select that device or start a track on your chosen device."
        case .disabled: "Enable this feature when you connect in Settings → Spotify."
        case .unavailable: "This source is unavailable. Check your access in Spotify."
        case .invalidRequest: "Spotify can’t use this request. Check the search text, selection or source."
        case .malformedResponse: "Spotify returned an unreadable response. Try again later."
        case .network: "Couldn’t reach Spotify. Check your internet connection."
        case .uncertainPlayback: "Spotify didn’t confirm the command. Check playback before trying again."
        case .unsupportedControl: "This player doesn’t support that control."
        case .selectionLimit: "Choose up to \(WebPlayback.selectionLimit) tracks, starting at the selected row."
        case .demo: "Demo tracks can only play in the demo library."
        case .rateLimited(let until, let quota):
            "\(quota ? "Spotify quota exhausted" : "Too many Spotify requests"). Try again after \(until.formatted(date: .abbreviated, time: .standard))."
        case .http(let code): "Spotify couldn’t complete the request (HTTP \(code)). Try again later."
        }
    }
}
