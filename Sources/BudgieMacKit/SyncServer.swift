import Foundation

// S-070: the sync server's endpoints (SPEC 2 and 9) over URLSession.
//
// HTTPS only (plain http for a local development server). Redirects are never
// followed, cookies never sent, nothing cached, and every request has a
// timeout. An answer with an error status becomes `SyncServerError.server`
// from the error body (SPEC 2.4), with `retryAfter` from the body or the
// `Retry-After` header; no answer at all (network, DNS, TLS, timeout, a
// redirect) is `.offline`. `kind` sorts errors the way SPEC 10.6 tells the
// app to react. The device token is never part of an error, a description or
// a log line.

/// A device token (SPEC 3.3). Prints as redacted, so it can't leak into logs.
public struct DeviceToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let value: String

    public init(_ value: String) { self.value = value }

    public var description: String { "DeviceToken(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum SyncServerError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No answer: network, DNS, TLS, timeout, or a redirect (never followed).
    case offline(String)
    /// The server answered with an error (SPEC 2.4), or a body that isn't the contract's (`bad_response`).
    case server(status: Int, code: String, retryAfter: Int?)
    /// The server address isn't usable (not https).
    case badAddress(String)

    /// The `offline` reason for a request that timed out.
    static let timedOut = "timed out"

    /// What the app does about it (SPEC 10.6).
    public enum Kind: String, Sendable {
        case offline, rateLimited, dailyLimit, updateNeeded, disconnected, dataReset, badCode, error
    }

    public var kind: Kind {
        switch self {
        case .offline: return .offline
        case .badAddress: return .error
        case .server(let status, let code, _):
            switch (status, code) {
            case (429, _): return .rateLimited
            case (503, "daily_limit"): return .dailyLimit
            case (409, "format_too_old"): return .updateNeeded
            case (401, _): return .disconnected
            case (409, "data_reset"): return .dataReset
            case (400, "bad_code"): return .badCode
            default: return .error
            }
        }
    }

    /// The contract's error code, or "offline" / "bad_address".
    public var code: String {
        switch self {
        case .offline: "offline"
        case .badAddress: "bad_address"
        case .server(_, let code, _): code
        }
    }

    /// Seconds to wait before trying again, when the server said.
    public var retryAfter: Int? {
        if case .server(_, _, let seconds) = self { seconds } else { nil }
    }

    /// Worth trying again later without the user doing anything.
    public var isRetryable: Bool {
        switch kind {
        case .offline, .rateLimited, .dailyLimit: true
        case .error: if case .server(let status, _, _) = self { status >= 500 } else { false }
        default: false
        }
    }

    public var description: String {
        switch self {
        case .offline(let reason): "offline: \(reason)"
        case .server(let status, let code, let retryAfter): "\(status) \(code)" + (retryAfter.map { ", retry after \($0) s" } ?? "")
        case .badAddress(let reason): "bad server address: \(reason)"
        }
    }
}

/// `GET /v1/health` (SPEC 9.1).
public struct SyncHealth: Equatable, Sendable, Decodable {
    public let status: String
    public let formatVersion: Int
    public let contractVersion: String
}

/// `POST /v1/enrol` (SPEC 9.2).
public struct SyncEnrolment: Equatable, Sendable, CustomStringConvertible {
    public let deviceID: String
    public let token: DeviceToken
    /// The server holds rows: offer Join, not Start (SPEC 11).
    public let hasData: Bool
    public var description: String { "SyncEnrolment(device \(deviceID), hasData \(hasData))" }
}

/// `POST /v1/devices/code` (SPEC 9.4).
public struct SyncDeviceCode: Equatable, Sendable, Decodable {
    public let code: String
    public let expiresAt: Date

    public init(code: String, expiresAt: Date) {
        self.code = code
        self.expiresAt = expiresAt
    }
}

/// `GET /v1/devices` (SPEC 9.5).
public struct SyncDeviceList: Equatable, Sendable, Decodable {
    public struct Device: Equatable, Sendable, Decodable {
        public let id: String
        public let name: String
        public let createdAt: Date
        public let lastSeenAt: Date?
        public let current: Bool

        public init(id: String, name: String, createdAt: Date, lastSeenAt: Date?, current: Bool) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
            self.lastSeenAt = lastSeenAt
            self.current = current
        }
    }
    /// Absent from older servers.
    public let lastSnapshotAt: Date?
    public let devices: [Device]
}

/// `DELETE /v1/data` (SPEC 9.7).
public struct SyncDataDeletion: Equatable, Sendable, Decodable {
    public let deletedRows: Int
    public let deletedSnapshots: Int
    public let timeTravelRetentionDays: Int

    public init(deletedRows: Int, deletedSnapshots: Int, timeTravelRetentionDays: Int) {
        self.deletedRows = deletedRows
        self.deletedSnapshots = deletedSnapshots
        self.timeTravelRetentionDays = timeTravelRetentionDays
    }
}

/// A pushed envelope the server refused (SPEC 9.3).
public struct SyncRejection: Equatable, Sendable, Decodable {
    public let tbl: String
    public let publicId: String
    /// "stale" or "drift".
    public let reason: String
}

/// `POST /v1/sync`'s answer (SPEC 9.3). The pull is checked envelope by
/// envelope; a bad one throws `SyncRowError` (SPEC 8.7) before anything is applied.
public struct SyncResponse: Equatable, Sendable {
    public let formatVersion: Int
    public let cursor: String
    public let more: Bool
    public let pull: [SyncEnvelope]
    public let rejected: [SyncRejection]

