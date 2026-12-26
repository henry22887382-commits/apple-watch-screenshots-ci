import Foundation

public struct HTTPResult: Sendable {
    public let statusCode: Int
    public let body: Data
    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public enum TransportError: Error, Equatable {
    case badBaseURL
    case responseTooLarge
    case notHTTP
}

/// Injectable network layer so the upload and pairing logic can be unit-tested without a server.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResult
}

/// Builds request URLs from the configured base URL with the same rules as Wear OS:
/// HTTPS only, no user info, no query, no fragment, path prefix kept.
/// The one exception is plain HTTP to the loopback address 127.0.0.1, which never leaves the device. CI uses it
/// to reach a stand-in server on the same machine; no real server is reachable that way.
public enum ServerURL {
    public static func make(base: String, path: String) throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let host = components.host, !host.isEmpty,
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || (scheme == "http" && host == "127.0.0.1"),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            throw TransportError.badBaseURL
        }
        var out = components
        var prefix = components.path
        while prefix.hasSuffix("/") { prefix.removeLast() }
        out.path = prefix + path
        guard let url = out.url else { throw TransportError.badBaseURL }
        return url
    }
}

/// URLSession transport: no cookies, no cache, no redirects, 64 KiB response limit.
public final class URLSessionTransport: NSObject, HTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    public static let maxResponseBytes = 64 * 1024
    private let session: URLSession

    public override init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        super.init()
    }

    public func send(_ request: URLRequest) async throws -> HTTPResult {
        let (data, response) = try await session.data(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else { throw TransportError.notHTTP }
        guard data.count <= Self.maxResponseBytes else { throw TransportError.responseTooLarge }
        return HTTPResult(statusCode: http.statusCode, body: data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
