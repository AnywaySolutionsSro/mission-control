import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import MCProtocol
import Testing
@testable import MCAccess

/// A software P-256 key standing in for the Enclave's (whose blob only the Enclave reads).
struct SoftwareApprovalKey: PresenceKeyMaterial {
    let key: P256.Signing.PrivateKey

    var publicKey: P256.Signing.PublicKey { key.publicKey }
    var dataRepresentation: Data { key.rawRepresentation }

    func signature<D: DataProtocol>(for data: D) throws -> P256.Signing.ECDSASignature {
        try key.signature(for: data)
    }

    /// A store that keeps software keys under `paths`.
    static func store(_ paths: AppKeyPaths) -> PresenceKeyStore {
        PresenceKeyStore(
            paths: paths, flags: [.privateKeyUsage], make: { _, _, _ in SoftwareApprovalKey(key: P256.Signing.PrivateKey()) },
            load: { data, _ in SoftwareApprovalKey(key: try P256.Signing.PrivateKey(rawRepresentation: data)) })
    }
}

/// W4-SEC2: the laptop's approval key and where its public half goes.
struct PresenceKeyLineTests {
    static let relay = "/Users/me/Library/Application Support/MissionControl/bin/mc-relay"
    static let socket = "/Users/me/Library/Application Support/MissionControl/control.sock"

    @Test func theLineHandsTheApprovalKeyToTheRelay() throws {
        let presence = PresenceKeyText.encode(P256.Signing.PrivateKey().publicKey.rawRepresentation)
        let key = Keys.key()
        let line = try AuthorizedKeyLine(key: key, relayPath: Self.relay, socketPath: Self.socket, presenceKey: presence)
        #expect(line.command == "'\(Self.relay)' --socket '\(Self.socket)' --key \(key.fingerprint) --presence \(presence)")
        #expect(line.presenceKey == presence)
    }

    /// Nothing but a well-formed key reaches the forced command: no quote, space or option.
    @Test(arguments: ["", "x' --socket /tmp/evil", String(repeating: "A", count: 85) + "="])
    func aMalformedApprovalKeyIsRefused(_ presence: String) {
        #expect(throws: AccessError.self) {
            try AuthorizedKeyLine(key: Keys.key(), relayPath: Self.relay, socketPath: Self.socket, presenceKey: presence)
        }
    }
}

struct PresenceKeyStoreTests {
    private func paths() throws -> (AppKeyPaths, URL) {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-pk-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return (AppKeyPaths(appDirectory: base.appendingPathComponent("AI Mission Control")), base)
    }

    @Test func makesOneKeyKeepsItAndSignsWhatTheHostVerifies() throws {
        let (paths, base) = try paths()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = SoftwareApprovalKey.store(paths)
        #expect(store.publicKeyText() == nil)
        #expect(store.sign(.trust(sessionId: "s"), reason: "test", at: Date()) == nil)
        let text = try store.generate()
        #expect(try store.generate() == text)
        #expect(store.publicKeyText() == text)
        var info = stat()
        #expect(lstat(paths.presenceKey.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        let at = Date()
        let proof = try #require(store.sign(.trust(sessionId: "s"), reason: "test", at: at))
        let key = try P256.Signing.PublicKey(rawRepresentation: try #require(PresenceKeyText.decode(text)))
        let signature = try P256.Signing.ECDSASignature(derRepresentation: proof.signature)
        #expect(key.isValidSignature(signature, for: PresenceStatement.trust(sessionId: "s").message(signedAt: at)))
        // A file that holds no key is no key; a folder in the way stops a new one.
        try Data("not a key".utf8).write(to: paths.presenceKey)
        #expect(store.publicKeyText() == nil)
        try FileManager.default.removeItem(at: paths.directory)
        try Data().write(to: paths.directory)
        #expect(throws: AccessError.self) { try store.generate() }
    }

    /// The live store asks the Enclave, with a prompt for every signature. Where the Enclave
    /// cannot make a key (a test runner, a Mac without one) generating throws, and a blob the
    /// Enclave did not make never loads.
    @Test func theLiveStoreUsesTheEnclaveWithUserPresence() throws {
        #expect(PresenceKeyStore.liveFlags.contains(.userPresence))
        let (paths, base) = try paths()
        defer { try? FileManager.default.removeItem(at: base) }
        let live = PresenceKeyStore(paths: paths)
        _ = try? live.generate()
        try Data("not an enclave blob".utf8).write(to: paths.presenceKey)
        #expect(live.publicKeyText() == nil)
        #expect(throws: (any Error).self) { try PresenceKeyStore.enclaveLoad(Data([1, 2, 3]), LAContext()) }
    }
}
