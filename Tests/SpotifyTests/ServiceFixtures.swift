import Domain
import Foundation
import os

@testable import Spotify

let testClientID = String(repeating: "a", count: 32)
let testFeatureSet = Set(SpotifyFeature.allCases)
let testStart = Date(timeIntervalSinceReferenceDate: 1_000_000)
let testLink = SpotifyConnection(clientID: testClientID, port: 43821, features: testFeatureSet, accountID: "synthetic")
let testGrant = SpotifyCredentials(connection: testLink, authorizedAt: testStart, refreshToken: "initial")
let testID = TrackID(String(repeating: "x", count: 22))!
let testTrack = #"{"type":"track","id":"\#(testID.rawValue)","name":"Test track","artists":[{"name":"Example"}]}"#
let testToken = response(#"{"access_token":"usable","expires_in":3600}"#)
let testDevices = response(
    """
    {"devices":[
      {"id":"abc+def","is_active":true,"is_restricted":false,"name":"Computer"},
      {"id":"speaker","is_active":false,"is_restricted":true,"name":"Speaker"},
      {"id":null,"is_active":false,"is_restricted":false,"name":"Unavailable"}]}
    """)

func response(_ text: String, status: Int = 200, retryAfter: String? = nil) -> SpotifyResponse {
    SpotifyResponse(status, data: Data(text.utf8), retryAfter: retryAfter)
}

struct MemoryCredentials: CredentialStore {
    private let records: OSAllocatedUnfairLock<SpotifyCredentials?>

    init(_ grant: SpotifyCredentials? = testGrant) {
        records = OSAllocatedUnfairLock(initialState: grant)
    }

    func load() -> SpotifyCredentials? { records.withLock { $0 } }
    func save(_ credentials: SpotifyCredentials) { records.withLock { $0 = credentials } }
    func remove() { records.withLock { $0 = nil } }
}

struct TestInstant: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: testStart)

    func date() -> Date { storage.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { storage.withLock { $0.addTimeInterval(seconds) } }
}

actor ScriptedHTTP: SpotifyTransport {
    typealias Answer = @Sendable (URLRequest) async throws -> SpotifyResponse
    private let answer: Answer
    private(set) var requests: [URLRequest] = []

    init(_ answer: @escaping Answer) { self.answer = answer }

    func send(_ request: URLRequest) async throws -> SpotifyResponse {
        requests.append(request)
        return try await answer(request)
    }

    nonisolated func client(
        store: MemoryCredentials = MemoryCredentials(), clock: TestInstant = TestInstant(),
        authorize: @escaping @Sendable (PKCE) async throws -> String = { _ in throw SpotifyError.denied }
    ) -> SpotifyClient {
        SpotifyClient(store: store, transport: self, now: clock.date, authorize: authorize)
    }
}

extension URLRequest {
    var testPath: String { url?.path ?? "" }
    var form: String { String(decoding: httpBody ?? Data(), as: UTF8.self) }
    var bearer: String? { value(forHTTPHeaderField: "Authorization") }
}
