import Darwin
import Foundation
import MCHost

/// Where the laptop keeps the key it uses for this app only, and the Studio's pinned host key.
public struct AppKeyPaths: Equatable, Sendable {
    /// `…/Application Support/AI Mission Control`.
    public let appDirectory: URL

    public init(appDirectory: URL) {
        self.appDirectory = appDirectory
    }

    /// `~/Library/Application Support/AI Mission Control`. The folder keeps the app's
    /// pre-rename name on purpose: it holds the pairing key, pinned host key and approval
    /// key blob, and `Octopod` next to it is the host's own folder (`HostPaths`).
    public static func standard() -> AppKeyPaths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AppKeyPaths(appDirectory: support.appendingPathComponent("AI Mission Control"))
    }

    public var directory: URL { appDirectory.appendingPathComponent("ssh") }
    public var privateKey: URL { directory.appendingPathComponent("id_ed25519") }
    public var publicKey: URL { directory.appendingPathComponent("id_ed25519.pub") }
    public var knownHosts: URL { directory.appendingPathComponent("known_hosts") }
    /// The Secure Enclave presence key's wrapped blob (`PresenceKeyStore`).
    public var presenceKey: URL { directory.appendingPathComponent("presence-key") }
}

/// The app's own SSH key: an Ed25519 key pair made by `/usr/bin/ssh-keygen` in a 0700
/// folder, the private half 0600 and without a passphrase.
///
/// Why a plain key file: the connection is a background `ssh -o BatchMode=yes` that
/// reconnects on its own every time the laptop wakes, so nothing can prompt. A passphrase
/// would need an agent (the app passes `IdentityAgent=none` on purpose) or an askpass
/// helper holding the passphrase next to the key, which protects nothing more than the
/// file mode does. A Secure Enclave key (`ecdsa-sk` through macOS's
/// `/usr/lib/ssh-keychain.dylib`) needs a CryptoTokenKit identity created with `sc_auth`
/// and a user-presence check on every signature, which the reconnect loop cannot give.
/// So the key is protected by what is around it: FileVault and the file mode at rest, the
/// app lock in use, and on the Studio a forced command, `restrict` and `from=`, which make
/// a copied key worth far less than the user's own key.
public struct AppKeyStore: Sendable {
    public static let keygen = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    public static let comment = "ai-mission-control"

    public let paths: AppKeyPaths
    private let runner: any ProcessRunning
    private let keygen: URL

    public init(paths: AppKeyPaths, runner: any ProcessRunning = SystemProcessRunner(), keygen: URL = AppKeyStore.keygen) {
        self.paths = paths
        self.runner = runner
        self.keygen = keygen
    }

    /// The public key, when the pair exists and is still private: a 0700 folder of ours, a
    /// 0600 regular private key of ours. Nil when there is no key yet.
    public func publicKey() throws(AccessError) -> SSHPublicKey? {
        guard try SecureFiles.regularFile(paths.privateKey.path) != nil else { return nil }
        try checkPrivacy()
        guard let file = try SecureFiles.regularFile(paths.publicKey.path),
              let key = SSHPublicKey(line: String(decoding: file.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw .invalid("The app’s public key is missing or damaged. Remove the ssh folder and set up again.") }
        return key
    }

    /// Whether ssh can be pointed at the key (it exists and is private).
    public var isUsable: Bool {
        (try? publicKey()) != nil
    }

    /// Makes the key pair, or returns the existing one: a key is never overwritten.
    public func generate() async throws(AccessError) -> SSHPublicKey {
        try SecureFiles.privateDirectory(paths.appDirectory.path)
        try SecureFiles.privateDirectory(paths.directory.path)
        if let existing = try publicKey() { return existing }
        let arguments = ["-q", "-t", "ed25519", "-N", "", "-C", Self.comment, "-f", paths.privateKey.path]
        guard let result = try? await runner.run(keygen, arguments, stdin: nil), result.status == 0 else {
            throw .toolFailed("ssh-keygen could not make the key.")
        }
        guard chmod(paths.privateKey.path, 0o600) == 0, let key = try publicKey() else {
            throw .toolFailed("ssh-keygen made no key.")
        }
        return key
    }

    private func checkPrivacy() throws(AccessError) {
        try SecureFiles.privateDirectory(paths.directory.path)
        var info = stat()
        guard lstat(paths.privateKey.path, &info) == 0, info.st_mode & 0o777 == 0o600 else {
            throw .refusedFile(paths.privateKey.path)
        }
    }
}