    public init(formatVersion: Int, cursor: String, more: Bool, pull: [SyncEnvelope], rejected: [SyncRejection]) {
        self.formatVersion = formatVersion
        self.cursor = cursor
        self.more = more
        self.pull = pull
        self.rejected = rejected
    }
}

public struct SyncServer: Sendable {
    public static let defaultTimeout: TimeInterval = 30

    public let baseURL: URL
    let session: URLSession
    let timeout: TimeInterval

    /// - Parameter address: the server's base URL, e.g. "https://budgie-sync.example.workers.dev".
    public init(address: String, session: URLSession = SyncServer.session(), timeout: TimeInterval = SyncServer.defaultTimeout) throws(SyncServerError) {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed.hasSuffix("/") ? trimmed : trimmed + "/"), let host = url.host(), !host.isEmpty else {
            throw .badAddress("not a URL")
        }
        let local = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard url.scheme == "https" || (url.scheme == "http" && local) else { throw .badAddress("not https") }
        baseURL = url
        self.session = session
        self.timeout = timeout
    }

    /// A session that sends no cookies, caches nothing and never follows a redirect.
    public static func session(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    // MARK: Endpoints

    public func health() async throws(SyncServerError) -> SyncHealth {
        try decode(SyncHealth.self, await send("GET", "v1/health", expect: 200))
    }

    public func enrol(code: String, deviceName: String) async throws(SyncServerError) -> SyncEnrolment {
        struct Body: Decodable { let deviceId: String; let token: String; let hasData: Bool }
        let body = try decode(Body.self, await send("POST", "v1/enrol", body: json(["code": .string(code), "deviceName": .string(deviceName)]), expect: 201))
        guard HLC.isDeviceID(body.deviceId), !body.token.isEmpty else { throw .server(status: 201, code: "bad_response", retryAfter: nil) }
        return SyncEnrolment(deviceID: body.deviceId, token: DeviceToken(body.token), hasData: body.hasData)
    }

    public func sync(formatVersion: Int = SyncContract.formatVersion, cursor: String, push: [SyncEnvelope], token: DeviceToken) async throws -> SyncResponse {
        let body = BudgieExport.JSON.object([
            ("formatVersion", .number(Decimal(formatVersion))), ("cursor", .string(cursor)), ("push", .array(push.map(\.json))),
        ])
        let data = try await send("POST", "v1/sync", token: token, body: Data(body.text.utf8), expect: 200)
        let bad = SyncServerError.server(status: 200, code: "bad_response", retryAfter: nil)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["formatVersion"] as? Int, let cursor = object["cursor"] as? String,
              let more = object["more"] as? Bool, let pull = object["pull"] as? [Any],
              let rejectedJSON = object["rejected"] as? [Any],
              let rejected = try? JSONDecoder().decode([SyncRejection].self, from: JSONSerialization.data(withJSONObject: rejectedJSON))
        else { throw bad }
        return SyncResponse(formatVersion: version, cursor: cursor, more: more,
                            pull: try pull.map { (raw: Any) throws(SyncRowError) in try SyncCodec.envelope(raw) }, rejected: rejected)
    }

    public func createDeviceCode(token: DeviceToken) async throws(SyncServerError) -> SyncDeviceCode {
        try decode(SyncDeviceCode.self, await send("POST", "v1/devices/code", token: token, body: Data("{}".utf8), expect: 201))
    }

    public func devices(token: DeviceToken) async throws(SyncServerError) -> SyncDeviceList {
        try decode(SyncDeviceList.self, await send("GET", "v1/devices", token: token, expect: 200))
    }

    public func removeDevice(id: String, token: DeviceToken) async throws(SyncServerError) {
        guard HLC.isDeviceID(id) else { throw .server(status: 400, code: "bad_request", retryAfter: nil) }
        _ = try await send("DELETE", "v1/devices/\(id)", token: token, expect: 204)
    }

    public func deleteData(token: DeviceToken) async throws(SyncServerError) -> SyncDataDeletion {
        try decode(SyncDataDeletion.self, await send("DELETE", "v1/data", token: token, expect: 200))
    }

    // MARK: One request

    private func json(_ fields: [String: BudgieExport.JSON]) -> Data {
        Data(BudgieExport.JSON.object(fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }).text.utf8)
    }

    /// Sends one request; returns the body when the status is `expect`.
    func send(_ method: String, _ path: String, token: DeviceToken? = nil, body: Data? = nil, expect: Int) async throws(SyncServerError) -> Data {
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw .offline(error.code == .timedOut ? SyncServerError.timedOut : error.localizedDescription)
        } catch {
            throw .offline(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw .offline("not an HTTP answer") }
        if (300..<400).contains(http.statusCode) { throw .offline("redirect refused") }
        guard http.statusCode == expect else { throw Self.error(status: http.statusCode, body: data, headers: http) }
        return data
    }

    static func error(status: Int, body: Data, headers: HTTPURLResponse) -> SyncServerError {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let code = object?["error"] as? String ?? (status >= 500 ? "server_error" : "unknown")
        let retryAfter = (object?["retryAfter"] as? Int) ?? retryAfterHeader(headers.value(forHTTPHeaderField: "Retry-After"))
        return .server(status: status, code: code, retryAfter: retryAfter)
    }

    /// Seconds from a `Retry-After` header: delta-seconds or an HTTP date.
    static func retryAfterHeader(_ value: String?, now: Date = .now) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = Int(value), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, Int(date.timeIntervalSince(now).rounded(.up)))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws(SyncServerError) -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an ISO 8601 date"))
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw .server(status: 200, code: "bad_response", retryAfter: nil)
        }
    }
}

/// Refuses every redirect (SPEC 2.1): the 3xx answer comes back as it is.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
