import Domain
import Foundation

private struct DecodedRow<Model: Decodable>: Decodable {
    let value: Model?

    init(from decoder: Decoder) {
        value = try? Model(from: decoder)
    }
}

private struct Page<Row: Decodable>: Decodable {
    let items: [DecodedRow<Row>]
    let offset: Int
    let limit: Int
    let next: String?

    // Only carry forward a numeric position. Never send a bearer token to a response-provided URL.
    func map<Item>(_ transform: (Row) -> Item?, at position: Int, through end: Int = Int.max) throws -> SpotifyPage<Item> {
        guard offset == position, (1...100).contains(limit), offset <= Int.max - limit else {
            throw SpotifyError.malformedResponse
        }
        let result = items.compactMap { $0.value.flatMap(transform) }
        let following = offset + limit
        return SpotifyPage(
            items: result, nextOffset: next != nil && following <= end ? following : nil,
            skipped: items.count - result.count
        )
    }
}

func spotifyArtworkURL(_ raw: String) -> URL? {
    guard let url = URL(string: raw), url.scheme == "https", let host = url.host,
        url.user == nil, url.password == nil, url.port == nil,
        host.hasSuffix(".scdn.co") || host.hasSuffix(".spotifycdn.com")
    else { return nil }
    return url
}

private struct ImageDTO: Decodable {
    let url: String?
    var artwork: URL? { url.flatMap(spotifyArtworkURL) }
}

struct TrackDTO: Decodable {
    struct Restrictions: Decodable { let reason: String? }
    struct Codes: Decodable { let isrc: String? }
    struct Original: Decodable { let id: String? }
    let linkedFrom: Original?
    let externalIds: Codes?
    let type: String
    let id: String?
    let name: String?
    let artists: [ArtistCredit]?
    fileprivate let album: AlbumDTO?
    let durationMs: Int?
    let trackNumber: Int?
    let explicit: Bool?
    let isLocal: Bool?
    let isPlayable: Bool?
    let restrictions: Restrictions?

    var track: TrackInfo? {
        guard type == "track", isLocal != true, isPlayable != false,
            restrictions?.reason == nil, let id, let trackID = TrackID(id), !trackID.isDemo,
            let name, !name.isEmpty
        else { return nil }
        // Spotify orders cover images by size, widest first.
        let artwork = album?.images?.compactMap(\.artwork)
        let year = album?.releaseDate?.split(separator: "-").first.flatMap { $0.count == 4 ? Int($0) : nil }
        return TrackInfo(
            id: trackID, title: name, artist: artists?.map(\.name).joined(separator: ", ") ?? "",
            artwork: artwork?.first, thumbnail: artwork?.last, album: album?.name,
            releaseYear: year, durationMS: durationMs, trackNumber: trackNumber, explicit: explicit,
            credits: artists ?? [], isrc: externalIds?.isrc, albumID: album?.id)
    }

