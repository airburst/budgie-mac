import Foundation
import Testing
@testable import BudgieMacKit

/// Answers requests in place of the network, and records them.
final class StubServer: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]
        /// Fail with this instead of answering.
        var error: URLError?
    }

    nonisolated(unsafe) static var answer = Answer()
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []

    static func reset(_ answer: Answer) {
        self.answer = answer
        requests = []
        bodies = []
    }

    static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Answer {
        Answer(status: status, body: Data(text.utf8), headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a })
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        // URLSession moves the body into a stream before a URLProtocol sees it.
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            Self.bodies.append(data)
        } else {
            Self.bodies.append(request.httpBody ?? Data())
        }
        let answer = Self.answer
        if let error = answer.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("S-070: sync server calls", .serialized)
struct SyncServerTests {
    static let device = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
    static let token = DeviceToken("q9bV0n4yG2kO8wJm3tXr7cLs1eHp5uAz6dFi0gNy4Bk")

    private func server(timeout: TimeInterval = 30) throws -> SyncServer {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return try SyncServer(address: "https://budgie-sync-staging.example.workers.dev", session: SyncServer.session(configuration: configuration), timeout: timeout)
    }

    private var lastRequest: URLRequest? { StubServer.requests.last }
    private var lastBody: [String: Any]? {
        StubServer.bodies.last.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    @Test("Only https addresses, or http on this Mac for a development server")
    func addresses() throws {
        #expect(try SyncServer(address: "https://budgie-sync.example.workers.dev").baseURL.absoluteString == "https://budgie-sync.example.workers.dev/")
        #expect(try SyncServer(address: "http://localhost:8787/").baseURL.absoluteString == "http://localhost:8787/")
        #expect(throws: SyncServerError.badAddress("not https")) { try SyncServer(address: "http://budgie-sync.example.workers.dev") }
        #expect(throws: SyncServerError.self) { try SyncServer(address: "budgie-sync") }
        #expect(throws: SyncServerError.self) { try SyncServer(address: "") }
    }

    @Test("Health")
    func health() async throws {
        StubServer.reset(StubServer.json(200, #"{"status":"ok","formatVersion":1,"contractVersion":"1","extra":true}"#))
        let health = try await server().health()
        #expect(health == SyncHealth(status: "ok", formatVersion: 1, contractVersion: "1"))
        #expect(lastRequest?.httpMethod == "GET")
        #expect(lastRequest?.url?.absoluteString == "https://budgie-sync-staging.example.workers.dev/v1/health")
        #expect(lastRequest?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Enrol sends the code and device name, and keeps the token out of its description")
    func enrol() async throws {
        StubServer.reset(StubServer.json(201, #"{"deviceId":"\#(Self.device)","token":"\#(Self.token.value)","hasData":true}"#))
        let enrolment = try await server().enrol(code: "7KQ2-M9XD", deviceName: "Mark's Mac")
        #expect(enrolment.deviceID == Self.device && enrolment.token == Self.token && enrolment.hasData)
        #expect(lastRequest?.httpMethod == "POST" && lastRequest?.url?.path == "/v1/enrol")
        #expect(lastRequest?.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(lastBody?["code"] as? String == "7KQ2-M9XD" && lastBody?["deviceName"] as? String == "Mark's Mac")
        for text in ["\(enrolment)", String(describing: enrolment.token), String(reflecting: enrolment.token), "\(Mirror(reflecting: enrolment).children.map { "\($0.value)" })"] {
            #expect(!text.contains(Self.token.value), "\(text)")
        }
    }

    @Test("A wrong code is bad_code")
    func badCode() async throws {
        StubServer.reset(StubServer.json(400, #"{"error":"bad_code","message":"That code is not valid."}"#))
        await #expect(throws: SyncServerError.server(status: 400, code: "bad_code", retryAfter: nil)) {
            try await server().enrol(code: "NOPE", deviceName: "Mac")
        }
        #expect(SyncServerError.server(status: 400, code: "bad_code", retryAfter: nil).kind == .badCode)
    }

    @Test("Sync sends the format, cursor and push with the token, and reads the pull and rejections")
    func sync() async throws {
        let pulled = #"{"tbl":"payees","publicId":"c4d5e6f7-0a1b-4c2d-8e3f-9a0b1c2d3e4f","hlc":"001795342480000:00000:9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50","deleted":false,"payload":{"publicId":"c4d5e6f7-0a1b-4c2d-8e3f-9a0b1c2d3e4f","createdAt":"2026-11-22 10:14:40","updatedAt":"2026-11-22 10:14:40","deletedAt":null,"name":"Tesco","categoryPublicId":null,"amount":null}}"#
        StubServer.reset(StubServer.json(200, #"{"formatVersion":1,"cursor":"1:42","more":true,"pull":[\#(pulled)],"rejected":[{"tbl":"transactions","publicId":"6f1c2a9e-3b4d-4e5f-8a7b-1c2d3e4f5a6b","reason":"drift"}]}"#))
        let hlc = try #require(HLC(wall: 1_795_342_530_000, counter: 0, deviceID: Self.device))
        let push = SyncEnvelope(hlc: hlc, payload: SyncCodec.fields(of: Payee(name: "Coop")))
        let response = try await server().sync(cursor: "0", push: [push], token: Self.token)
        #expect(response.formatVersion == 1 && response.cursor == "1:42" && response.more)
        #expect(response.pull.map(\.payload["name"]) == [.string("Tesco")])
        #expect(response.rejected == [SyncRejection(tbl: "transactions", publicId: "6f1c2a9e-3b4d-4e5f-8a7b-1c2d3e4f5a6b", reason: "drift")])
        #expect(lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token.value)")
        #expect(lastBody?["formatVersion"] as? Int == 1 && lastBody?["cursor"] as? String == "0")
        let sent = try #require(lastBody?["push"] as? [[String: Any]])
        #expect(sent.count == 1 && sent[0]["tbl"] as? String == "payees" && sent[0]["hlc"] as? String == hlc.text)
    }

    @Test("A bad envelope in the pull refuses the whole answer before anything is applied")
    func badPull() async throws {
        StubServer.reset(StubServer.json(200, #"{"formatVersion":1,"cursor":"1:42","more":false,"pull":[{"tbl":"settings","publicId":"c4d5e6f7-0a1b-4c2d-8e3f-9a0b1c2d3e4f","hlc":"x","deleted":false,"payload":{}}],"rejected":[]}"#))
        await #expect(throws: SyncRowError.self) { try await server().sync(cursor: "0", push: [], token: Self.token) }
    }

    @Test("An answer that isn't the contract's is bad_response", arguments: [
        "<html>Error 1102</html>", #"{"formatVersion":1}"#, #"{"formatVersion":"1","cursor":"1","more":false,"pull":[],"rejected":[]}"#,
    ])
    func badResponse(_ body: String) async throws {
        StubServer.reset(StubServer.json(200, body))
        await #expect(throws: SyncServerError.server(status: 200, code: "bad_response", retryAfter: nil)) {
            try await server().sync(cursor: "0", push: [], token: Self.token)
        }
    }

    @Test("Device code, device list, remove device and delete data")
    func devices() async throws {
        let server = try server()
        StubServer.reset(StubServer.json(201, #"{"code":"7KQ2-M9XD","expiresAt":"2026-11-22T10:25:00.000Z"}"#))
        let code = try await server.createDeviceCode(token: Self.token)
        #expect(code.code == "7KQ2-M9XD" && code.expiresAt == Date(timeIntervalSince1970: 1_795_343_100))
        #expect(lastRequest?.httpMethod == "POST" && lastRequest?.url?.path == "/v1/devices/code")

        StubServer.reset(StubServer.json(200, #"{"lastSnapshotAt":"2026-11-22T03:00:04.000Z","devices":[{"id":"9d2f4b61-0c3e-4a5d-8f7a-6b1c2d3e4f50","name":"MacBook Air","createdAt":"2026-11-20T18:02:11.000Z","lastSeenAt":null,"current":false},{"id":"\#(Self.device)","name":"Mark's iPhone","createdAt":"2026-11-22T10:10:03.000Z","lastSeenAt":"2026-11-22T10:15:31.000Z","current":true}]}"#))
        let list = try await server.devices(token: Self.token)
        #expect(list.devices.map(\.name) == ["MacBook Air", "Mark's iPhone"])
        #expect(list.devices[0].lastSeenAt == nil && list.devices[1].current && list.lastSnapshotAt != nil)
        StubServer.reset(StubServer.json(200, #"{"devices":[]}"#))
        #expect(try await server.devices(token: Self.token).lastSnapshotAt == nil)

        StubServer.reset(StubServer.Answer(status: 204))
        try await server.removeDevice(id: Self.device, token: Self.token)
        #expect(lastRequest?.httpMethod == "DELETE" && lastRequest?.url?.path == "/v1/devices/\(Self.device)")
        await #expect(throws: SyncServerError.self) { try await server.removeDevice(id: "../data", token: Self.token) }

        StubServer.reset(StubServer.json(200, #"{"deletedRows":1834,"deletedSnapshots":12,"timeTravelRetentionDays":7}"#))
        let deletion = try await server.deleteData(token: Self.token)
        #expect(deletion == SyncDataDeletion(deletedRows: 1834, deletedSnapshots: 12, timeTravelRetentionDays: 7))
        #expect(lastRequest?.httpMethod == "DELETE" && lastRequest?.url?.path == "/v1/data")
        #expect(lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token.value)")
    }

    @Test("Every request has a timeout")
    func timeout() async throws {
        StubServer.reset(StubServer.json(200, #"{"status":"ok","formatVersion":1,"contractVersion":"1"}"#))
        _ = try await server(timeout: 12).health()
        #expect(lastRequest?.timeoutInterval == 12)
        _ = try await server().health()
        #expect(lastRequest?.timeoutInterval == 30)
    }

    @Test("No answer is offline: network, timeout, DNS, TLS, or a redirect", arguments: [
        URLError.Code.notConnectedToInternet, .timedOut, .cannotFindHost, .secureConnectionFailed,
    ])
    func offline(_ code: URLError.Code) async throws {
        StubServer.reset(StubServer.Answer(error: URLError(code)))
        do {
            _ = try await server().health()
            Issue.record("no error")
        } catch let error as SyncServerError {
            #expect(error.kind == .offline && error.isRetryable)
        }
    }

    @Test("A redirect is never followed")
    func redirect() async throws {
        StubServer.reset(StubServer.Answer(status: 302, headers: ["Location": "https://elsewhere.example/v1/health"]))
        do {
            _ = try await server().health()
            Issue.record("no error")
        } catch let error as SyncServerError {
            #expect(error == .offline("redirect refused"))
        }
        #expect(StubServer.requests.count == 1)
    }

    @Test("Errors map as SPEC 2.4 and 10.6", arguments: [
        (429, #"{"error":"rate_limited","message":"Slow down","retryAfter":30}"#, [:], SyncServerError.Kind.rateLimited, 30, true),
        (503, #"{"error":"daily_limit","retryAfter":3600}"#, [:], .dailyLimit, 3600, true),
        (429, "", ["Retry-After": "45"], .rateLimited, 45, true),
        (409, #"{"error":"format_too_old","formatVersion":2}"#, [:], .updateNeeded, nil, false),
        (401, #"{"error":"bad_token"}"#, [:], .disconnected, nil, false),
        (401, #"{"error":"revoked"}"#, [:], .disconnected, nil, false),
        (409, #"{"error":"data_reset"}"#, [:], .dataReset, nil, false),
        (500, #"{"error":"server_error"}"#, [:], .error, nil, true),
        (502, "<html>Bad gateway</html>", [:], .error, nil, true),
        (413, #"{"error":"too_many_envelopes"}"#, [:], .error, nil, false),
        (400, #"{"error":"bad_request"}"#, [:], .error, nil, false),
        (404, "", [:], .error, nil, false),
    ] as [(Int, String, [String: String], SyncServerError.Kind, Int?, Bool)])
    func errors(status: Int, body: String, headers: [String: String], kind: SyncServerError.Kind, retryAfter: Int?, retryable: Bool) async throws {
        StubServer.reset(StubServer.json(status, body, headers: headers))
        do {
            _ = try await server().sync(cursor: "1:42", push: [], token: Self.token)
            Issue.record("no error")
        } catch let error as SyncServerError {
            #expect(error.kind == kind && error.retryAfter == retryAfter && error.isRetryable == retryable, "\(error)")
            if status == 502 { #expect(error.code == "server_error") }
            if status == 404 { #expect(error.code == "unknown") }
            #expect(!"\(error)".contains(Self.token.value))
        }
    }

    @Test("Retry-After as an HTTP date")
    func retryAfterDate() {
        let now = Date(timeIntervalSince1970: 1_795_343_400)
        #expect(SyncServer.retryAfterHeader("Sun, 22 Nov 2026 10:31:00 GMT", now: now) == 60)
        #expect(SyncServer.retryAfterHeader("soon", now: now) == nil)
        #expect(SyncServer.retryAfterHeader(nil, now: now) == nil)
    }

    /// Runs against a real server when `SYNC_LIVE_URL` and `SYNC_LIVE_CODE` are
    /// set (an unused staging invite). Enrols, lists devices, makes a device
    /// code, then signs this test device out again. Never syncs or deletes data.
    @Test("Live: enrol with an invite, list devices, sign out", .enabled(if: ProcessInfo.processInfo.environment["SYNC_LIVE_CODE"] != nil))
    func live() async throws {
        let environment = ProcessInfo.processInfo.environment
        let server = try SyncServer(address: try #require(environment["SYNC_LIVE_URL"]))
        let health = try await server.health()
        #expect(health.status == "ok" && health.formatVersion == SyncContract.formatVersion)
        do {
            _ = try await server.enrol(code: "0000-0000-0000", deviceName: "BudgieMac live test")
            Issue.record("a made-up code enrolled")
        } catch {
            #expect(error.code == "bad_code", "\(error)")
        }
        let enrolment = try await server.enrol(code: try #require(environment["SYNC_LIVE_CODE"]), deviceName: "BudgieMac live test")
        #expect(HLC.isDeviceID(enrolment.deviceID))
        let list = try await server.devices(token: enrolment.token)
        #expect(list.devices.contains { $0.id == enrolment.deviceID && $0.current })
        let code = try await server.createDeviceCode(token: enrolment.token)
        #expect(code.code.count == 9 && code.expiresAt > .now)
        try await server.removeDevice(id: enrolment.deviceID, token: enrolment.token)
        do {
            _ = try await server.devices(token: enrolment.token)
            Issue.record("a signed-out device still works")
        } catch {
            #expect(error.kind == .disconnected, "\(error)")
        }
        print("LIVE enrolled \(enrolment.deviceID) (hasData \(enrolment.hasData)), \(list.devices.count) devices, signed out")
    }
}

@Suite("S-070: the device token in the Keychain", .serialized)
struct SyncKeychainTests {
    /// A service of its own, so the test never touches the app's token.
    private let keychain = SyncKeychain(service: "net.fairhursts.budgiemac.sync.tests")

    @Test("The token is saved, read, replaced and removed")
    func roundTrip() throws {
        try keychain.delete()
        #expect(try keychain.load() == nil)
        try keychain.save(DeviceToken("first-token"))
        #expect(try keychain.load() == DeviceToken("first-token"))
        try keychain.save(DeviceToken("second-token"))
        #expect(try keychain.load() == DeviceToken("second-token"))
        try keychain.delete()
        #expect(try keychain.load() == nil)
        try keychain.delete()
    }

    @Test("The app's token is kept apart from the tests'")
    func separate() {
        #expect(SyncKeychain.app.service == "net.fairhursts.budgiemac.sync" && keychain.service != SyncKeychain.app.service)
    }
}
