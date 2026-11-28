import Foundation
import MCHost
import MCProtocol

/// The Studio's host key as `ssh-keyscan` returned it, not yet trusted.
public struct ScannedHostKey: Equatable, Sendable {
    /// How ssh looks the Studio up in `known_hosts`: `host`, or `[host]:port` off port 22.
    public let pattern: String
    public let key: SSHPublicKey

    public init(pattern: String, key: SSHPublicKey) {
        self.pattern = pattern
        self.key = key
    }

    /// What the user compares with the Studio (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`).
    public var fingerprint: String { key.fingerprint }

    var knownHostsLine: String { pattern + " " + key.text + "\n" }
}

/// Pins the Studio's host key in the app's own `known_hosts`: fetched once, shown to the
/// user as a fingerprint, and written only after they confirm it. From then on ssh runs
/// with `StrictHostKeyChecking=yes` against that file alone, so a changed key refuses the
/// connection instead of asking.
public struct HostKeyPinner: Sendable {
    public static let ssh = URL(fileURLWithPath: "/usr/bin/ssh")
    public static let keyscan = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
    static let scanTimeoutSeconds = "5"
    static let defaultPort = 22
    private static let hostScalars = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.:_-".unicodeScalars
    )

    private let paths: AppKeyPaths
    private let runner: any ProcessRunning

    public init(paths: AppKeyPaths, runner: any ProcessRunning = SystemProcessRunner()) {
        self.paths = paths
        self.runner = runner
    }

    /// Asks ssh how it resolves `host` (`ssh -G`: the user's aliases, HostName and Port),
    /// then fetches that machine's Ed25519 host key. Nothing is trusted or written yet.
    public func scan(_ host: HostAddress) async throws(AccessError) -> ScannedHostKey {
        guard let resolved = try? await runner.run(Self.ssh, ["-G", "--", host.value], stdin: nil), resolved.status == 0,
              let target = Self.target(fromConfig: String(decoding: resolved.stdout, as: UTF8.self))
        else { throw .toolFailed("ssh could not resolve \(host.value).") }
        let arguments = ["-T", Self.scanTimeoutSeconds, "-t", "ed25519", "-p", String(target.port), "--", target.host]
        guard let scanned = try? await runner.run(Self.keyscan, arguments, stdin: nil), scanned.status == 0,
              let key = Self.key(fromScan: String(decoding: scanned.stdout, as: UTF8.self))
        else { throw .toolFailed("\(target.host) did not answer with an Ed25519 host key. Is Remote Login on?") }
        return ScannedHostKey(pattern: Self.pattern(host: target.host, port: target.port), key: key)
    }

    /// Trusts `scanned`: the app's `known_hosts` becomes that one line (mode 0600).
    public func pin(_ scanned: ScannedHostKey) throws(AccessError) {
        try SecureFiles.privateDirectory(paths.appDirectory.path)
        try SecureFiles.privateDirectory(paths.directory.path)
        try SecureFiles.replace(Data(scanned.knownHostsLine.utf8), at: paths.knownHosts.path, mode: 0o600)
    }

    /// The pinned key, or nil when none is pinned (or the file is not a private one of ours).
    public func pinned() -> ScannedHostKey? {
        guard let file = try? SecureFiles.regularFile(paths.knownHosts.path), file.mode == 0o600 else { return nil }
        let line = String(decoding: file.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = line.firstIndex(of: " "), let key = SSHPublicKey(line: String(line[line.index(after: space)...]))
        else { return nil }
        return ScannedHostKey(pattern: String(line[..<space]), key: key)
    }

    /// `hostname` and `port` from `ssh -G` output. The host must be a plain name or address.
    static func target(fromConfig output: String) -> (host: String, port: Int)? {
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1)
            if fields.count == 2, values[String(fields[0])] == nil {
                values[String(fields[0])] = String(fields[1])
            }
        }
        guard let host = values["hostname"], isPlainHost(host),
              let port = Int(values["port"] ?? String(defaultPort)), (1...65_535).contains(port)
        else { return nil }
        return (host, port)
    }

    static func isPlainHost(_ host: String) -> Bool {
        (1...HostAddress.maxLength).contains(host.utf8.count)
            && !host.hasPrefix("-")
            && host.unicodeScalars.allSatisfy(hostScalars.contains)
    }

    /// The first Ed25519 key in `ssh-keyscan` output (`host ssh-ed25519 base64`).
    static func key(fromScan output: String) -> SSHPublicKey? {
        for line in output.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: " ", maxSplits: 1)
            if fields.count == 2, let key = SSHPublicKey(line: String(fields[1])) { return key }
        }
        return nil
    }

    static func pattern(host: String, port: Int) -> String {
        port == defaultPort ? host : "[\(host)]:\(port)"
    }
}
