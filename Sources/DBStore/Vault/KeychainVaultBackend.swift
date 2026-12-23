import DBCore
import Foundation
import Security

/// One generic password item in the login keychain (D7). Only this app is in its access list, so macOS asks the user
/// before any other process can read it.
public struct KeychainVaultBackend: VaultBackend {
    /// The three Security calls in use, replaceable because the Keychain is out of reach in tests.
    struct Client: Sendable {
        var copyMatching: @Sendable (_ query: [CFString: Any]) -> (status: OSStatus, result: Any?)
        var update: @Sendable (_ query: [CFString: Any], _ changes: [CFString: Any]) -> OSStatus
        var add: @Sendable (_ item: [CFString: Any]) -> OSStatus

        static let system = Client(
            copyMatching: { query in
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                return (status, result)
            },
            update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
            add: { SecItemAdd($0 as CFDictionary, nil) })
    }

    private let service: String
    private let client: Client

    public init(service: String = AppIdentity.bundleIdentifier) { self.init(service: service, client: .system) }

    init(service: String, client: Client) {
        self.service = service
        self.client = client
    }

    private var identity: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "connections", kSecAttrSynchronizable: false]
    }

    public func load() throws -> Data? {
        var query = identity
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        let (status, result) = client.copyMatching(query)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw VaultError.corrupted }
            return data
        case errSecItemNotFound: return nil
        default: throw Self.error(for: status)
        }
    }

    public func save(_ data: Data) throws {
        let status = client.update(identity, [kSecValueData: data])
        guard status == errSecItemNotFound else {
            guard status == errSecSuccess else { throw Self.error(for: status) }
            return
        }
        var item = identity
        item[kSecAttrLabel] = "\(AppIdentity.appName) connections"
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData] = data
        let added = client.add(item)
        guard added == errSecSuccess else { throw Self.error(for: added) }
    }

    private static func error(for status: OSStatus) -> VaultError {
        switch status {
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired, errSecNoAccessForItem:
            .accessDenied
        default:
            .unavailable("\(SecCopyErrorMessageString(status, nil) as String? ?? "unknown error") (\(status))")
        }
    }
}
