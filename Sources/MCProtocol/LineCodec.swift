import Foundation

public enum LineCodecError: Error, Equatable, Sendable {
    /// The line exceeds `LineCodec.maxLineBytes`.
    case tooLarge
    /// The line is not UTF-8, starts with a byte-order mark, or contains NUL.
    case invalidEncoding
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

    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Decodes one line (a trailing newline is allowed). Throws `.tooLarge` above the cap
    /// and `.invalidEncoding` unless the line is BOM-less UTF-8 without NUL bytes, so
    /// JSONDecoder never auto-detects UTF-16 or UTF-32.
    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        guard line.count <= maxLineBytes else { throw LineCodecError.tooLarge }
        guard !line.starts(with: byteOrderMark),
              !line.contains(0),
              String(validating: line, as: UTF8.self) != nil
        else { throw LineCodecError.invalidEncoding }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: line)
    }
}
