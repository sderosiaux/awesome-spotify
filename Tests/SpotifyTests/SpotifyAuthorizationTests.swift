import Darwin
import Foundation
import Testing

@testable import Spotify

struct SpotifyAuthorizationTests {
    @Test func playbackAndBrowsingRequestOnlyTheirOwnScopes() throws {
        func requested(_ features: Set<SpotifyFeature>) throws -> Set<String> {
            let grant = try PKCE(clientID: testClientID, port: 43821, features: features)
            let url = try #require(URLComponents(url: grant.authorizationURL, resolvingAgainstBaseURL: false))
            let scope = try #require(url.queryItems?.first { $0.name == "scope" }?.value)
            return Set(scope.split(separator: " ").map(String.init))
        }
        let player: Set<String> = ["user-read-playback-state", "user-modify-playback-state"]
        let library: Set<String> = ["user-library-read", "playlist-read-private", "playlist-read-collaborative"]
        #expect(try requested([.playback]) == player)
        #expect(try requested([.saved, .playlists]) == library)
        #expect(try requested(testFeatureSet) == player.union(library))
    }

    @Test func oneUseStateRejectsReplayAndIgnoresWrongHostOrPath() throws {
        let grant = try PKCE(clientID: testClientID, port: 43821, features: testFeatureSet)
        let request = "GET /callback?code=synthetic&state=\(grant.state) HTTP/1.1\r\nHost: 127.0.0.1:43821"
        var callback = SpotifyCallback(grant)
        let wrongPath = try callback.consume(request.replacingOccurrences(of: "/callback", with: "/elsewhere"))
        let wrongHost = try callback.consume(request.replacingOccurrences(of: "127.0.0.1", with: "localhost"))
        #expect(wrongPath == nil)
        #expect(wrongHost == nil)
        #expect(try callback.consume(request) == "synthetic")
        #expect(throws: SpotifyError.invalidCallback) { try callback.consume(request) }
    }

    @Test func wrongStateAmbiguousStateAndDenialCannotAuthorize() throws {
        let grant = try PKCE(clientID: testClientID, port: 43821, features: [])
        #expect(!grant.authorizationURL.absoluteString.contains("scope="))
        let prefix = "GET /callback?"
        let host = " HTTP/1.1\r\nHost: 127.0.0.1:43821"
        for query in [
            "code=x", "code=x&state=wrong", "state=\(grant.state)&state=\(grant.state)&code=x",
            "code=x&code=y&state=\(grant.state)", "error=access_denied&state=wrong",
        ] {
            var callback = SpotifyCallback(grant)
            #expect(throws: SpotifyError.invalidCallback) { try callback.consume(prefix + query + host) }
        }
        var denial = SpotifyCallback(grant)
        #expect(throws: SpotifyError.denied) {
            try denial.consume(prefix + "error=access_denied&state=\(grant.state)" + host)
        }
    }

    @Test func actualLoopbackAcceptsOnlyAfterListenerIsReady() async throws {
        let (descriptor, port) = try reservePort()
        close(descriptor)
        let grant = try PKCE(clientID: testClientID, port: port, features: [])
        let (responses, sink) = AsyncStream<Int>.makeStream()
        let code = try await SpotifyLoopback.authorize(grant, timeout: .seconds(5)) { _ in
            Task {
                defer { sink.finish() }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 2
                let browser = URLSession(configuration: config)
                defer { browser.invalidateAndCancel() }
                let target = URL(string: "\(grant.redirectURI)?state=\(grant.state)&code=returned")!
                do {
                    let (_, response) = try await browser.data(from: target)
                    sink.yield((response as? HTTPURLResponse)?.statusCode ?? 0)
                } catch {
                    Issue.record("The local callback failed.")
                }
            }
            return true
        }
        #expect(code == "returned")
        let status = await responses.first { _ in true }
        #expect(status == 200)
    }

    @Test func portConflictNeverOpensBrowser() async throws {
        let (descriptor, port) = try reservePort()
        defer { close(descriptor) }
        let grant = try PKCE(clientID: testClientID, port: port, features: [])
        await #expect(throws: SpotifyError.portInUse) {
            try await SpotifyLoopback.authorize(grant, timeout: .seconds(5)) { _ in
                Issue.record("The browser opened despite the bind conflict.")
                return false
            }
        }
    }

    @Test func listenerTimesOut() async throws {
        let (descriptor, port) = try reservePort()
        close(descriptor)
        let grant = try PKCE(clientID: testClientID, port: port, features: [])
        await #expect(throws: SpotifyError.timeout) {
            try await SpotifyLoopback.authorize(grant, timeout: .milliseconds(100)) { _ in true }
        }
    }

    @Test func cancellingSignInCancelsPendingBrowserCallback() async throws {
        let (descriptor, port) = try reservePort()
        close(descriptor)
        let grant = try PKCE(clientID: testClientID, port: port, features: [])
        let (opened, sink) = AsyncStream<Void>.makeStream()
        let authorization = Task {
            defer { sink.finish() }
            return try await SpotifyLoopback.authorize(grant, timeout: .seconds(5)) { _ in
                sink.yield()
                return true
            }
        }
        for await _ in opened { break }
        authorization.cancel()
        await #expect(throws: CancellationError.self) { try await authorization.value }
    }

    private func reservePort() throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SpotifyError.listener }
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else {
            close(fd)
            throw SpotifyError.listener
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }
}
