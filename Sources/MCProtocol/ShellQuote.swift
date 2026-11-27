/// POSIX shell quoting for the single remote command string (`nc -U <socket>`).
public enum ShellQuote {
    /// Wraps `s` in single quotes, encoding each `'` as `'\''`.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
