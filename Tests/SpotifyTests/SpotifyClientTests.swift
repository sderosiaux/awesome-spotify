import CryptoKit
import Foundation
import Testing

@testable import Spotify

struct SpotifyClientTests {
    @Test func freshInstallAndDisabledFeaturesNeverSendRequests() async throws {
        let http = ScriptedHTTP { _ in throw SpotifyError.invalidRequest }
        let store = MemoryCredentials(nil)
        let client = http.client(store: store)
        #expect(try await client.restore() == nil)
        await #expect(throws: SpotifyError.reauthorize) { try await client.search("test") }
        let link = SpotifyConnection(clientID: testClientID, port: 43821, features: [], accountID: "synthetic")
        store.save(SpotifyCredentials(connection: link, authorizedAt: testStart, refreshToken: "temporary"))
        #expect(try await client.restore() == link)
        await #expect(throws: SpotifyError.disabled) { try await client.devices() }
        await #expect(throws: SpotifyError.disabled) { try await client.savedTracks() }
        await #expect(throws: SpotifyError.disabled) { try await client.playlists() }
        #expect(await http.requests.isEmpty)
    }

    @Test func connectExchangesUsingOriginalRedirectAndAsksForEnabledScopesOnly() async throws {
        let http = ScriptedHTTP { request in
            switch request.testPath {
            case "/api/token":
                #expect(request.httpMethod == "POST")
                #expect(request.form.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A48293%2Fcallback"))
                #expect(request.form.contains("code=code%26%2B"))
                #expect(request.form.contains("code_verifier="))
                #expect(request.form.contains("grant_type=authorization_code"))
                #expect(!request.form.contains("secret"))
                #expect(request.bearer == nil)
                return response(#"{"access_token":"memory","refresh_token":"stored","expires_in":3600}"#)
            case "/v1/me":
                #expect(request.bearer == "Bearer memory")
                return response(#"{"account_id":"synthetic","id":"mutable"}"#)
            default: throw SpotifyError.invalidRequest
            }
        }
        let store = MemoryCredentials(nil)
        let client = http.client(store: store) { grant in
            let items = URLComponents(url: grant.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!
            let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
            let hash = Data(SHA256.hash(data: Data(grant.verifier.utf8))).base64EncodedString()
                .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-")
            #expect(fields["code_challenge"] == hash)
            #expect(fields["code_challenge_method"] == "S256")
            #expect(fields["code_verifier"] == nil)
            #expect(fields["scope"] == "user-library-read")
            #expect(fields["redirect_uri"] == "http://127.0.0.1:48293/callback")
            #expect(grant.verifier.count == 64)
            #expect(grant.state.count >= 32)
            return "code&+"
        }
        let linked = try await client.connect(clientID: testClientID, port: 48293, features: [.saved])
        #expect(linked.accountID == "synthetic")
        #expect(store.load()?.refreshToken == "stored")
        #expect(try await http.client(store: store).restore() == linked)
        try await client.disconnect()
        #expect(store.load() == nil)
        #expect(await http.requests.count == 2)
    }

    @Test func accountChangeRefusedUntilDisconnect() async throws {
        let store = MemoryCredentials()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" {
                return response(#"{"access_token":"other","refresh_token":"other","expires_in":3600}"#)
            }
            return response(#"{"account_id":"otherAccount"}"#)
        }
        let client = http.client(store: store) { _ in "code" }
        _ = try await client.restore()
        await #expect(throws: SpotifyError.differentAccount) { try await client.connect(clientID: testClientID) }
        #expect(store.load()?.refreshToken == "initial")
        #expect(store.load()?.connection.accountID == "synthetic")
        try await client.disconnect()
        let replacement = try await client.connect(clientID: testClientID)
        #expect(replacement.accountID == "otherAccount")
    }

    @Test func tenRequestsShareOneRefreshAndOmittedTokenSurvives() async throws {
        let store = MemoryCredentials()
        let clock = TestInstant()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" {
                #expect(request.form.contains("refresh_token=initial"))
                #expect(request.form.contains("client_id=\(testClientID)"))
                return testToken
            }
            #expect(request.bearer == "Bearer usable")
            return testDevices
        }
        let client = http.client(store: store, clock: clock)
        _ = try await client.restore()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<10 { group.addTask { try await client.devices().count } }
            var count = 0
            for try await result in group { count += result }
            #expect(count == 30)
        }
        #expect(await http.requests.filter { $0.testPath == "/api/token" }.count == 1)
        #expect(store.load()?.refreshToken == "initial")
        clock.advance(3_550)
        _ = try await client.devices()
        #expect(await http.requests.filter { $0.testPath == "/api/token" }.count == 2)
    }

