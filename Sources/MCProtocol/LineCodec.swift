import Foundation

public enum LineCodecError: Error, Equatable, Sendable {
    /// The line exceeds `LineCodec.maxLineBytes`.
    case tooLarge
}

/// JSON-lines framing: one JSON document per line, ISO-8601 dates, 1 MiB cap.
public enum LineCodec {
    public static let maxLineBytes = 1_048_576

    /// Encodes `value` as compact JSON followed by a newline.
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(UInt8(ascii: "\n"))
        guard data.count <= maxLineBytes else { throw LineCodecError.tooLarge }
        return data
    }

    /// Decodes one line (a trailing newline is allowed). Throws `.tooLarge` above the cap.
    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        guard line.count <= maxLineBytes else { throw LineCodecError.tooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: line)
    }
}
