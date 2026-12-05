import Foundation

/// The shape of an Anthropic API key, checked before one is stored. The check is about
/// shape only (`sk-ant-`, then URL-safe base64 characters); the Console decides validity.
public enum AnthropicAPIKey {
    public static let prefix = "sk-ant-"
    /// Real keys are about 108 characters; anything far outside this is a paste mistake.
    public static let lengths = 40...256
    static let hintLength = 4

    /// The key with surrounding whitespace removed, or nil when it does not look like a key.
    public static func validated(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix(prefix), lengths.contains(key.utf8.count),
              key.utf8.allSatisfy(isKeyByte)
        else { return nil }
        return key
    }

    /// The last four characters, the only part of a key ever shown.
    public static func hint(_ key: String) -> String {
        String(key.suffix(hintLength))
    }

    private static func isKeyByte(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F
    }
}