    @Test func retryOnceAfterUnauthorizedAndRotateWithoutExtendingGrant() async throws {
        let store = MemoryCredentials()
        let clock = TestInstant()
        clock.advance(500)
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" {
                if request.form.contains("refresh_token=initial") {
                    return response(#"{"access_token":"stale","refresh_token":"second","expires_in":3600}"#)
                }
                #expect(request.form.contains("refresh_token=second"))
                return response(#"{"access_token":"fresh","refresh_token":"third","expires_in":3600}"#)
            }
            if request.bearer == "Bearer stale" { return SpotifyResponse(401) }
            #expect(request.bearer == "Bearer fresh")
            return testDevices
        }
        let client = http.client(store: store, clock: clock)
        _ = try await client.restore()
        #expect(try await client.devices().count == 3)
        #expect(await http.requests.count == 4)
        #expect(store.load()?.refreshToken == "third")
        #expect(store.load()?.authorizedAt == testStart)
        clock.advance(180 * 86_400 - 500)
        await #expect(throws: SpotifyError.reauthorize) { try await client.devices() }
        #expect(store.load()?.refreshToken == nil)
        #expect(await http.requests.count == 4)
    }

    @Test func revokedConsentIsForgottenWithoutRetry() async throws {
        let store = MemoryCredentials()
        let http = ScriptedHTTP { _ in response(#"{"error":"invalid_grant"}"#, status: 400) }
        let client = http.client(store: store)
        _ = try await client.restore()
        await #expect(throws: SpotifyError.reauthorize) { try await client.devices() }
        await #expect(throws: SpotifyError.reauthorize) { try await client.restore() }
        await #expect(throws: SpotifyError.reauthorize) { try await client.devices() }
        #expect(store.load()?.refreshToken == nil)
        #expect(store.load()?.connection == testLink)
        #expect(await http.requests.count == 1)
    }

    @Test func aLate401UsesTheAlreadyRefreshedAccessToken() async throws {
        let (held, pending) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" {
                if request.form.contains("grant_type=authorization_code") {
                    return response(#"{"access_token":"original","refresh_token":"first","expires_in":3600}"#)
                }
                return testToken
            }
            if request.testPath == "/v1/me" { return response(#"{"account_id":"synthetic"}"#) }
            if request.bearer == "Bearer original" {
                if request.testPath.hasSuffix("/queue") {
                    pending.yield()
                    for await _ in resume { break }
                }
                return SpotifyResponse(401)
            }
            return request.testPath.hasSuffix("/queue") ? response(#"{"queue":[]}"#) : testDevices
        }
        let client = http.client(store: MemoryCredentials(nil)) { _ in "authorizationCode" }
        _ = try await client.connect(clientID: testClientID)
        let lateRequest = Task {
            defer { pending.finish() }
            return try await client.queue()
        }
        for await _ in held { break }
        defer { release.finish() }
        _ = try await client.devices()
        release.yield()
        #expect(try await lateRequest.value.isEmpty)
        #expect(await http.requests.filter { $0.form.contains("grant_type=refresh_token") }.count == 1)
    }

    @Test func failedTokenEndpointKeepsGrantAndHonorsRetryAfter() async throws {
        let clock = TestInstant()
        let store = MemoryCredentials()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" {
                return clock.date() == testStart ? SpotifyResponse(429, retryAfter: "8") : testToken
            }
            return testDevices
        }
        let client = http.client(store: store, clock: clock)
        _ = try await client.restore()
        let limit = SpotifyError.rateLimited(until: testStart.addingTimeInterval(8), quota: false)
        await #expect(throws: limit) { try await client.devices() }
        clock.advance(7)
        await #expect(throws: limit) { try await client.devices() }
        #expect(await http.requests.count == 1)
        #expect(store.load()?.refreshToken == "initial")
        clock.advance(1)
        _ = try await client.devices()
        #expect(await http.requests.count == 3)
    }

    @Test func repeated401StopsAndRevokes() async throws {
        let store = MemoryCredentials()
        let http = ScriptedHTTP { $0.testPath == "/api/token" ? testToken : SpotifyResponse(401) }
        let client = http.client(store: store)
        _ = try await client.restore()
        await #expect(throws: SpotifyError.reauthorize) { try await client.devices() }
        #expect(await http.requests.count == 4)
        #expect(store.load()?.refreshToken == nil)
    }

    @Test func disconnectWhileRefreshPendingCannotResurrectCredentials() async throws {
        let (started, begin) = AsyncStream<Void>.makeStream()
        let (pending, finish) = AsyncStream<Void>.makeStream()
        let store = MemoryCredentials()
        let http = ScriptedHTTP { _ in
            begin.yield()
            for await _ in pending { break }
            return response(#"{"access_token":"again","refresh_token":"again","expires_in":3600}"#)
        }
        let client = http.client(store: store)
        _ = try await client.restore()
        let request = Task {
            defer { begin.finish() }
            return try await client.devices()
        }
        for await _ in started { break }
        try await client.disconnect()
        finish.finish()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(store.load() == nil)
        #expect(await http.requests.count == 1)
    }

    @Test(arguments: [true, false])
    func cooldownHonorsRetryAfterAndSeparatesQuotaFromBurstLimit(quota: Bool) async throws {
        let clock = TestInstant()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            if request.testPath == "/v1/me/player/devices" { return testDevices }
            let text = quota ? #"{"error":{"reason":"QUOTA_EXCEEDED"}}"# : #"{"error":{"status":429}}"#
            return response(text, status: 429, retryAfter: "123")
        }
        let client = http.client(clock: clock)
        _ = try await client.restore()
        let error = SpotifyError.rateLimited(until: testStart.addingTimeInterval(123), quota: quota)
        await #expect(throws: error) { try await client.savedTracks() }
        clock.advance(122)
        await #expect(throws: error) { try await client.savedTracks() }
        #expect(await http.requests.count == 2)
        if quota { _ = try await client.devices() } else { await #expect(throws: error) { try await client.devices() } }
        clock.advance(1)
        await #expect(throws: SpotifyError.self) { try await client.savedTracks() }
        #expect(await http.requests.filter { $0.testPath == "/v1/me/tracks" }.count == 2)
    }

    @Test func forbiddenAndUnavailablePlaylistDoNotRetryOrInvalidateSignIn() async throws {
        let store = MemoryCredentials()
        let http = ScriptedHTTP { request in
            if request.testPath == "/api/token" { return testToken }
            return SpotifyResponse(request.testPath.hasSuffix("/items") ? 404 : 403)
        }
        let client = http.client(store: store)
        _ = try await client.restore()
        await #expect(throws: SpotifyError.restricted) { try await client.savedTracks() }
        await #expect(throws: SpotifyError.unavailable) { try await client.playlistItems(testID.rawValue) }
        #expect(await http.requests.count == 3)
        #expect(store.load()?.refreshToken == "initial")
    }
}
