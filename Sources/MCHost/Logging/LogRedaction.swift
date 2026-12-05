import Foundation

/// Takes what looks like a secret out of a log line before it is written to disk: the value
/// after a secret-named key (`token=…`, `"api_key": "…"`, `Authorization: Bearer …`), known
/// token shapes (Anthropic/OpenAI `sk-…`, GitHub, Slack, AWS, JWTs) and any run of 32 or
/// more letters and digits. Over-redacting a commit hash is fine; leaking a key is not.
/// Session ids and paths stay readable: they are what a diagnosis needs.
public enum LogRedaction {
    public static let mask = "[redacted]"

    private static let keyNames =
        "token|tokens|key|keys|secret|secrets|password|passwd|pwd|auth|authorization|bearer|cookie|session_key"
        + "|api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|private[_-]?key|topic|sig|signature"

    /// Ordered: each pattern's first group is kept, the rest of the match becomes the mask.
    private static let patterns: [NSRegularExpression] = [
        // key=value, key: value, "key": "value", Bearer value.
        #"(?i)((?:\b|_)(?:"# + keyNames + #")\b"?\s*[:=]\s*"?(?:bearer\s+)?)[^\s"',;&}]+"#,
        #"(?i)(\bbearer\s+)[^\s"',;]+"#,
        #"()\bsk-[A-Za-z0-9_-]{8,}"#,
        #"()\bgh[pousr]_[A-Za-z0-9]{16,}"#,
        #"()\bgithub_pat_[A-Za-z0-9_]{16,}"#,
        #"()\bxox[abposr]-[A-Za-z0-9-]{8,}"#,
        #"()\bAKIA[0-9A-Z]{16}\b"#,
        #"()\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        #"()\b[A-Za-z0-9]{32,}\b"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func redact(_ line: String) -> String {
        patterns.reduce(line) { text, pattern in
            pattern.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1" + mask)
        }
    }
}
