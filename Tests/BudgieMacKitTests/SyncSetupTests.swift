import Foundation
import SwiftData
import Testing
@testable import BudgieMacKit

/// S-073: turning sync on: consent, then a code.
@MainActor
@Suite("S-073: turn on sync", .serialized)
struct SyncSetupTests {
    private final class Holder { var container: ModelContainer?; var tracker: SyncTracker? }
    private let holder = Holder()
    private let keychain = SyncKeychain(service: "net.fairhursts.budgiemac.sync.tests.setup")
    static let device = "3c9a1e52-7d4b-4f0e-9b6a-2e8d5c1f0a47"
    static let address = "https://sync.example.com"

    private func store() throws -> ModelContext {
        let container = try BudgieSchema.inMemory()
        holder.container = container
        holder.tracker = SyncTracker(context: container.mainContext)
        try? keychain.delete()
        return container.mainContext
    }

    private func connect(_ context: ModelContext, code: String = "ABCD-EFGH", name: String = "Mark's Mac",
                         result: Result<SyncEnrolment, SyncServerError>, calls: inout Int) async throws(SyncSetupError) -> SyncEnrolment {
        var count = 0
        defer { calls += count }
        return try await SyncSetup.connect(code: code, deviceName: name, serverAddress: Self.address, in: context,
                                           tracker: holder.tracker!, keychain: keychain) { _, _ throws(SyncServerError) in
            count += 1
            return try result.get()
        }
    }

    private var enrolment: SyncEnrolment { SyncEnrolment(deviceID: Self.device, token: DeviceToken("token-1"), hasData: true) }

    @Test("Nothing is sent before consent; consent records its time and the app version, and leaves sync off")
    func consentFirst() async throws {
        let context = try store()
        var calls = 0
        await #expect(throws: SyncSetupError.consentRequired) { try await connect(context, result: .success(enrolment), calls: &calls) }
        #expect(calls == 0)
        let agreed = Date(timeIntervalSince1970: 1_795_343_400)
        try SyncSetup.recordConsent(in: context, appVersion: "1.3.0", now: agreed)
        let state = try #require(SyncState.current(in: context))
        #expect(state.consentAt == agreed && state.consentAppVersion == "1.3.0")
        #expect(!state.enabled && state.deviceID == nil)
        // Nothing is tracked yet.
        context.insert(Payee(name: "Coop"))
        try context.save()
        #expect(try context.fetch(FetchDescriptor<Payee>()).first?.syncDirty == false)
    }

    @Test("A code connects this Mac: the token goes to the Keychain, the device to the sync state, and changes are tracked")
    func connects() async throws {
        let context = try store()
        try SyncSetup.recordConsent(in: context, appVersion: "1.3.0")
        var calls = 0
        let result = try await connect(context, code: "  abcd-efgh ", name: " Mark's Mac ", result: .success(enrolment), calls: &calls)
        #expect(result.hasData && calls == 1)
        let state = try #require(SyncState.current(in: context))
        #expect(state.enabled && state.deviceID == Self.device && state.deviceName == "Mark's Mac" && state.serverURL == Self.address)
        #expect(state.cursor == nil)
        #expect(try keychain.load() == DeviceToken("token-1"))
        context.insert(Payee(name: "Coop"))
        try context.save()
        #expect(try context.fetch(FetchDescriptor<Payee>()).first?.syncDirty == true)
        await #expect(throws: SyncSetupError.alreadyConnected) { try await connect(context, result: .success(enrolment), calls: &calls) }
        #expect(calls == 1)
        try keychain.delete()
    }

    @Test("A wrong or used code, or no connection, says so and changes nothing", arguments: [
        SyncServerError.server(status: 400, code: "bad_code", retryAfter: nil), .offline("The Internet connection appears to be offline."),
        .server(status: 429, code: "rate_limited", retryAfter: 120),
    ])
    func refused(_ error: SyncServerError) async throws {
        let context = try store()
        try SyncSetup.recordConsent(in: context, appVersion: "1.3.0")
        var calls = 0
        await #expect(throws: SyncSetupError.server(error)) { try await connect(context, result: .failure(error), calls: &calls) }
        let state = try #require(SyncState.current(in: context))
        #expect(!state.enabled && state.deviceID == nil && state.deviceName == nil)
        #expect(try keychain.load() == nil)
        #expect(SyncSetup.message(for: .server(error)).contains(error.kind == .rateLimited ? "2 minutes" : "Nothing has been changed"))
    }

    @Test("A code and a device name are needed; the name is at most 100 characters", arguments: [("", "Mac"), ("ABCD", " "), ("ABCD", String(repeating: "x", count: 101))])
    func invalid(_ input: (String, String)) async throws {
        let context = try store()
        try SyncSetup.recordConsent(in: context, appVersion: "1.3.0")
        var calls = 0
        await #expect(throws: SyncSetupError.invalidInput) { try await connect(context, code: input.0, name: input.1, result: .success(enrolment), calls: &calls) }
        #expect(calls == 0)
    }

    @Test("The server address comes from the test environment, else Info.plist, and must be one SyncServer accepts")
    func address() {
        #expect(SyncSetup.serverAddress(info: nil, environment: [:]) == nil)
        #expect(SyncSetup.serverAddress(info: [SyncSetup.infoKey: ""], environment: [:]) == nil)
        #expect(SyncSetup.serverAddress(info: [SyncSetup.infoKey: "https://a.example"], environment: [:]) == "https://a.example")
        #expect(SyncSetup.serverAddress(info: [SyncSetup.infoKey: "https://a.example"], environment: ["APP_SYNC_SERVER_URL": "http://localhost:8787"]) == "http://localhost:8787")
        #expect(SyncSetup.serverAddress(info: [SyncSetup.infoKey: "http://a.example"], environment: [:]) == nil)
    }
}
