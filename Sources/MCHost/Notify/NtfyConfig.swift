import Foundation
import Security

public struct NtfyConfig: Codable, Sendable, Equatable {
    public static let defaultServer = URL(string: "https://ntfy.sh")!

    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    private static let topicByteCount = 20  // 160 bits = 32 base32 characters
    private static let maxTopicLength = 64

    public var server: URL
    public var topic: String
    public var enabled: Bool
    /// The attention kinds pushed, by name (`AttentionKind`); nil (and a config written before
    /// it existed) means the defaults. See `pushes(_:)`.
    public var kinds: [String]?

    public init(server: URL = NtfyConfig.defaultServer, topic: String, enabled: Bool = true, kinds: [String]? = nil) {
        self.server = server
        self.topic = topic
        self.enabled = enabled
        self.kinds = kinds
    }

    /// A new config with a random, unguessable topic. The topic is the only secret.
    public static func generate() -> NtfyConfig {
        generate(fill: { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) })
    }

    /// `fill` returns 0 on success. On failure the system generator is used instead.
    static func generate(fill: (UnsafeMutableRawBufferPointer) -> Int32) -> NtfyConfig {
        var bytes = [UInt8](repeating: 0, count: topicByteCount)
        let status = bytes.withUnsafeMutableBytes { fill($0) }
        if status != 0 {
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: 0...255, using: &generator) }
        }
        return NtfyConfig(topic: "mc-" + base32(bytes))
    }

    private static func base32(_ bytes: [UInt8]) -> String {
        var output = ""
        var buffer = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(alphabet[(buffer >> bits) & 31])
            }
            buffer &= (1 << bits) - 1
        }
        return output
    }

    /// The server host when the server is acceptable: https, or http only for
    /// localhost/127.0.0.1, with no credentials, path, query or fragment.
    public var validatedHost: String? {
        guard let components = URLComponents(url: server, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil
        else { return nil }
        let isLoopback = host == "localhost" || host == "127.0.0.1"
        switch components.scheme {
        case "https": return host
        case "http" where isLoopback: return host
        default: return nil
        }
    }

    /// Topics become a URL path segment, so they are limited to URL-safe ASCII.
    public var hasSafeTopic: Bool {
        !topic.isEmpty && topic.utf8.count <= Self.maxTopicLength
            && topic.utf8.allSatisfy { byte in
                (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
                    || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F
            }
    }

    public var isValid: Bool { validatedHost != nil && hasSafeTopic }
}
