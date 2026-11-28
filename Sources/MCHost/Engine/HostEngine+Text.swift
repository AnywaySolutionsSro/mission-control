import Foundation

/// Checks on text a client sends: prompts for a new session and text typed into one.
extension HostEngine {
    /// The prompt as claude's last argument, or an error. A blank prompt is no prompt.
    /// It may not start with "-" (it would be an option) and must be more than one word:
    /// claude dispatches a lone subcommand name (`purge`, `update`) even after `--`.
    static func checkPrompt(_ prompt: String?) -> Result<String?, PromptError> {
        guard let prompt else { return .success(nil) }
        guard prompt.utf8.count <= maxTextBytes else { return .failure(PromptError("prompt too long")) }
        guard !hasControlCharacters(prompt) else { return .failure(PromptError("invalid characters")) }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success(nil) }
        // Bytes, not Characters: "-\u{301}" is one Character that is not "-".
        guard trimmed.utf8.first != UInt8(ascii: "-") else {
            return .failure(PromptError("prompt must not start with '-'"))
        }
        guard trimmed.contains(where: \.isWhitespace) else {
            return .failure(PromptError("prompt must be more than one word"))
        }
        return .success(prompt)
    }

    /// `\r\n` and a lone `\r` become `\n`, so a pasted Windows or classic Mac line break is
    /// a line break and not a refused control character.
    static func normalizeLineBreaks(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var afterCarriageReturn = false
        for scalar in text.unicodeScalars {
            defer { afterCarriageReturn = scalar == "\r" }
            if scalar == "\n", afterCarriageReturn { continue }
            scalars.append(scalar == "\r" ? "\n" : scalar)
        }
        return String(scalars)
    }

    /// NUL, the other C0 controls except newline and tab, DEL and the C1 controls.
    static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x09, 0x0A: false
            case 0x00...0x1F, 0x7F...0x9F: true
            default: false
            }
        }
    }

    struct PromptError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }
}
