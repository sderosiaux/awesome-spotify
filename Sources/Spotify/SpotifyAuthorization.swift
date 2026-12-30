import AppKit
import CryptoKit
import Foundation
import Network
import Security

struct PKCE: Sendable {
    let clientID: String
    let port: UInt16
    let features: Set<SpotifyFeature>
    let state: String
    let verifier: String

    init(clientID: String, port: UInt16, features: Set<SpotifyFeature>) throws {
        guard port >= 1024 else { throw SpotifyError.invalidPort }
        guard clientID.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil else {
            throw SpotifyError.invalidClient
        }
        self.clientID = clientID
        self.port = port
        self.features = features
        state = try Self.random(32)
        verifier = try Self.random(48)
    }

    var redirectURI: String { "http://127.0.0.1:\(port)/callback" }

    var authorizationURL: URL {
        authorizationURL(
            at: URL(string: "https://accounts.spotify.com/authorize")!,
            scope: features.flatMap(\.scopes).sorted().joined(separator: " "))
    }

    func authorizationURL(at endpoint: URL, scope: String) -> URL {
        var fields = [
            "response_type": "code",
            "client_id": clientID,
            "redirect_uri": redirectURI,
            "state": state,
            "code_challenge_method": "S256",
            "code_challenge": Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8)))),
        ]
        if !scope.isEmpty { fields["scope"] = scope }
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = SpotifyHTTP.query(fields)
        return components.url!
    }

    func exchange(_ code: String) -> URLRequest {
        SpotifyHTTP.token([
            "grant_type": "authorization_code", "code": code, "client_id": clientID,
            "redirect_uri": redirectURI, "code_verifier": verifier,
        ])
    }

    private static func random(_ count: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw SpotifyError.invalidCallback
        }
        return base64url(Data(bytes))
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct SpotifyCallback {
    let port: UInt16
    private var expectedState: String?

    init(_ grant: PKCE) {
        expectedState = grant.state
        port = grant.port
    }

    // Unrelated browser requests, such as /favicon.ico, do not consume the grant.
    mutating func consume(_ header: String) throws -> String? {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0",
            hosts.count == 1, hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == "127.0.0.1:\(port)",
            parts[1].hasPrefix("/callback?"),
            let url = URLComponents(string: String(parts[1]), encodingInvalidCharacters: false),
            url.percentEncodedPath == "/callback", url.fragment == nil
        else { return nil }

        defer { expectedState = nil }
        let fields = url.queryItems ?? []
        let states = fields.filter { $0.name == "state" }
        guard let expectedState, states.count == 1, states[0].value == expectedState else {
            throw SpotifyError.invalidCallback
        }
        if fields.contains(where: { $0.name == "error" }) { throw SpotifyError.denied }
        let codes = fields.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes[0].value, !code.isEmpty else {
            throw SpotifyError.invalidCallback
        }
        return code
    }
}

enum SpotifyLoopback {
    private enum Event: Sendable {
        case ready
        case accept(NWConnection)
        case bytes(NWConnection, Data, ended: Bool)
        case replied(Result<String, SpotifyError>)
    }

    static func authorize(
        _ grant: PKCE, timeout: Duration = .seconds(120), authorizationURL: URL? = nil,
        open: @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) async throws -> String {
        try Task.checkCancellation()
        guard let port = NWEndpoint.Port(rawValue: grant.port) else { throw SpotifyError.invalidPort }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.requiredInterfaceType = .loopback
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch { throw SpotifyError.listener }

        let (events, sink) = AsyncThrowingStream<Event, any Error>.makeStream()
        let queue = DispatchQueue(label: "app.cadence.spotify.callback")
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: sink.yield(.ready)
            case .failed(let error), .waiting(let error):
                sink.finish(throwing: error == .posix(.EADDRINUSE) ? SpotifyError.portInUse : SpotifyError.listener)
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            if case .terminated = sink.yield(.accept(connection)) { connection.cancel() }
        }
        var callback = SpotifyCallback(grant)
        var clients: [ObjectIdentifier: NWConnection] = [:]
        var buffers: [ObjectIdentifier: Data] = [:]
        var accepted = false
        let deadline = Task {
            try await Task.sleep(for: timeout)
            sink.finish(throwing: SpotifyError.timeout)
        }
        defer {
            deadline.cancel()
            sink.finish()
            listener.cancel()
            for connection in clients.values { connection.cancel() }
        }

        func receive(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { bytes, _, end, error in
                sink.yield(.bytes(connection, bytes ?? Data(), ended: end || error != nil))
            }
        }

        listener.start(queue: queue)
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready:
                guard await open(authorizationURL ?? grant.authorizationURL) else { throw SpotifyError.browser }
            case .accept(let connection):
                guard !accepted, clients.count < 8,
                    case .hostPort(.ipv4(let peer), _) = connection.endpoint, peer == .loopback
                else {
                    connection.cancel()
                    continue
                }
                clients[ObjectIdentifier(connection)] = connection
                connection.start(queue: queue)
                receive(connection)
            case .bytes(let connection, let bytes, let ended):
                let key = ObjectIdentifier(connection)
                buffers[key, default: Data()].append(bytes)
                guard !accepted, let data = buffers[key], data.count <= 16_384 else {
                    clients.removeValue(forKey: key)?.cancel()
                    buffers[key] = nil
                    continue
                }
                guard let end = data.range(of: Data("\r\n\r\n".utf8))?.lowerBound else {
                    if ended {
                        clients.removeValue(forKey: key)?.cancel()
                        buffers[key] = nil
                    } else {
                        receive(connection)
                    }
                    continue
                }
                buffers[key] = nil
                let result: Result<String, SpotifyError>
                do {
                    guard let code = try callback.consume(String(decoding: data[..<end], as: UTF8.self)) else {
                        clients[key] = nil
                        reply(to: connection, success: false) {}
                        continue
                    }
                    result = .success(code)
                } catch {
                    result = .failure(error as? SpotifyError ?? .invalidCallback)
                }
                accepted = true
                listener.cancel()
                reply(to: connection, success: (try? result.get()) != nil) { sink.yield(.replied(result)) }
            case .replied(let result):
                return try result.get()
            }
        }
        throw CancellationError()
    }

    private static func reply(to connection: NWConnection, success: Bool, completion: @escaping @Sendable () -> Void) {
        let status = success ? "200 OK" : "400 Bad Request"
        let message =
            success ? "Return to Cadence to finish connecting." : "Sign-in failed. Return to Cadence and try again."
        let header = [
            "HTTP/1.1 \(status)", "Content-Type: text/plain; charset=utf-8", "Content-Length: \(message.utf8.count)",
            "Cache-Control: no-store", "Referrer-Policy: no-referrer", "Connection: close", "", message,
        ].joined(separator: "\r\n")
        connection.send(
            content: Data(header.utf8),
            completion: .contentProcessed { _ in
                connection.cancel()
                completion()
            })
    }
}
