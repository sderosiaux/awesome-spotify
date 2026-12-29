import Foundation

struct SpotifyResponse: Sendable {
    let status: Int
    let data: Data
    let retryAfter: String?

    init(_ status: Int, data: Data = Data(), retryAfter: String? = nil) {
        self.status = status
        self.data = data
        self.retryAfter = retryAfter
    }

    func retryDate(from now: Date) -> Date {
        if let retryAfter {
            if let seconds = TimeInterval(retryAfter), seconds.isFinite, seconds >= 0 {
                return now.addingTimeInterval(seconds)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: retryAfter) { return max(now, date) }
        }
        return now.addingTimeInterval(60)
    }
}

protocol SpotifyTransport: Sendable {
    func send(_ request: URLRequest) async throws -> SpotifyResponse
}

struct SpotifyURLSession: SpotifyTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    func send(_ request: URLRequest) async throws -> SpotifyResponse {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SpotifyError.malformedResponse }
        return SpotifyResponse(http.statusCode, data: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }

    // Keep bearer headers and grant bodies on the two fixed Spotify origins.
    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }
}

enum SpotifyHTTP {
    static func query(_ fields: [String: String]) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted { $0.key < $1.key }.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: safe)!)"
        }.joined(separator: "&")
    }

    static func token(_ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(query(fields).utf8)
        return request
    }

    static func api(
        _ path: String, token: String, method: String = "GET", fields: [String: String] = [:], body: Data? = nil
    ) throws -> URLRequest {
        var components = URLComponents(string: "https://api.spotify.com/v1")!
        components.path += path
        if !fields.isEmpty { components.percentEncodedQuery = query(fields) }
        guard let url = components.url else { throw SpotifyError.invalidRequest }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }
}

extension Data {
    func spotifyDecoded<T: Decodable>(_ type: T.Type) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(type, from: self) } catch { throw SpotifyError.malformedResponse }
    }
}
