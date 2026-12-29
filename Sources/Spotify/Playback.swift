import Domain
import Foundation

public struct ArtistCredit: Hashable, Sendable, Codable {
    public let id: String?
    public let name: String

    public init(id: String? = nil, name: String) {
        self.id = id
        self.name = name
    }
}

public struct TrackInfo: Sendable, Hashable, Identifiable, Codable {
    public let id: TrackID
    public var title: String
    public var artist: String
    public var primaryArtist: String?
    public var credits: [ArtistCredit]
    public var artwork: URL?
    public var thumbnail: URL?
    public var album: String?
    public var albumID: String?
    public var releaseYear: Int?
    public var durationMS: Int?
    public var isrc: String?
    public var trackNumber: Int?
    public var explicit: Bool?
    /// Only meaningful within the saved tracks or playlist page that supplied it.
    public var sourceAddedAt: Date?

    public init(
        id: TrackID, title: String, artist: String = "", artwork: URL? = nil, thumbnail: URL? = nil,
        album: String? = nil, releaseYear: Int? = nil, durationMS: Int? = nil,
        trackNumber: Int? = nil, explicit: Bool? = nil, sourceAddedAt: Date? = nil, primaryArtist: String? = nil,
        credits: [ArtistCredit] = [], isrc: String? = nil, albumID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.credits = credits.filter { !$0.name.isEmpty }
        self.primaryArtist = self.credits.first?.name ?? primaryArtist.flatMap { $0.isEmpty ? nil : $0 }
        self.artwork = artwork
        self.thumbnail = thumbnail
        self.album = album.flatMap { $0.isEmpty ? nil : $0 }
        self.albumID = albumID
        self.releaseYear = releaseYear.flatMap { (1...9999).contains($0) ? $0 : nil }
        self.durationMS = durationMS.flatMap { $0 > 0 ? $0 : nil }
        self.isrc = isrc.flatMap(RecordingCode.normalized)
        self.trackNumber = trackNumber.flatMap { $0 > 0 ? $0 : nil }
        self.explicit = explicit
        self.sourceAddedAt = sourceAddedAt
    }

    public var durationText: String? {
        guard let seconds = durationMS.map({ $0 / 1000 }) else { return nil }
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

public struct PlaybackState: Sendable, Equatable {
    public var track: TrackInfo?
    public var isPlaying: Bool
    public var deviceName: String?
    public var shuffle: Bool?
    public var progressMS: Int?

    public init(
        track: TrackInfo? = nil, isPlaying: Bool = false, deviceName: String? = nil,
        shuffle: Bool? = nil, progressMS: Int? = nil
    ) {
        self.track = track
        self.isPlaying = isPlaying
        self.deviceName = deviceName
        self.shuffle = shuffle
        self.progressMS = progressMS.flatMap { $0 >= 0 ? min($0, track?.durationMS ?? $0) : nil }
    }
}

public struct PlaybackCapabilities: Sendable {
    public let selectionLimit: Int
    public let liveQueue: Bool
    public let canSeek: Bool
    public let canQueue: Bool

    public init(selectionLimit: Int = 1, liveQueue: Bool = false, canSeek: Bool = false, canQueue: Bool = false) {
        self.selectionLimit = selectionLimit
        self.liveQueue = liveQueue
        self.canSeek = canSeek
        self.canQueue = canQueue
    }
}

public protocol PlaybackController: Sendable {
    var capabilities: PlaybackCapabilities { get }
    func observedState() async throws -> PlaybackState
    func playTrack(_ id: TrackID) async throws
    func playTrack(_ id: TrackID, positionMS: Int) async throws
    func playSelection(_ ids: [TrackID], startAt index: Int) async throws
    func toggle() async throws
    func previous() async throws
    func next() async throws
    func seek(toMS position: Int) async throws
    func enqueue(_ id: TrackID) async throws
}

extension PlaybackController {
    public func playTrack(_ id: TrackID, positionMS: Int) async throws {
        guard positionMS == 0 else { throw SpotifyError.unsupportedControl }
        try await playTrack(id)
    }

    public func seek(toMS position: Int) async throws { throw SpotifyError.unsupportedControl }
    public func enqueue(_ id: TrackID) async throws { throw SpotifyError.unsupportedControl }
}
