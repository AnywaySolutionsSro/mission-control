import Foundation

/// The only form a revision named by the model may take: a branch, tag or commit name,
/// optionally followed by `~` and one to three digits.
///
/// A name is 1–200 bytes in all, of `A-Z a-z 0-9 . _ / -` only. It does not start with `-`,
/// `.` or `/`, holds no `..` and no `//`, and does not end in `/` or `.lock`. So it is never an
/// option, a range (`a..b`, `a...b`), a reflog or upstream form (`@{…}`), a parent set
/// (`^@`, `^!`), an index or blob form (`:path`, `rev:path`) or a path outside the
/// repository. Ranges are built by the host from two parsed names.
enum GitRef {
    static let maxBytes = 200
    static let maxGenerationDigits = 3

    /// `text` unchanged when it is such a name; nil otherwise.
    static func parse(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        guard (1...maxBytes).contains(bytes.count) else { return nil }
        var name = ArraySlice(bytes)
        if let tilde = bytes.firstIndex(of: UInt8(ascii: "~")) {
            let digits = bytes[(tilde + 1)...]
            guard (1...maxGenerationDigits).contains(digits.count), digits.allSatisfy(isDigit) else { return nil }
            name = bytes[..<tilde]
        }
        guard let first = name.first, name.allSatisfy(isNameByte), ![UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "/")].contains(first),
              name.last != UInt8(ascii: "/")
        else { return nil }
        let plain = String(decoding: name, as: UTF8.self)
        guard !plain.contains(".."), !plain.contains("//"), !plain.hasSuffix(".lock") else { return nil }
        return text
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "/"), UInt8(ascii: "-")].contains(byte)
    }
}
