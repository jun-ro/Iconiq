import Foundation
import Security

/// Small secrets such as API keys, passwords and refresh tokens.
public protocol SecretStoring: Sendable {
    func read(_ name: String) throws -> String?
    /// `nil` removes the secret.
    func write(_ value: String?, for name: String) throws
}

public struct SecretStoreError: Error, Equatable, Sendable {
    public var status: Int32

    public init(status: Int32) {
        self.status = status
    }
}

/// Keychain storage. Readable after the first unlock, never copied to another device.
public struct KeychainStore: SecretStoring {
    private let service: String

    public init(service: String = "iconiq") {
        self.service = service
    }

    public func read(_ name: String) throws -> String? {
        var query = baseQuery(name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw SecretStoreError(status: status)
        }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ value: String?, for name: String) throws {
        guard let value else {
            let status = SecItemDelete(baseQuery(name) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SecretStoreError(status: status)
            }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery(name) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = baseQuery(name).merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError(status: status) }
    }

    private func baseQuery(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
    }
}

/// For tests and demo data. Unsigned test bundles cannot use the real Keychain.
public final class MemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public func read(_ name: String) throws -> String? {
        lock.withLock { values[name] }
    }

    public func write(_ value: String?, for name: String) throws {
        lock.withLock { values[name] = value }
    }
}
