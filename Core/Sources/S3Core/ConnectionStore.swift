import Foundation
import Security

/// Saved connections, in the Keychain group shared by the app and its Finder extension.
public struct ConnectionStore: Sendable {
    public struct KeychainError: Error { public var status: OSStatus }

    let accessGroup: String
    let service: String
    private var accessService: String { service + ".assistants" }

    /// - Parameter accessGroup: the full group, starting with the team ID.
    public init(accessGroup: String, service: String = "net.jovanovich.odf-s3.connection") {
        self.accessGroup = accessGroup
        self.service = service
    }

    private var query: [CFString: Any] { query(service) }

    private func query(_ service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccessGroup: accessGroup,
         kSecUseDataProtectionKeychain: true]
    }

    public func save(_ connection: S3Connection) throws {
        try save(try JSONEncoder().encode(connection), label: "ODF S3: \(connection.name)", as: query.merging([kSecAttrAccount: connection.id]) { $1 })
    }

    private func save(_ data: Data, label: String, as item: [CFString: Any]) throws {
        let value: [CFString: Any] = [
            kSecValueData: data,
            // The extension also runs while the screen is locked. Never synced or moved to another Mac.
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel: label,
        ]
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

    // MARK: Assistants

    /// What assistants can read. In the Keychain, because any program can write in the shared folder and give itself more.
    public func assistantAccess() throws -> AssistantAccess {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(accessService).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return AssistantAccess() }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return try JSONDecoder().decode(AssistantAccess.self, from: data)
    }

    public func save(_ access: AssistantAccess) throws {
        guard access != AssistantAccess() else {
            let status = SecItemDelete(query(accessService) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
            return
        }
        try save(try JSONEncoder().encode(access), label: "ODF S3: assistants", as: query(accessService).merging([kSecAttrAccount: "access"]) { $1 })
    }
}

/// The buckets that AI assistants on this Mac can read. Nothing until the user chooses.
public struct AssistantAccess: Codable, Sendable, Equatable {
    public var isOn = false
    /// By the ID of the connection that opens them.
    public private(set) var buckets: [String: Set<String>] = [:]

    public init(isOn: Bool = false) { self.isOn = isOn }

    public func includes(_ bucket: String, of connection: S3Connection) -> Bool {
        (connection.bucket == nil || connection.bucket == bucket) && buckets[connection.id]?.contains(bucket) == true
    }

    public mutating func set(_ bucket: String, of connection: S3Connection, to isIncluded: Bool) {
        if isIncluded { buckets[connection.id, default: []].insert(bucket) } else { buckets[connection.id]?.remove(bucket) }
        if buckets[connection.id]?.isEmpty == true { buckets[connection.id] = nil }
    }

    public mutating func forget(_ connectionID: String) { buckets[connectionID] = nil }

    /// The selected buckets of a connection, by name.
    public func selected(of connection: S3Connection) -> [String] {
        (buckets[connection.id] ?? []).filter { includes($0, of: connection) }.sorted()
    }
}
