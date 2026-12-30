import Foundation

struct CatalogProblem: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }

    static let access = Self("Open the dataset on Hugging Face and accept GD Studio’s terms with the same account.")
    static let signIn = Self("Connect to Hugging Face again to continue. Any downloaded parts are safe.")
    static let retry = Self("Hugging Face couldn’t provide the file. Check your connection and try again.")
    static let unavailable = Self("Reconnect the catalog drive or choose its folder again.")
    static let occupied = Self("Cadence can’t use this folder. Choose another location to keep your files safe.")
    static let space = Self("Free some space on this drive and try again.")
}

protocol CatalogAccess: Sendable {
    func connect(clientFile: URL) async throws -> String
    func checkAccess(token: String) async throws
}

struct CatalogHub: CatalogAccess {
    static let dataset = URL(string: "https://huggingface.co/datasets/GD-Studio/embeat_45m_spotify_tracks")!
    private static let oauth = URL(string: "https://huggingface.co/oauth")!
    private static let scope = "gated-repos"
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
    }()

    // Resolve requests redirect to short-lived signed CDN URLs. Rebuild the GET with
    // just the range, never forward the bearer, the OAuth body or a user's cookies.
    static func redirect(_ original: URLRequest, to url: URL) -> URLRequest? {
        guard original.httpMethod == "GET", let range = original.value(forHTTPHeaderField: "Range"),
            url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
            let host = url.host()?.lowercased(),
            host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
        else { return nil }
        var request = URLRequest(url: url)
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
        ) async -> URLRequest? {
            guard let original = task.originalRequest, let url = request.url else { return nil }
            return CatalogHub.redirect(original, to: url)
        }
    }

    // Only the public installation ID survives quitting. There is no client secret.
    private static func clientID(at file: URL) async throws -> String {
        if let id = try? String(contentsOf: file, encoding: .utf8),
            id.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil { return id }
        var request = URLRequest(url: oauth.appending(path: "register"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Cadence", "client_uri": "https://github.com/sderosiaux/awesome-spotify",
            "redirect_uris": ["http://127.0.0.1:43822/callback"],
            "grant_types": ["authorization_code"], "response_types": ["code"],
            "token_endpoint_auth_method": "none", "scope": scope,
        ])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode),
            let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = fields["client_id"] as? String, fields["scope"] as? String == scope,
            fields["token_endpoint_auth_method"] as? String == "none"
        else { throw CatalogProblem("Hugging Face couldn’t register Cadence. Try connecting again later.") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try id.write(to: file, atomically: true, encoding: .utf8)
        return id
    }

    func connect(clientFile: URL) async throws -> String {
        let id = try await Self.clientID(at: clientFile)
        let grant = try PKCE(clientID: id, port: .random(in: 49152...65535), features: [])
        let url = grant.authorizationURL(at: Self.oauth.appending(path: "authorize"), scope: Self.scope)
        let code = try await SpotifyLoopback.authorize(grant, timeout: .seconds(300), authorizationURL: url)
        var request = URLRequest(url: Self.oauth.appending(path: "token"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(SpotifyHTTP.query([
            "grant_type": "authorization_code", "code": code, "client_id": id,
            "redirect_uri": grant.redirectURI, "code_verifier": grant.verifier,
        ]).utf8)
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = fields["access_token"] as? String, !token.isEmpty
        else {
            if let http = response as? HTTPURLResponse, [400, 401].contains(http.statusCode) {
                try? FileManager.default.removeItem(at: clientFile)
            }
            throw CatalogProblem.signIn
        }
        return token
    }

    func checkAccess(token: String) async throws {
        var request = URLRequest(url: CatalogFile.sources[0].url)
        request.httpMethod = "HEAD"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CatalogProblem.retry }
        // A granted LFS file resolves to the CDN. Don't follow the redirect or fetch any body.
        if http.statusCode == 200 { return }
        if [301, 302, 303, 307, 308].contains(http.statusCode),
            http.value(forHTTPHeaderField: "X-Linked-Size") == String(CatalogFile.sources[0].bytes) { return }
        throw Self.failure(http)
    }

    static func failure(_ response: HTTPURLResponse) -> CatalogProblem {
        if response.value(forHTTPHeaderField: "X-Error-Code") == "GatedRepo" { return .access }
        switch response.statusCode {
        case 401: return .signIn
        case 403 where response.url?.host() == "huggingface.co": return .access
        case 429: return CatalogProblem("Hugging Face is limiting requests. Wait a few minutes before resuming.")
        default: return .retry
        }
    }

    static func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse) {
        let (tmp, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tmp)
            throw CatalogProblem.retry
        }
        return (tmp, http)
    }
}
