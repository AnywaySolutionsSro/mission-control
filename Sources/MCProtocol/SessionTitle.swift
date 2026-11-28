import Foundation

/// The name a user gives a session (`SessionInfo.title`, W4-NAME): plain text of 1 to
/// `maxLength` Characters. It is only ever shown; the session's tmux name stays the host's own.
/// The host checks every name it is sent; the client checks the same way first, so a name the
/// host would refuse is explained where it is typed.
public enum SessionTitle {
    public static let maxLength = 60

    /// Why a name was refused, said so it can be shown to the user as it is.
    public struct Refusal: Error, Equatable, Sendable {
        public let message: String
    }

    public static let tooLong = Refusal(message: "A session name is at most \(maxLength) characters.")
    public static let control = Refusal(message: "A session name can’t contain line breaks, tabs or control characters.")
    public static let invisible = Refusal(message: "A session name needs at least one visible character.")

    /// The name to store: trimmed, whitespace runs as one space, hidden characters dropped
    /// (`TextSanitizer.plain`). `nil` (no name) for `nil` or blank text. Refused when it is
    /// longer than `maxLength`, holds a control character (line breaks, tabs, escapes) or
    /// has nothing visible left.
    public static func check(_ raw: String?) -> Result<String?, Refusal> {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .success(nil)
        }
        if trimmed.unicodeScalars.contains(where: isControl) {
            return .failure(control)
        }
        if trimmed.count > maxLength {
            return .failure(tooLong)
        }
        let plain = TextSanitizer.plain(trimmed, maxLength: maxLength)
        return plain.isEmpty ? .failure(invisible) : .success(plain)
    }

    /// Controls (`\n`, `\t`, ESC, DEL…) and the line and paragraph separators.
    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}
