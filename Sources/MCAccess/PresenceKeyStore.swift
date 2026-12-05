import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import MCProtocol

/// A P-256 private key the presence key store can keep and sign with. The Secure Enclave's
/// key is one as it is; tests use a software key.
public protocol PresenceKeyMaterial {
    var publicKey: P256.Signing.PublicKey { get }
    /// What is kept on disk (for the Enclave: a blob only this Mac's Enclave can use).
    var dataRepresentation: Data { get }
    func signature<D: DataProtocol>(for data: D) throws -> P256.Signing.ECDSASignature
}

extension SecureEnclave.P256.Signing.PrivateKey: PresenceKeyMaterial {}

/// The laptop's approval key (W4-SEC2): a P-256 key made inside the Secure Enclave that
/// signs only after Touch ID or the account password. The file holds the Enclave's wrapped
/// blob, usable on this Mac's Enclave only; it is kept 0600 next to the SSH key.
public struct PresenceKeyStore: @unchecked Sendable {
    /// Touch ID, Apple Watch or the password for every signature, on this Mac only.
    public static let liveFlags: SecAccessControlCreateFlags = [.privateKeyUsage, .userPresence]

    /// (compact representable, access control, context) to a new key.
    public typealias Make = @Sendable (Bool, SecAccessControl, LAContext?) throws -> any PresenceKeyMaterial
    /// (stored blob, context) to the key.
    public typealias Load = @Sendable (Data, LAContext?) throws -> any PresenceKeyMaterial

    /// A new key in the Secure Enclave (throws on a Mac without one).
    public static let enclaveMake: Make = SecureEnclave.P256.Signing.PrivateKey.init(compactRepresentable:accessControl:authenticationContext:)
    /// The Enclave key from its blob; `context` carries the prompt's reason.
    public static let enclaveLoad: Load = SecureEnclave.P256.Signing.PrivateKey.init(dataRepresentation:authenticationContext:)

    public let paths: AppKeyPaths
    private let flags: SecAccessControlCreateFlags
    private let make: Make
    private let load: Load

    /// `flags`, `make` and `load` are the Enclave's; tests pass a software key.
    public init(
        paths: AppKeyPaths, flags: SecAccessControlCreateFlags = PresenceKeyStore.liveFlags,
        make: @escaping Make = PresenceKeyStore.enclaveMake, load: @escaping Load = PresenceKeyStore.enclaveLoad
    ) {
        self.paths = paths
        self.flags = flags
        self.make = make
        self.load = load
    }

    /// The key's public half as `mc-relay --presence` takes it, nil when there is no key.
    public func publicKeyText() -> String? {
        (try? key()).map { PresenceKeyText.encode($0.publicKey.rawRepresentation) }
    }

    /// Makes the key, or keeps the one there is: a key is never replaced. Throws on a Mac
    /// without a Secure Enclave (no approval key then).
    @discardableResult
    public func generate() throws -> String {
        if let existing = publicKeyText() { return existing }
        try SecureFiles.privateDirectory(paths.appDirectory.path)
        try SecureFiles.privateDirectory(paths.directory.path)
        let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, nil)!
        let key = try make(true, access, nil)
        try SecureFiles.replace(key.dataRepresentation, at: paths.presenceKey.path, mode: 0o600)
        return PresenceKeyText.encode(key.publicKey.rawRepresentation)
    }

    /// The key, when its file is there and is one of ours.
    func key(context: LAContext? = nil) throws -> (any PresenceKeyMaterial)? {
        guard let file = try SecureFiles.regularFile(paths.presenceKey.path) else { return nil }
        return try load(file.data, context)
    }

    /// Signs `statement` at `now`; the Enclave asks the person first (`reason` is shown).
    /// Blocking: never call on the main thread.
    public func sign(_ statement: PresenceStatement, reason: String, at now: Date) -> PresenceProof? {
        let context = LAContext()
        context.localizedReason = reason
        guard let material = try? key(context: context),
              let signature = try? material.signature(for: statement.message(signedAt: now))
        else { return nil }
        return PresenceProof(signedAt: now, signature: signature.derRepresentation)
    }
}
