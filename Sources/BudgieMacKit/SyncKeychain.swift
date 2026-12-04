import Foundation
import Security

/// S-070: the device token lives in the Keychain (SPEC 3.3), never in the
/// store, backups, exports or logs.
///
/// A Keychain item belongs to the app's code signature. An ad-hoc signature
/// changes with every build, so macOS asks for the login password after each
/// rebuild; `build.sh` refuses ad-hoc signing once sync is on.
public struct SyncKeychain: Sendable {
    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let status: OSStatus
        public var description: String {
            "Keychain error \(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "unknown")"
        }
    }

    public static let app = SyncKeychain(service: "net.fairhursts.budgiemac.sync")

    public let service: String
    public let account: String

    public init(service: String, account: String = "device-token") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// Saves the token, replacing any earlier one.
    public func save(_ token: DeviceToken) throws(Failure) {
        let data = Data(token.value.utf8)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Failure(status: update) }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "BudgieMac sync device token"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    /// The saved token, or nil if there is none.
    public func load() throws(Failure) -> DeviceToken? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
            throw Failure(status: status == errSecSuccess ? errSecDecode : status)
        }
        return DeviceToken(text)
    }

    /// Removes the token; nothing happens if there is none.
    public func delete() throws(Failure) {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
