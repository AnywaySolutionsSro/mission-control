import CryptoKit
import Foundation

/// An Ed25519 public key in OpenSSH form. Only this exact shape is accepted, so whatever
/// is written into `authorized_keys` or `known_hosts` is a key and nothing else.
public struct SSHPublicKey: Equatable, Sendable {
    public static let algorithm = "ssh-ed25519"
    /// The wire form: a length-prefixed algorithm name, then a length-prefixed 32-byte key.
    static let blobPrefix = Data([0, 0, 0, 11]) + Data(algorithm.utf8) + Data([0, 0, 0, 32])
    static let blobLength = blobPrefix.count + 32
    static let maxLineLength = 1024

    public let blob: Data

    public init?(blob: Data) {
        guard blob.count == Self.blobLength, blob.starts(with: Self.blobPrefix) else { return nil }
        self.blob = blob
    }

    /// Parses `ssh-ed25519 <base64> [comment]`. The comment is dropped: it is free text
    /// and never copied anywhere.
    public init?(line: String) {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard line.utf8.count <= Self.maxLineLength, fields.count >= 2, fields[0] == Self.algorithm,
              let blob = Data(base64Encoded: String(fields[1]))
        else { return nil }
        self.init(blob: blob)
    }

    public var base64: String { blob.base64EncodedString() }

    /// `ssh-ed25519 <base64>`, with no comment.
    public var text: String { Self.algorithm + " " + base64 }

    /// As `ssh-keygen -l` prints it: `SHA256:` and the digest in unpadded base64.
    public var fingerprint: String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}
