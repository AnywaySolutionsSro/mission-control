import Foundation
import Security

public enum APIKeyStoreError: Error, Equatable, Sendable {
    /// The text does not look like an Anthropic API key; nothing was stored.
    case invalidKey
    /// The Keychain refused the operation with this status.
    case keychain(OSStatus)
}

/// Where the supervisor's API key is kept. The host owns the key: it never leaves this
/// Mac, is never logged, and only its last four characters are ever shown.
public protocol APIKeyStoring: Sendable {
    /// Validates the key's shape, then stores it in place of any earlier key.
    func store(_ key: String) throws(APIKeyStoreError)
    /// Removes the key; removing a key that is not there succeeds.
    func delete() throws(APIKeyStoreError)
    func hasKey() -> Bool
    /// The stored key's last four characters, or nil when there is no usable key.
    func keyHint() -> String?
}

/// The Security framework's item calls, so tests can record the queries or point them at a
/// throwaway keychain file.
public protocol KeychainBackend: Sendable {
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus
    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The supervisor's Anthropic API key as a generic password item: service
/// `app.missioncontrol.supervisor`, account `anthropic-api-key`, readable after the first
/// unlock on this device only, never synchronised to iCloud.
public struct KeychainAPIKeyStore: APIKeyStoring, APIKeyProvider {
    public static let service = "app.missioncontrol.supervisor"
    public static let account = "anthropic-api-key"
    static let label = "AI Mission Control supervisor API key"

    let backend: any KeychainBackend

    public init(backend: any KeychainBackend) {
        self.backend = backend
    }

    /// Identifies the one item, wherever a query is made.
    var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    /// What is written with the key: its protection class and a label for Keychain Access.
    func contents(_ key: String) -> [String: Any] {
        [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel as String: Self.label,
        ]
    }

    /// The whole new item: its identity and contents.
    func newItem(_ key: String) -> [String: Any] {
        var item = identity
        for (name, value) in contents(key) {
            item[name] = value
        }
        return item
    }

    public func store(_ key: String) throws(APIKeyStoreError) {
        guard let key = AnthropicAPIKey.validated(key) else { throw .invalidKey }
        var status = backend.update(identity, with: contents(key))
        if status == errSecItemNotFound {
            status = backend.add(newItem(key))
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    public func delete() throws(APIKeyStoreError) {
        let status = backend.delete(identity)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    /// The stored key, when there is one and it still has a key's shape.
    func storedKey() -> String? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = backend.copyData(query)
        guard status == errSecSuccess, let data, let text = String(data: data, encoding: .utf8) else { return nil }
        return AnthropicAPIKey.validated(text)
    }

    public func hasKey() -> Bool {
        storedKey() != nil
    }

    public func keyHint() -> String? {
        storedKey().map(AnthropicAPIKey.hint)
    }

    /// For the supervisor's runs (`APIKeyProvider`): read from the Keychain each time, so
    /// a key stored or removed in Settings counts from the next run.
    public func apiKey() async -> String? {
        storedKey()
    }
}

/// The real Keychain: the user's default keychain, or (for tests) only `keychain`.
public struct SystemKeychain: KeychainBackend, @unchecked Sendable {
    /// A `SecKeychain` that every call is confined to; nil means the default keychain.
    /// Security objects are thread safe, hence `@unchecked Sendable`.
    let keychain: AnyObject?

    public init() {
        keychain = nil
    }

    init(confinedTo keychain: AnyObject) {
        self.keychain = keychain
    }

    /// `query`, searching only the confining keychain when there is one.
    func matching(_ query: [String: Any]) -> [String: Any] {
        guard let keychain else { return query }
        var scoped = query
        scoped[kSecMatchSearchList as String] = [keychain]
        return scoped
    }

    /// `attributes`, added to the confining keychain when there is one.
    func creating(_ attributes: [String: Any]) -> [String: Any] {
        guard let keychain else { return attributes }
        var scoped = attributes
        scoped[kSecUseKeychain as String] = keychain
        return scoped
    }

    public func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(creating(attributes) as CFDictionary, nil)
    }

    public func update(_ query: [String: Any], with changes: [String: Any]) -> OSStatus {
        SecItemUpdate(matching(query) as CFDictionary, changes as CFDictionary)
    }

    public func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(matching(query) as CFDictionary, &result)
        return (status, result as? Data)
    }

    public func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(matching(query) as CFDictionary)
    }
}
