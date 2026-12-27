import Foundation
import os
import Security

public protocol SecretStoreProtocol: Sendable {
    func save(_ data: Data, forKey key: String) throws
    func load(forKey key: String) throws -> Data?
    func delete(forKey key: String) throws
    func deleteAll() throws
}

public extension SecretStoreProtocol {
    func saveString(_ value: String, forKey key: String) throws {
        guard let data = value.data(using: .utf8) else { return }
        try save(data, forKey: key)
    }

    func loadString(forKey key: String) throws -> String? {
        guard let data = try load(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveCodable<T: Encodable>(_ value: T, forKey key: String) throws {
        let data = try JSONEncoder().encode(value)
        try save(data, forKey: key)
    }

    func loadCodable<T: Decodable>(_ type: T.Type, forKey key: String) throws -> T? {
        guard let data = try load(forKey: key) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }
}

public enum KeychainError: Error, LocalizedError {
    case unhandledStatus(OSStatus)

    public var errorDescription: String? {
        localizedDescription(for: CoreL10n.preferredLanguage)
    }

    public func localizedDescription(for language: VoiceLanguage) -> String {
        switch self {
        case .unhandledStatus(let status):
            return CoreL10n.string("Keychain error (OSStatus \(Int(status)))", language: language)
        }
    }
}

public final class KeychainStore: SecretStoreProtocol, Sendable {
    private let service: String

    public init(service: String = Bundle.main.bundleIdentifier ?? "org.example.vela") {
        self.service = service
    }

    public func save(_ data: Data, forKey key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attributes { addQuery[k] = v }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                throw KeychainError.unhandledStatus(addStatus)
            }
            return
        }
        throw KeychainError.unhandledStatus(updateStatus)
    }

    public func load(forKey key: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
        return item as? Data
    }

    public func delete(forKey key: String) throws {
        try delete(account: key)
    }

    /// The service is dedicated to Vela. Include orphaned credentials from older versions.
    public func deleteAll() throws {
        try delete(account: nil)
    }

    private func delete(account: String?) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        if let account { query[kSecAttrAccount as String] = account }
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unhandledStatus(status)
        }
    }
}

public final class InMemorySecretStore: SecretStoreProtocol, Sendable {
    private let storage = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    public init() {}

    public func save(_ data: Data, forKey key: String) throws {
        storage.withLock { $0[key] = data }
    }

    public func load(forKey key: String) throws -> Data? {
        storage.withLock { $0[key] }
    }

    public func deleteAll() {
        storage.withLock { $0.removeAll() }
    }

    public func delete(forKey key: String) throws {
        storage.withLock { _ = $0.removeValue(forKey: key) }
    }
}
