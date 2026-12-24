import Foundation
import Security

/// Saved connections, in the Keychain group shared by the app and its Finder extension.
public struct ConnectionStore: Sendable {
    public struct KeychainError: Error { public var status: OSStatus }

    let accessGroup: String
    let service = "net.jovanovich.odf-s3.connection"

    /// - Parameter accessGroup: the full group, starting with the team ID.
    public init(accessGroup: String) { self.accessGroup = accessGroup }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccessGroup: accessGroup,
         kSecUseDataProtectionKeychain: true]
    }

    public func save(_ connection: S3Connection) throws {
        let value: [CFString: Any] = [
            kSecValueData: try JSONEncoder().encode(connection),
            // The extension also runs while the screen is locked. Never synced or moved to another Mac.
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel: "ODF S3: \(connection.name)",
        ]
        let item = query.merging([kSecAttrAccount: connection.id]) { $1 }
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func all() throws -> [S3Connection] {
        var result: CFTypeRef?
        let search = query.merging([kSecMatchLimit: kSecMatchLimitAll, kSecReturnData: true, kSecReturnAttributes: true]) { $1 }
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[CFString: Any]] else { throw KeychainError(status: status) }
        return items.compactMap { ($0[kSecValueData] as? Data).flatMap { try? JSONDecoder().decode(S3Connection.self, from: $0) } }
    }

    public func remove(id: String) throws {
        let status = SecItemDelete(query.merging([kSecAttrAccount: id]) { $1 } as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
