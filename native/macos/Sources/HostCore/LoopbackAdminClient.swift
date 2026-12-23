import Foundation

public enum LoopbackClientError: Error, Sendable, Equatable, CustomStringConvertible {
    case missingAdminToken
    case invalidURL
    case httpError(statusCode: Int, serverError: String?)
    case invalidResponse

    public var description: String {
        switch self {
        case .missingAdminToken:
            return "missing-admin-token"
        case .invalidURL:
            return "invalid-url"
        case .httpError(let statusCode, let serverError):
            if let serverError, !serverError.isEmpty {
                return "http-\(statusCode): \(serverError)"
            }
            return "http-\(statusCode)"
        case .invalidResponse:
            return "invalid-response"
        }
    }
}

public actor LoopbackAdminClient {
    private let port: UInt16
    private let dataDir: String
    private let session: URLSession
    private var cachedToken: String?
    private var cachedActiveScopeJSON: Data?

    public init(port: UInt16, dataDir: String, session: URLSession? = nil) {
        self.port = port
        self.dataDir = dataDir
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            config.httpCookieStorage = nil
            self.session = URLSession(configuration: config)
        }
    }

    public func fetchStatus(includePermissions: Bool) async throws -> ObservedStatus {
        let query = includePermissions ? "permissions=1" : "permissions=0"
        let data = try await send(method: "GET", path: "/api/status?\(query)", body: nil, timeoutSeconds: 4)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func authorizeKeychain() async throws -> ObservedStatus {
        let data = try await send(method: "POST", path: "/api/key/authorize", body: Data("{}".utf8), timeoutSeconds: 65)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func initializeKey() async throws -> ObservedStatus {
        let data = try await send(method: "POST", path: "/api/key/init", body: Data("{}".utf8), timeoutSeconds: 60)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func startCapture() async throws -> ObservedStatus {
        let body = cachedActiveScopeJSON ?? Data("{}".utf8)
        let data = try await send(method: "POST", path: "/api/capture/start", body: body, timeoutSeconds: 15)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func pauseCapture() async throws -> ObservedStatus {
        let data = try await send(method: "POST", path: "/api/capture/pause", body: Data("{}".utf8), timeoutSeconds: 10)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func resumeCapture() async throws -> ObservedStatus {
        let data = try await send(method: "POST", path: "/api/capture/resume", body: Data("{}".utf8), timeoutSeconds: 15)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func stopCapture() async throws -> ObservedStatus {
        let data = try await send(method: "POST", path: "/api/capture/stop", body: Data("{}".utf8), timeoutSeconds: 10)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func reloadCollector() async throws -> ObservedStatus {
        let payload = Data("{\"mode\":\"collector\"}".utf8)
        let data = try await send(method: "POST", path: "/api/service/reload", body: payload, timeoutSeconds: 15)
        let parsed = try parseStatus(data)
        return parsed.status
    }

    public func cachedScopeForTesting() -> Data? {
        cachedActiveScopeJSON
    }

    private func parseStatus(_ data: Data) throws -> ParsedStatusResponse {
        do {
            let parsed = try StatusResponseParser.parse(data)
            if let scope = parsed.activeScopeJSON {
                cachedActiveScopeJSON = scope
            }
            return parsed
        } catch {
            throw LoopbackClientError.invalidResponse
        }
    }

    private func loadToken(forceRefresh: Bool) throws -> String {
        if !forceRefresh, let token = cachedToken {
            return token
        }
        guard let fresh = AdminTokenReader.readToken(dataDir: dataDir) else {
            cachedToken = nil
            throw LoopbackClientError.missingAdminToken
        }
        cachedToken = fresh
        return fresh
    }

    private func send(
        method: String,
        path: String,
        body: Data?,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        let token = try loadToken(forceRefresh: false)
        let first = try await performRequest(
            method: method,
            path: path,
            body: body,
            token: token,
            timeoutSeconds: timeoutSeconds
        )
        if first.statusCode == 401 {
            // Admin token may have been rotated on disk; reload once and retry.
            let refreshed = try loadToken(forceRefresh: true)
            let second = try await performRequest(
                method: method,
                path: path,
                body: body,
                token: refreshed,
                timeoutSeconds: timeoutSeconds
            )
            return try validateHTTPResponse(second)
        }
        return try validateHTTPResponse(first)
    }

    private func performRequest(
        method: String,
        path: String,
        body: Data?,
        token: String,
        timeoutSeconds: TimeInterval
    ) async throws -> (statusCode: Int, data: Data) {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw LoopbackClientError.invalidURL
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LoopbackClientError.invalidResponse
        }
        return (http.statusCode, data)
    }

    private func validateHTTPResponse(_ response: (statusCode: Int, data: Data)) throws -> Data {
        guard (200...299).contains(response.statusCode) else {
            var serverError: String? = nil
            if let obj = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
               let err = obj["error"] as? String {
                serverError = err
            }
            throw LoopbackClientError.httpError(statusCode: response.statusCode, serverError: serverError)
        }
        return response.data
    }
}