    func listed(addedAt: String?) -> TrackInfo? {
        guard var value = track else { return nil }
        if let addedAt {
            value.sourceAddedAt =
                (try? Date(addedAt, strategy: .iso8601))
                ?? (try? Date(addedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return value
    }
}

private struct SearchDTO: Decodable { let tracks: Page<TrackDTO> }
struct SearchHit: Hashable, Sendable {
    let track: TrackInfo
    let release: SpotifyAlbum?
}

private struct AlbumSearchDTO: Decodable { let albums: Page<AlbumDTO> }
private struct ArtistSearchDTO: Decodable { let artists: Page<ArtistDTO> }

private struct ArtistDTO: Decodable {
    let id: String
    let name: String
    let images: [ImageDTO]?

    var artist: SpotifyArtist? {
        SpotifyArtist(ArtistCredit(id: id, name: name), artwork: images?.compactMap(\.artwork).last)
    }
}

private struct AlbumDTO: Decodable {
    let id: String?
    let name: String?
    let artists: [ArtistCredit]?
    let images: [ImageDTO]?
    let releaseDate: String?
    let releaseDatePrecision: String?
    let totalTracks: Int?
    let restrictions: TrackDTO.Restrictions?

    var album: SpotifyAlbum? {
        guard let id, validCatalogID(id), let name, !name.cleanedName.isEmpty, restrictions?.reason == nil else {
            return nil
        }
        let images = images?.compactMap(\.artwork)
        return SpotifyAlbum(
            id: id, name: name, artists: artists ?? [], artwork: images?.first, thumbnail: images?.last,
            releaseDate: releaseDate, totalTracks: totalTracks)
    }
}
private struct TrackDetailsDTO: Decodable { let tracks: [DecodedRow<TrackDTO>] }

/// Unlike the persistent search cache this short-lived, per-connection cache only contains
/// successful checks. A miss, a denial or a transport failure is never proof of availability.
struct TrackAvailability {
    var individualOnly = false
    private var entries: [TrackID: (track: TrackInfo, checked: Date)] = [:]

    func recent(_ id: TrackID, at now: Date) -> TrackInfo? {
        guard let item = entries[id], (0..<300).contains(now.timeIntervalSince(item.checked)) else { return nil }
        return item.track
    }

    mutating func remember(_ tracks: [TrackID: TrackInfo], at now: Date) {
        if entries.count + tracks.count > 400 { entries.removeAll(keepingCapacity: true) }
        for (id, track) in tracks { entries[id] = (track, now) }
    }
}

extension TrackInfo {
    func agrees(with track: TrackInfo) -> Bool {
        guard let isrc, let other = track.isrc else { return true }
        return isrc == other
    }
}

extension SpotifyClient {
    func confirmBatch(_ candidates: [TrackInfo]) async throws -> [TrackID: TrackInfo] {
        let ids = candidates.map { $0.id.rawValue }.joined(separator: ",")
        let data = try await api(.tracks, "/tracks", fields: ["ids": ids])
        let rows = try data.spotifyDecoded(TrackDetailsDTO.self).tracks
        let requested = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        var result: [TrackID: TrackInfo] = [:]
        for (i, row) in rows.enumerated() {
            guard let dto = row.value, let track = dto.track else { continue }
            let source: TrackInfo?
            if let original = dto.linkedFrom?.id {
                source = TrackID(original).flatMap { requested[$0] }
            } else if let direct = requested[track.id] {
                source = direct
            } else if rows.count == candidates.count, let code = track.isrc, candidates[i].isrc == code {
                source = candidates[i]
            } else { continue }
            if let source, source.agrees(with: track) { result[source.id] = track }
        }
        return result
    }

    func confirmTrack(_ candidate: TrackInfo) async throws -> TrackInfo? {
        let data = try await api(.tracks, "/tracks/\(candidate.id.rawValue)")
        let dto = try data.spotifyDecoded(TrackDTO.self)
        guard let track = dto.track, candidate.agrees(with: track),
            track.id == candidate.id || dto.linkedFrom?.id == candidate.id.rawValue
                || (track.isrc != nil && track.isrc == candidate.isrc)
        else { return nil }
        return track
    }
}
private struct SavedDTO: Decodable {
    let addedAt: String?
    let track: TrackDTO?
}
private struct ItemDTO: Decodable {
    let addedAt: String?
    let isLocal: Bool?
    let item: TrackDTO?
}
private struct PlaylistDTO: Decodable {
    let id: String
    let name: String
    let images: [ImageDTO]?

    var playlist: SpotifyPlaylist? {
        guard validCatalogID(id), let url = URL(string: "https://open.spotify.com/playlist/" + id) else { return nil }
        return SpotifyPlaylist(id: id, name: name, url: url, artwork: images?.compactMap(\.artwork).first)
    }
}

func validCatalogID(_ value: String) -> Bool {
    value.wholeMatch(of: #/[A-Za-z0-9]{22}/#) != nil && TrackID(value)?.isDemo != true
}

extension SpotifyClient {
    public func trackDetails(_ ids: [TrackID]) async throws -> [TrackInfo] {
        guard (1...100).contains(ids.count) else { throw SpotifyError.invalidRequest }
        guard !ids.contains(where: \.isDemo) else { throw SpotifyError.demo }
        let data = try await api(.tracks, "/tracks", fields: ["ids": ids.map(\.rawValue).joined(separator: ",")])
        let selected = Set(ids)
        return try data.spotifyDecoded(TrackDetailsDTO.self).tracks.compactMap { row in
            guard let info = row.value?.track, selected.contains(info.id) else { return nil }
            return info
        }
    }

    private func searchData(_ query: String, type: String, offset: Int) async throws -> Data {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...250).contains(q.count), (0...990).contains(offset) else { throw SpotifyError.invalidRequest }
        if q.contains(#/CadenceDemo[A-Za-z0-9]{11}/#) {
            throw SpotifyError.demo
        }
        return try await api(
            .search, "/search",
            fields: [
                "q": q, "type": type, "limit": "10", "offset": String(offset),
            ])
    }

    public func search(_ query: String, offset: Int = 0) async throws -> SpotifyPage<TrackInfo> {
        try await trackPage(query, offset: offset, refresh: false)
    }

    /// Automatic discovery searches shouldn't read or populate the listener's search history.
    public func fetchTrackPage(_ query: String, offset: Int = 0) async throws -> SpotifyPage<TrackInfo> {
        let data = try await searchData(query, type: "track", offset: offset)
        return try data.spotifyDecoded(SearchDTO.self).tracks.map(\.track, at: offset, through: 990)
    }

    func searchHits(_ query: String, offset: Int, includeRelease: Bool, replaceSearch: Bool) async throws -> SpotifyPage<SearchHit> {
        if !includeRelease {
            return try await trackPage(query, offset: offset, refresh: true, replaceSearch: replaceSearch).hits
        }
        let data = try await searchData(query, type: "track", offset: offset)
        return try data.spotifyDecoded(SearchDTO.self).tracks.map(
            { row in
                guard let track = row.track else { return nil }
                guard let source = row.album, source.releaseDatePrecision == nil || source.releaseDatePrecision == "day",
                    let album = source.album
                else { return nil }
                return SearchHit(track: track, release: album)
            }, at: offset, through: 990)
    }

    public func albums(_ tag: AlbumTag, text: String = "", offset: Int = 0) async throws -> SpotifyPage<SpotifyAlbum> {
        let query = [text.cleanedName, tag.rawValue].filter { !$0.isEmpty }.joined(separator: " ")
        let data = try await searchData(query, type: "album", offset: offset)
        return try data.spotifyDecoded(AlbumSearchDTO.self).albums.map(\.album, at: offset, through: 990)
    }

    public func artists(_ name: String, offset: Int = 0) async throws -> SpotifyPage<SpotifyArtist> {
        let data = try await searchData(name, type: "artist", offset: offset)
        return try data.spotifyDecoded(ArtistSearchDTO.self).artists.map(\.artist, at: offset, through: 990)
    }

    public func appearances(of artist: SpotifyArtist, offset: Int = 0) async throws -> SpotifyPage<SpotifyAlbum> {
        guard offset >= 0 else { throw SpotifyError.invalidRequest }
        let data = try await api(
            .artistAlbums, "/artists/\(artist.id)/albums",
            fields: [
                "include_groups": "appears_on", "limit": "10", "offset": String(offset),
            ])
        return try data.spotifyDecoded(Page<AlbumDTO>.self).map(\.album, at: offset)
    }

    public func albumTracks(
        _ album: SpotifyAlbum, featuring artist: SpotifyArtist? = nil, offset: Int = 0
    ) async throws -> SpotifyPage<TrackInfo> {
        guard offset >= 0 else { throw SpotifyError.invalidRequest }
        let data = try await api(
            .albumTracks, "/albums/\(album.id)/tracks",
            fields: [
                "limit": "50", "offset": String(offset),
            ])
        return try data.spotifyDecoded(Page<TrackDTO>.self).map(
            { row in
                guard var track = row.track else { return nil }
                // An appearance can be one credit on a large compilation. Never substitute its opener.
                if let artist, !track.credits.contains(where: { $0.id == artist.id }) { return nil }
                track.album = album.name
                track.albumID = album.id
                track.artwork = album.artwork
                track.thumbnail = album.thumbnail
                track.releaseYear = album.year
                return track
            }, at: offset)
    }

    public func savedTracks(offset: Int = 0) async throws -> SpotifyPage<TrackInfo> {
        guard offset >= 0 else { throw SpotifyError.invalidRequest }
        let data = try await api(.saved, "/me/tracks", fields: ["limit": "50", "offset": String(offset)])
        return try data.spotifyDecoded(Page<SavedDTO>.self).map({ $0.track?.listed(addedAt: $0.addedAt) }, at: offset)
    }

    public func playlists(offset: Int = 0) async throws -> SpotifyPage<SpotifyPlaylist> {
        guard (0...100_000).contains(offset) else { throw SpotifyError.invalidRequest }
        let data = try await api(.playlists, "/me/playlists", fields: ["limit": "50", "offset": String(offset)])
        return try data.spotifyDecoded(Page<PlaylistDTO>.self).map(\.playlist, at: offset, through: 100_000)
    }

    public func playlistItems(_ id: String, offset: Int = 0) async throws -> SpotifyPage<TrackInfo> {
        guard offset >= 0, validCatalogID(id) else { throw SpotifyError.invalidRequest }
        let data = try await api(
            .playlistItems, "/playlists/\(id)/items", fields: ["limit": "100", "offset": String(offset)])
        return try data.spotifyDecoded(Page<ItemDTO>.self).map(
            {
                $0.isLocal == true ? nil : $0.item?.listed(addedAt: $0.addedAt)
            }, at: offset)
    }
}

extension SpotifyPage where Item == TrackInfo {
    var hits: SpotifyPage<SearchHit> {
        SpotifyPage<SearchHit>(items: items.map { SearchHit(track: $0, release: nil) }, nextOffset: nextOffset, skipped: skipped)
    }
}
