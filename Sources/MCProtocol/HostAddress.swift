/// An ssh destination (`host` or `user@host`) that cannot be mistaken for an option.
///
/// Each part must start with an ASCII letter or digit and contain only
/// ASCII letters, digits, `.`, `_` and `-`. At most 255 characters in total.
public struct HostAddress: Codable, Sendable, Hashable {
    public static let maxLength = 255

    public let value: String

    public init?(_ raw: String) {
        guard raw.utf8.count <= Self.maxLength else { return nil }
        let parts = raw.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy(Self.isValidPart) else { return nil }
        value = raw
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let address = HostAddress(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid host address")
        }
        self = address
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    private static func isValidPart(_ part: Substring) -> Bool {
        guard let first = part.unicodeScalars.first, isAlphanumeric(first) else { return false }
        return part.unicodeScalars.allSatisfy { isAlphanumeric($0) || ".-_".unicodeScalars.contains($0) }
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar))
    }
}
