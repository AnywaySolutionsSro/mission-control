import Foundation
import MCHost

/// An in-memory key store with the Keychain store's shape check, and a settable failure.
final class FakeAPIKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    private var nextFailure: OSStatus?

    var storedKey: String? { lock.withLock { key } }

    func failNext(with status: OSStatus) {
        lock.withLock { nextFailure = status }
    }

    private func takeFailure() -> OSStatus? {
        lock.withLock {
            defer { nextFailure = nil }
            return nextFailure
        }
    }

    func store(_ key: String) throws(APIKeyStoreError) {
        guard let valid = AnthropicAPIKey.validated(key) else { throw .invalidKey }
        if let status = takeFailure() { throw .keychain(status) }
        lock.withLock { self.key = valid }
    }

    func delete() throws(APIKeyStoreError) {
        if let status = takeFailure() { throw .keychain(status) }
        lock.withLock { key = nil }
    }

    func hasKey() -> Bool { storedKey != nil }

    func keyHint() -> String? { storedKey.map(AnthropicAPIKey.hint) }
}
