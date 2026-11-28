import CryptoKit
import Foundation
import Security

/// Where the phone-approval signing secret lives.
public protocol PhoneSecretStoring: Sendable {
    /// The stored secret, or nil when there is none yet.
    func load() throws -> Data?
    func save(_ secret: Data) throws
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }
}

/// The three Keychain calls the store makes, so tests never touch the real Keychain.
public struct KeychainAPI: Sendable {
    public var copy: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    public var add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    public var delete: @Sendable (CFDictionary) -> OSStatus

    public init(
        copy: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
        add: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
        delete: @escaping @Sendable (CFDictionary) -> OSStatus
    ) {
        self.copy = copy
        self.add = add
        self.delete = delete
    }

    public static let system = KeychainAPI(copy: SecItemCopyMatching, add: SecItemAdd, delete: SecItemDelete)
}

/// The secret as a generic password in the user's login Keychain: this device only, never
/// synced, and never written to the config file, a log or the network.
public struct KeychainSecretStore: PhoneSecretStoring {
    public static let service = "app.missioncontrol.MissionControl.phone-approvals"
    public static let account = "hmac-sha256-secret"

    private let api: KeychainAPI
    private let service: String

    public init(api: KeychainAPI = .system, service: String = KeychainSecretStore.service) {
        self.api = api
        self.service = service
    }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: Self.account]
    }

    public func load() throws -> Data? {
        var query = item
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = api.copy(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    /// Replaces any earlier secret.
    public func save(_ secret: Data) throws {
        let removed = api.delete(item as CFDictionary)
        guard removed == errSecSuccess || removed == errSecItemNotFound else { throw KeychainError(status: removed) }
        var attributes = item
        attributes[kSecValueData] = secret
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecAttrSynchronizable] = false
        attributes[kSecAttrLabel] = "AI Mission Control phone approvals"
        let status = api.add(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

public enum PhoneSecret {
    /// A signer for the stored secret, or for a new random one, stored before it is used.
    /// Anything stored that is not 32 bytes is replaced.
    public static func signer(in store: any PhoneSecretStoring) throws -> PhoneTokenSigner {
        if let stored = try store.load(), let signer = PhoneTokenSigner(secret: stored) {
            return signer
        }
        let key = SymmetricKey(size: .bits256)
        try store.save(key.withUnsafeBytes { Data($0) })
        return PhoneTokenSigner(key: key)
    }
}
