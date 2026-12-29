import Domain
import Foundation

private struct Access: Sendable {
    let id = UUID()
    let token: String
    let expiresAt: Date
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
    let scope: String?

    func access(at now: Date, for features: Set<SpotifyFeature>) throws -> Access {
        guard !accessToken.isEmpty, expiresIn > 0 else { throw SpotifyError.malformedResponse }
        if let scope, !Set(features.flatMap(\.scopes)).isSubset(of: scope.split(separator: " ").map(String.init)) {
            throw SpotifyError.restricted
        }
        let lifetime = Double(expiresIn)
        return Access(token: accessToken, expiresAt: now.addingTimeInterval(lifetime - min(60, lifetime / 10)))
    }
}

private struct TokenFailure: Decodable { let error: String }
private struct WebFailure: Decodable {
    struct Detail: Decodable { let reason: String? }
    let error: Detail
}
private struct Profile: Decodable { let accountId: String }

enum SpotifyResource {
    case token, profile, search, tracks, artistAlbums, albumTracks, saved, playlists, playlistItems, devices, queue, player

    var feature: SpotifyFeature? {
        switch self {
        case .saved: .saved
        case .playlists, .playlistItems: .playlists
        case .devices, .queue, .player: .playback
        default: nil
        }
    }
}

public actor SpotifyClient {
    private let store: any CredentialStore
    private let transport: any SpotifyTransport
    private let now: @Sendable () -> Date
    private let authorize: @Sendable (PKCE) async throws -> String
    private var credentials: SpotifyCredentials?
    private var searchCache: SearchCache?
    private var availability = TrackAvailability()
    private var cacheGeneration = UUID()

    public func enableSearchCache(at url: URL) throws {
        guard let connection = try storedConnection() else { return }
        let cache = try SearchCache(at: url, account: connection.accountID)
        cacheGeneration = UUID()
        searchCache = cache
        // The authorization owns the temporary cache. Access token rotation and
        // the age of individual results do not invalidate it.
        if credentials?.expired(at: now()) != false { try cache.clear() }
    }

    public func clearSearchCache() throws {
        availability = TrackAvailability()
        cacheGeneration = UUID()
        try searchCache?.clear()
    }

    func cachedPage(_ query: String, offset: Int) throws -> SpotifyPage<TrackInfo>? {
        try Task.checkCancellation()
        guard let searchCache else { return nil }
        try checkGrant()
        return try? searchCache.read(query, offset: offset)
    }

    func localBatch(_ query: String?, duration: DurationFilter, before: Int64 = .max, count: Int,
                    excluding: Set<TrackID>, avoiding: Set<String> = []) throws -> SearchCache.Batch {
        try Task.checkCancellation()
        guard let searchCache else { return .init() }
        try checkGrant()
        let found = try? searchCache.matches(query, duration: duration, before: before,
            count: count, excluding: excluding, avoiding: avoiding)
        try Task.checkCancellation()
        return found ?? .init()
    }

    public func localTracks(_ query: String, duration: DurationFilter = .any, excluding: Set<TrackID> = [],
                            avoiding: Set<String> = []) throws -> [TrackInfo] {
        try localBatch(query, duration: duration, count: TrackSearchResults.batchSize, excluding: excluding, avoiding: avoiding).items
    }

    public func recentSearchTracks(excluding: Set<TrackID>) throws -> [TrackInfo] {
        try localBatch(nil, duration: .any, count: TrackSearchResults.batchSize, excluding: excluding).items
    }

    public func cachedGenres(for id: TrackID) throws -> [String] {
        try Task.checkCancellation()
        guard let searchCache else { return [] }
        try checkGrant()
        return (try? searchCache.genres(for: id)) ?? []
    }

    public func cachedDetails(_ ids: [TrackID]) throws -> [TrackInfo] {
        try Task.checkCancellation()
        guard let searchCache else { return [] }
        try checkGrant()
        return (try? searchCache.details(ids)) ?? []
    }

    func trackPage(_ query: String, offset: Int, refresh: Bool, replaceSearch: Bool = false) async throws -> SpotifyPage<TrackInfo> {
        if !refresh, let page = try cachedPage(query, offset: offset) { return page }
        let generation = cacheGeneration
        let page = try await fetchTrackPage(query, offset: offset)
        try Task.checkCancellation()
        if generation == cacheGeneration {
            // A full disk must not turn a successful search into an error.
            try? searchCache?.save(page, query: query, offset: offset, now: now(), replaceSearch: replaceSearch)
        }
        return page
    }

    private var access: Access?
    private var refreshing: Task<Access, Error>?
    private var signingIn: Task<String, Error>?
    private var rateLimit: Date?
    private var quotas: [SpotifyResource: Date] = [:]
    private(set) var sessionID = UUID()

    public init() {
        store = KeychainStore()
        transport = SpotifyURLSession()
        now = { Date() }
        authorize = { try await SpotifyLoopback.authorize($0) }
    }

    init(
        store: any CredentialStore, transport: any SpotifyTransport,
        now: @escaping @Sendable () -> Date = { Date() },
        authorize: @escaping @Sendable (PKCE) async throws -> String
    ) {
        self.store = store
        self.transport = transport
        self.now = now
        self.authorize = authorize
    }

    /// Resolves a local account binding even if a new sign-in is needed. Never starts a network request.
    public func storedConnection() throws -> SpotifyConnection? {
        if credentials == nil { credentials = try store.load() }
        return credentials?.connection
    }

    public func restore() throws -> SpotifyConnection? {
        guard let connection = try storedConnection() else { return nil }
        try checkGrant()
        return connection
    }

    public func connect(
        clientID: String, port: UInt16 = 43821, features: Set<SpotifyFeature> = Set(SpotifyFeature.allCases)
    ) async throws -> SpotifyConnection {
        try Task.checkCancellation()
        guard signingIn == nil else { throw SpotifyError.connecting }
        let grant = try PKCE(
            clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines), port: port, features: features)
        let previous = try storedConnection()
        let session = sessionID
        try checkLimit(for: .token)
        try checkLimit(for: .profile)
        let task = Task { try await authorize(grant) }
        signingIn = task
        defer { if sessionID == session { signingIn = nil } }
        let code = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        let issued = now()
        let token = try await requestToken(grant.exchange(code), session: session)
        let newAccess = try token.access(at: issued, for: features)
        guard let refresh = token.refreshToken, !refresh.isEmpty else { throw SpotifyError.malformedResponse }
        let request = try SpotifyHTTP.api("/me", token: newAccess.token)
        let response = try await send(request, to: .profile, session: session)
        guard response.status == 200 else { throw SpotifyError.reauthorize }
        let account = try response.data.spotifyDecoded(Profile.self).accountId
        guard !account.isEmpty else { throw SpotifyError.malformedResponse }
        guard previous == nil || previous?.accountID == account else { throw SpotifyError.differentAccount }

        let connection = SpotifyConnection(clientID: grant.clientID, port: port, features: features, accountID: account)
        let linked = SpotifyCredentials(connection: connection, authorizedAt: issued, refreshToken: refresh)
        try store.save(linked)
        resetSession()
        credentials = linked
        access = newAccess
        return connection
    }

    public func disconnect() throws {
        try clearSearchCache()
        searchCache = nil
        resetSession()
        rateLimit = nil
        quotas.removeAll()
        credentials = nil
        try store.remove()
    }

    private func resetSession() {
        sessionID = UUID()
        availability = TrackAvailability()
        access = nil
        refreshing?.cancel()
        refreshing = nil
        signingIn?.cancel()
        signingIn = nil
    }

    private func checkGrant() throws {
        guard let credentials else { throw SpotifyError.reauthorize }
        if credentials.expired(at: now()) {
            if credentials.refreshToken != nil { try revoke() }
            throw SpotifyError.reauthorize
        }
    }

    private func revoke() throws {
        // Keep the account binding until explicit disconnect purges its provider references.
        resetSession()
        if var value = credentials {
            value.refreshToken = nil
            credentials = value
            try store.save(value)
        }
        try clearSearchCache()
    }

    private func checkSession(_ session: UUID) throws {
        try Task.checkCancellation()
        guard sessionID == session else { throw CancellationError() }
    }

    /// A match from an independent catalog is only a candidate. Use the track Spotify returns
    /// for this account, including a relinked edition, for every displayed and playable result.
    func confirm(_ candidates: [TrackInfo], refresh: Bool = false) async throws -> [TrackID: TrackInfo] {
        try Task.checkCancellation()
        try checkGrant()
        let session = sessionID
        let generation = cacheGeneration
        var matches: [TrackID: TrackInfo] = [:]
        var missing: [TrackInfo] = []
        var seen = Set<TrackID>()
        for item in candidates where !item.id.isDemo && seen.insert(item.id).inserted {
            if !refresh, let track = availability.recent(item.id, at: now()) {
                if item.agrees(with: track) { matches[item.id] = track }
            } else {
                missing.append(item)
            }
        }
        guard !missing.isEmpty else { return matches }
        guard missing.count <= 100 else { throw SpotifyError.invalidRequest }
        var verified: [TrackID: TrackInfo] = [:]
        if !availability.individualOnly {
            do {
                verified = try await confirmBatch(missing)
            } catch SpotifyError.restricted, SpotifyError.unavailable {
                try checkSession(session)
                availability.individualOnly = true
            }
        }
        if availability.individualOnly {
            // Some app grants only allow single-track reads. Never fan a batch into 100 calls.
            for item in missing.prefix(4) {
                try checkSession(session)
                do {
                    verified[item.id] = try await confirmTrack(item)
                } catch SpotifyError.unavailable { continue }
            }
        }
        try checkSession(session)
        if generation == cacheGeneration { availability.remember(verified, at: now()) }
        return matches.merging(verified) { _, new in new }
    }

    private func accessToken(session: UUID, rejected: UUID? = nil) async throws -> Access {
        try checkSession(session)
        try checkGrant()
        if let refreshing { return try await refreshing.value }
        if let access, rejected != access.id, access.expiresAt > now() { return access }
        let task = Task {
            defer { if sessionID == session { refreshing = nil } }
            return try await refresh(session: session)
        }
        refreshing = task
        return try await task.value
    }

    private func refresh(session: UUID) async throws -> Access {
        guard var linked = credentials, let refreshToken = linked.refreshToken else {
            throw SpotifyError.reauthorize
        }
        let request = SpotifyHTTP.token([
            "grant_type": "refresh_token", "refresh_token": refreshToken,
            "client_id": linked.connection.clientID,
        ])
        let issued = now()
        let token: TokenResponse
        do {
            token = try await requestToken(request, session: session)
        } catch SpotifyError.reauthorize {
            try revoke()
            throw SpotifyError.reauthorize
        }
        let next = try token.access(at: issued, for: linked.connection.features)
        if let rotated = token.refreshToken, !rotated.isEmpty, rotated != refreshToken {
            linked.refreshToken = rotated
            try store.save(linked)
            credentials = linked
        }
        access = next
        return next
    }

    private func requestToken(_ request: URLRequest, session: UUID) async throws -> TokenResponse {
        let reply = try await send(request, to: .token, session: session)
        if reply.status == 400 || reply.status == 401 {
            switch (try? reply.data.spotifyDecoded(TokenFailure.self))?.error {
            case "invalid_grant": throw SpotifyError.reauthorize
            case "invalid_client": throw SpotifyError.invalidClient
            default: throw SpotifyError.invalidRequest
            }
        }
        return try reply.data.spotifyDecoded(TokenResponse.self)
    }

    func api(
        _ resource: SpotifyResource, _ path: String, method: String = "GET",
        fields: [String: String] = [:], body: Data? = nil
    ) async throws -> Data {
        let session = sessionID
        if let feature = resource.feature, let credentials, !credentials.connection.features.contains(feature) {
            throw SpotifyError.disabled
        }
        try checkLimit(for: resource)
        var token = try await accessToken(session: session)
        for attempt in 0...1 {
            let request = try SpotifyHTTP.api(path, token: token.token, method: method, fields: fields, body: body)
            let result = try await send(request, to: resource, session: session)
            if result.status != 401 { return result.data }
            // An explicit authentication rejection is the only retry, including for writes.
            guard attempt == 0 else {
                if token.id == access?.id { try revoke() }
                throw SpotifyError.reauthorize
            }
            token = try await accessToken(session: session, rejected: token.id)
        }
        throw SpotifyError.reauthorize
    }

    private func checkLimit(for resource: SpotifyResource) throws {
        let instant = now()
        if let end = quotas[resource], end > instant { throw SpotifyError.rateLimited(until: end, quota: true) }
        if let rateLimit, rateLimit > instant { throw SpotifyError.rateLimited(until: rateLimit, quota: false) }
    }

    private func send(_ request: URLRequest, to resource: SpotifyResource, session: UUID) async throws -> SpotifyResponse {
        try checkSession(session)
        try checkLimit(for: resource)
        let playbackWrite = resource == .player && request.httpMethod != "GET"
        let reply: SpotifyResponse
        do { reply = try await transport.send(request) } catch {
            try checkSession(session)
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw playbackWrite ? SpotifyError.uncertainPlayback : SpotifyError.network
        }
        try checkSession(session)
        switch reply.status {
        case 200...299, 401: return reply
        case 400 where resource == .token: return reply
        case 400: throw SpotifyError.invalidRequest
        case 403: throw SpotifyError.restricted
        case 404: throw resource == .player ? SpotifyError.deviceLost : SpotifyError.unavailable
        case 429:
            let quota = (try? reply.data.spotifyDecoded(WebFailure.self))?.error.reason == "QUOTA_EXCEEDED"
            let end = reply.retryDate(from: now())
            if quota {
                quotas[resource] = max(end, quotas[resource] ?? end)
            } else {
                rateLimit = max(end, rateLimit ?? end)
            }
            try checkLimit(for: resource)
            throw SpotifyError.rateLimited(until: end, quota: quota)
        case 500...599 where playbackWrite: throw SpotifyError.uncertainPlayback
        default: throw SpotifyError.http(reply.status)
        }
    }
}
