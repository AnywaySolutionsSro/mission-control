import Foundation
import MCAccess
import MCProtocol

/// Signs presence statements with this Mac's approval key (W4-SEC2). Tests answer for it.
@MainActor
public protocol PresenceSigning: AnyObject {
    /// This Mac has an approval key: sensitive requests are signed before they are sent.
    var hasKey: Bool { get }
    /// The proof for `statement`, after the person confirmed (`reason` is shown); nil when
    /// they did not, or signing failed.
    func sign(_ statement: PresenceStatement, reason: String) async -> PresenceProof?
}

/// The live signer: the Secure Enclave key from `PresenceKeyStore`. The Enclave asks for
/// Touch ID (or the password) itself, so the signature is the authentication; the blocking
/// call runs off the main actor.
public final class EnclavePresenceSigner: PresenceSigning {
    private let store: PresenceKeyStore
    private let now: @Sendable () -> Date

    public init(store: PresenceKeyStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    public var hasKey: Bool { store.publicKeyText() != nil }

    public func sign(_ statement: PresenceStatement, reason: String) async -> PresenceProof? {
        let (store, date) = (store, now())
        return await Task.detached { store.sign(statement, reason: reason, at: date) }.value
    }
}
